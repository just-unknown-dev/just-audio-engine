import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import '../audio_backend.dart';
import '../../audio_effect.dart';
import '../../enums.dart';

// Extension to call JavaScript's Float32Array.prototype.set()
extension _JSFloat32ArrayExt on JSFloat32Array {
  external void set(JSFloat32Array data);
}

// ─── Factory entry-point ──────────────────────────────────────────────────────

AudioBackend createWebBackend() => WebAudioBackend();

// ─── Stub class used by the Flutter web plugin registration ──────────────────

class WebAudioBackendPlugin {
  static void registerWith(Object registrar) {}
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// A single active voice in the Web Audio graph.
///
/// Signal path:
///   sourceNode → gainNode → [effectNodes] → [lowPass] → panner → bus → master → destination
///
/// A spatial voice's panner takes one channel (a stereo source is folded to
/// mono before it pans) and it has a [lowPass] filter for muffling.
class _WebVoice {
  final String voiceId;

  /// Key into [WebAudioBackend._sources] — needed to recreate the source
  /// node on resume after a real pause.
  final String sourceId;

  web.AudioBufferSourceNode sourceNode;
  final web.GainNode gainNode;
  final web.StereoPannerNode panner;
  final web.BiquadFilterNode? lowPass;
  final List<web.AudioNode> effectNodes = [];

  double volume;

  /// Playback speed multiplier (independent of pitch).
  double speed;

  /// Pitch multiplier (combined with [speed] into [sourceNode.playbackRate]).
  double pitch;

  bool loop;
  bool protected = false;

  /// [AudioContext.currentTime] at the moment [sourceNode.start()] was called.
  double startTime = 0.0;

  /// Accumulated buffer offset (seconds) — non-zero after a pause/resume cycle.
  double pauseOffset = 0.0;

  /// True while the voice is paused (source stopped, offset recorded).
  bool isPaused = false;

  /// Name of the [WebAudioBackend._busGains] entry this voice routes to.
  String busName;

  _WebVoice({
    required this.voiceId,
    required this.sourceId,
    required this.busName,
    required this.sourceNode,
    required this.gainNode,
    required this.panner,
    this.lowPass,
    this.volume = 1.0,
    this.speed = 1.0,
    this.pitch = 1.0,
    this.loop = false,
  });
}

// ─── Main Implementation ──────────────────────────────────────────────────────

class WebAudioBackend implements AudioBackend {
  web.AudioContext? _ctx;

  /// Per-channel (AudioChannel name) GainNodes, created after init. They
  /// stay at unity: AudioEngine applies channel volumes to each voice, the
  /// same on every platform.
  final Map<String, web.GainNode> _busGains = {};
  web.GainNode? _masterGain;

  /// sourceId → decoded AudioBuffer
  final Map<String, web.AudioBuffer> _sources = {};

  /// voiceId → active voice
  final Map<String, _WebVoice> _voices = {};

  final StreamController<String> _voiceEndedCtrl =
      StreamController<String>.broadcast();

  int _voiceCounter = 0;
  int _sourceCounter = 0;

  /// How fast a placed voice glides to a new gain, pan, pitch or cutoff:
  /// the time constant of [web.AudioParam.setTargetAtTime], short enough to
  /// follow a frame's move, long enough not to click.
  static const double _glideSeconds = 0.015;

  @override
  Stream<String> get voiceEndedStream => _voiceEndedCtrl.stream;

  // ── Lifecycle ───────────────────────────────────────────────────────────────

  @override
  Future<bool> initialize() async {
    try {
      _ctx = web.AudioContext();
      final ctx = _ctx!;

      _masterGain = ctx.createGain();
      _masterGain!.gain.value = 1.0;
      _masterGain!.connect(ctx.destination);

      for (final name in ['music', 'sfx', 'voice', 'ambient']) {
        final bus = ctx.createGain();
        bus.gain.value = 1.0;
        bus.connect(_masterGain!);
        _busGains[name] = bus;
      }

      debugPrint('WebAudioBackend: initialized (Web Audio API)');
      return true;
    } catch (e) {
      debugPrint('WebAudioBackend: init failed — $e');
      return false;
    }
  }

  @override
  Future<void> dispose() async {
    for (final v in _voices.values) {
      try {
        v.sourceNode.stop(0);
      } catch (_) {}
    }
    _voices.clear();
    _sources.clear();
    try {
      await _ctx?.close().toDart;
    } catch (_) {}
    _ctx = null;
    _voiceEndedCtrl.close();
    debugPrint('WebAudioBackend: disposed');
  }

  // ── Source management ───────────────────────────────────────────────────────

  @override
  Future<String?> loadSource(String path, {bool stream = false}) async {
    final ctx = _ctx;
    if (ctx == null) return null;

    // Resolve Flutter asset path to a fetchable URL.
    final url = _assetUrl(path);

    try {
      final response = await web.window.fetch(url.toJS).toDart;
      final arrayBuffer = await response.arrayBuffer().toDart;
      final audioBuffer = await ctx.decodeAudioData(arrayBuffer).toDart;

      final id = 'src_${++_sourceCounter}';
      _sources[id] = audioBuffer;
      return id;
    } catch (e) {
      debugPrint('WebAudioBackend: loadSource($path) failed — $e');
      return null;
    }
  }

  @override
  Future<void> disposeSource(String sourceId) async {
    _sources.remove(sourceId);
  }

  // ── Voice control ───────────────────────────────────────────────────────────

  @override
  Future<String?> playVoice(
    String sourceId, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    String busName = 'sfx',
    bool spatial = false,
    double lowPass = 0,
  }) async {
    final ctx = _ctx;
    final buffer = _sources[sourceId];
    if (ctx == null || buffer == null) return null;

    final voiceId = 'v_${++_voiceCounter}';

    // Source node
    final source = ctx.createBufferSource();
    source.buffer = buffer;
    source.loop = loop;
    source.playbackRate.value = speed * pitch;

    // Per-voice gain
    final gain = ctx.createGain();
    gain.gain.value = volume;

    // Stereo panner: equal power for a mono input. A spatial voice's takes
    // one channel, folding a stereo source to a point.
    final panner = ctx.createStereoPanner();
    if (spatial) {
      panner.channelCount = 1;
      panner.channelCountMode = 'explicit';
    }
    panner.pan.value = pan.clamp(-1.0, 1.0);

    web.BiquadFilterNode? filter;
    if (spatial) {
      filter = ctx.createBiquadFilter();
      filter.type = 'lowpass';
      filter.Q.value = 0.7071; // Butterworth: no bump at the cutoff.
      filter.frequency.value = _cutoff(ctx, lowPass);
    }

    source.connect(gain);

    final voice = _WebVoice(
      voiceId: voiceId,
      sourceId: sourceId,
      busName: busName,
      sourceNode: source,
      gainNode: gain,
      panner: panner,
      lowPass: filter,
      volume: volume,
      speed: speed,
      pitch: pitch,
      loop: loop,
    );
    _wire(voice);
    voice.startTime = ctx.currentTime;
    _voices[voiceId] = voice;

    _listenForEnd(voice);
    source.start(0);
    return voiceId;
  }

  @override
  Future<void> stopVoice(String voiceId) async {
    final voice = _voices.remove(voiceId);
    if (voice == null) return;
    _silence(voice);
  }

  @override
  Future<void> pauseVoice(String voiceId) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null || voice.isPaused) return;

    // Record how far into the buffer the playhead has reached.
    voice.pauseOffset += ctx.currentTime - voice.startTime;
    voice.isPaused = true;

    // Stop the source so it is no longer consuming DSP cycles.
    try {
      voice.sourceNode.onended = null;
      voice.sourceNode.stop(0);
    } catch (_) {}
  }

  @override
  Future<void> resumeVoice(String voiceId) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null || !voice.isPaused) return;

    final buffer = _sources[voice.sourceId];
    if (buffer == null) return;

    // Recreate the source node — AudioBufferSourceNode cannot be restarted.
    final newSource = ctx.createBufferSource();
    newSource.buffer = buffer;
    newSource.loop = voice.loop;
    newSource.playbackRate.value = voice.speed * voice.pitch;
    newSource.connect(voice.gainNode);

    voice.sourceNode = newSource;
    voice.isPaused = false;
    voice.startTime = ctx.currentTime;

    _listenForEnd(voice);
    newSource.start(0, voice.pauseOffset);
  }

  @override
  Future<void> setVoiceVolume(String voiceId, double volume) async {
    final voice = _voices[voiceId];
    if (voice == null) return;
    voice.volume = volume.clamp(0.0, 1.0);
    voice.gainNode.gain.value = voice.volume;
  }

  @override
  Future<void> setVoiceLoop(String voiceId, {required bool loop}) async {
    final voice = _voices[voiceId];
    if (voice == null) return;
    voice.loop = loop;
    voice.sourceNode.loop = loop;
  }

  @override
  Future<void> setVoicePan(String voiceId, double pan) async {
    final voice = _voices[voiceId];
    voice?.panner.pan.value = pan.clamp(-1.0, 1.0);
  }

  @override
  Future<void> setVoicePitch(String voiceId, double pitch) async {
    final voice = _voices[voiceId];
    if (voice == null) return;
    voice.pitch = pitch;
    voice.sourceNode.playbackRate.value = voice.speed * voice.pitch;
  }

  @override
  Future<void> setVoiceSpeed(String voiceId, double speed) async {
    final voice = _voices[voiceId];
    if (voice == null) return;
    voice.speed = speed;
    voice.sourceNode.playbackRate.value = voice.speed * voice.pitch;
  }

  @override
  Future<bool> isVoiceActive(String voiceId) async {
    return _voices.containsKey(voiceId);
  }

  @override
  Future<void> setVoiceProtected(
    String voiceId, {
    required bool protect,
  }) async {
    final voice = _voices[voiceId];
    if (voice != null) voice.protected = protect;
  }

  @override
  Future<void> fadeVoiceVolume(
    String voiceId,
    double target,
    Duration duration,
  ) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null) return;

    // From where the gain is now, whatever ramp was running.
    final now = ctx.currentTime;
    final gain = voice.gainNode.gain;
    gain.cancelScheduledValues(now);
    gain.setValueAtTime(gain.value, now);
    final endTime = now + duration.inMilliseconds / 1000.0;
    gain.linearRampToValueAtTime(target.clamp(0.0, 1.0), endTime);
    voice.volume = target;
  }

  @override
  Future<void> cancelFade(String voiceId) async {
    final voice = _voices[voiceId];
    if (voice == null) return;
    voice.gainNode.gain.cancelScheduledValues(0);
    voice.gainNode.gain.value = voice.volume;
  }

  // ── Bulk operations ──────────────────────────────────────────────────────────

  @override
  Future<void> stopVoices(List<String> voiceIds) async {
    // Web Audio JS calls are synchronous; iterate without per-call await.
    for (final id in List<String>.from(voiceIds)) {
      final voice = _voices.remove(id);
      if (voice != null) _silence(voice);
    }
  }

  @override
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes) async {
    for (final entry in volumes.entries) {
      final voice = _voices[entry.key];
      if (voice == null) continue;
      voice.volume = entry.value.clamp(0.0, 1.0);
      voice.gainNode.gain.value = voice.volume;
    }
  }

  @override
  Future<void> setVoiceMixes(List<String> voiceIds, Float64List mixes) async {
    final ctx = _ctx;
    if (ctx == null) return;
    final now = ctx.currentTime;
    for (var i = 0; i < voiceIds.length; i++) {
      final voice = _voices[voiceIds[i]];
      if (voice == null) continue;
      final at = i * AudioBackend.mixStride;
      voice.volume = mixes[at].clamp(0.0, 1.0);
      voice.pitch = mixes[at + 2];
      // Each glides there, so a sound moving every frame does not click.
      _glide(voice.gainNode.gain, voice.volume, now);
      _glide(voice.panner.pan, mixes[at + 1].clamp(-1.0, 1.0), now);
      _glide(voice.sourceNode.playbackRate, voice.speed * voice.pitch, now);
      if (voice.lowPass case final filter?) {
        _glide(filter.frequency, _cutoff(ctx, mixes[at + 3]), now);
      }
    }
  }

  // ── Global & bus ────────────────────────────────────────────────────────────

  @override
  Future<void> setGlobalVolume(double volume) async {
    _masterGain?.gain.value = volume.clamp(0.0, 1.0);
  }

  /// Bus nodes stay at unity: AudioEngine has already scaled each voice by
  /// its channel's volume, as on every other platform.
  @override
  Future<void> setBusVolume(String name, double volume) async {}

  /// Routes voice output to the named bus instead of master.
  void routeVoiceToBus(String voiceId, String busName) {
    final voice = _voices[voiceId];
    if (voice == null) return;
    voice.busName = busName;
    _wire(voice);
  }

  // ── DSP effects ──────────────────────────────────────────────────────────────

  @override
  Future<void> setVoiceEffect(String voiceId, AudioEffect effect) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null) return;

    // Remove previous effects first.
    _dropEffects(voice);

    web.AudioNode? effectNode;

    switch (effect.type) {
      case AudioEffectType.reverb:
        final conv = ctx.createConvolver();
        // Build a synthetic impulse response parameterised by roomSize.
        final roomSize = effect.params['roomSize'] ?? 0.5;
        final impulse = _buildReverbIR(
          ctx,
          roomSize,
          effect.params['damping'] ?? 0.5,
        );
        conv.buffer = impulse;
        effectNode = conv;

      case AudioEffectType.lowpass:
      case AudioEffectType.highpass:
      case AudioEffectType.bandpass:
      case AudioEffectType.eq:
        final filter = ctx.createBiquadFilter();
        filter.type = _biquadType(effect.type);
        filter.frequency.value = effect.params['frequency'] ?? 1000;
        filter.Q.value = effect.params['q'] ?? 1.0;
        if (effect.type == AudioEffectType.eq) {
          filter.gain.value = effect.params['gain'] ?? 0;
        }
        effectNode = filter;

      case AudioEffectType.distortion:
        final wave = ctx.createWaveShaper();
        final drive = effect.params['drive'] ?? 0.5;
        wave.curve = _buildDistortionCurve(drive);
        wave.oversample = '4x';
        effectNode = wave;

      default:
        // chorus / delay require an AudioWorklet which is not yet implemented.
        debugPrint(
          'WebAudioBackend: ${effect.type.name} effect requires AudioWorklet '
          '— not yet supported on Web, effect skipped.',
        );
        return;
    }

    voice.effectNodes.add(effectNode);
    _wire(voice);
  }

  @override
  Future<void> clearVoiceEffects(String voiceId) async {
    final voice = _voices[voiceId];
    if (voice == null) return;
    _dropEffects(voice);
    _wire(voice);
  }

  // ── Private helpers ──────────────────────────────────────────────────────────

  /// Connects [voice]'s chain, in order — gain → effects → low-pass →
  /// panner → its bus — after cutting whatever it was connected to.
  void _wire(_WebVoice voice) {
    final chain = <web.AudioNode>[
      voice.gainNode,
      ...voice.effectNodes,
      ?voice.lowPass,
      voice.panner,
    ];
    for (final node in chain) {
      node.disconnect();
    }
    for (var i = 0; i + 1 < chain.length; i++) {
      chain[i].connect(chain[i + 1]);
    }
    chain.last.connect(_busGains[voice.busName] ?? _masterGain!);
  }

  void _dropEffects(_WebVoice voice) {
    for (final node in voice.effectNodes) {
      node.disconnect();
    }
    voice.effectNodes.clear();
  }

  /// When [voice]'s source plays to its end: the voice goes, and says so.
  void _listenForEnd(_WebVoice voice) {
    voice.sourceNode.onended = (web.Event _) {
      if (_voices[voice.voiceId] != voice) return;
      _voices.remove(voice.voiceId);
      voice.panner.disconnect();
      if (!_voiceEndedCtrl.isClosed) _voiceEndedCtrl.add(voice.voiceId);
    }.toJS;
  }

  /// Stops [voice]'s source and takes it out of the graph, without an
  /// ended event.
  void _silence(_WebVoice voice) {
    try {
      voice.sourceNode.onended = null;
      voice.sourceNode.stop(0);
    } catch (_) {}
    voice.panner.disconnect();
  }

  /// Moves [param] smoothly to [value], from where it is now.
  void _glide(web.AudioParam param, double value, double now) {
    param.cancelScheduledValues(now);
    param.setTargetAtTime(value, now, _glideSeconds);
  }

  /// [hz] as a low-pass frequency: 0 (open) is the top of the band.
  double _cutoff(web.AudioContext ctx, double hz) {
    final nyquist = ctx.sampleRate / 2;
    return hz <= 0 ? nyquist : math.min(hz, nyquist);
  }

  String _assetUrl(String path) {
    // A package's asset (`packages/<name>/…`) is already a full key.
    final normalised =
        path.startsWith('assets/') || path.startsWith('packages/')
        ? path
        : 'assets/$path';
    return 'assets/$normalised'.replaceAll('assets/assets/', 'assets/');
  }

  String _biquadType(AudioEffectType type) {
    switch (type) {
      case AudioEffectType.lowpass:
        return 'lowpass';
      case AudioEffectType.highpass:
        return 'highpass';
      case AudioEffectType.bandpass:
        return 'bandpass';
      default:
        return 'peaking';
    }
  }

  /// Builds a synthetic exponential-decay impulse response for reverb.
  web.AudioBuffer _buildReverbIR(
    web.AudioContext ctx,
    double roomSize,
    double damping,
  ) {
    const sampleRate = 44100;
    final length = (sampleRate * (0.5 + roomSize * 2.5)).round();
    final impulse = ctx.createBuffer(2, length, sampleRate.toDouble());

    final rng = math.Random();
    for (var channel = 0; channel < 2; channel++) {
      final data = Float32List(length);
      for (var i = 0; i < length; i++) {
        final decay = math.pow(1.0 - damping, i / sampleRate) as double;
        data[i] = (rng.nextDouble() * 2 - 1) * decay;
      }
      // Copy Dart Float32List into the JS AudioBuffer channel.
      final jsChannel = impulse.getChannelData(channel);
      jsChannel.set(data.toJS);
    }
    return impulse;
  }

  /// Builds a wave-shaper curve for soft-clip distortion.
  JSFloat32Array _buildDistortionCurve(double drive) {
    const samples = 256;
    final curve = Float32List(samples);
    final k = drive * 100;
    for (var i = 0; i < samples; i++) {
      final x = (i * 2) / samples - 1;
      curve[i] = ((3 + k) * x * 20 * (math.pi / 180)) / (math.pi + k * x.abs());
    }
    return curve.toJS;
  }
}
