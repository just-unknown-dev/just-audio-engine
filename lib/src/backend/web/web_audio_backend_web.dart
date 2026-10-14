import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import '../audio_backend.dart';
import '../../audio_effect.dart';
import '../../audio_3d.dart';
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
///   sourceNode → gainNode → [effectNodes] → pannerNode → busGain → masterGain → destination
class _WebVoice {
  final String voiceId;

  /// Key into [WebAudioBackend._sources] — needed to recreate the source
  /// node on resume after a real pause.
  final String sourceId;

  web.AudioBufferSourceNode sourceNode;
  web.GainNode gainNode;
  web.StereoPannerNode? stereoPanner;
  web.PannerNode? spatialPanner;
  final List<web.AudioNode> effectNodes = [];
  web.AudioNode get outputNode =>
      effectNodes.isNotEmpty ? effectNodes.last : gainNode;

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
  final String busName;

  _WebVoice({
    required this.voiceId,
    required this.sourceId,
    required this.busName,
    required this.sourceNode,
    required this.gainNode,
    this.stereoPanner,
    this.volume = 1.0,
    this.speed = 1.0,
    this.pitch = 1.0,
    this.loop = false,
  });
}

// ─── Main Implementation ──────────────────────────────────────────────────────

class WebAudioBackend implements AudioBackend {
  web.AudioContext? _ctx;

  /// Per-channel (AudioChannel name) GainNodes, created after init.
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

    // Stereo panner (2D pan)
    final panner = ctx.createStereoPanner();
    panner.pan.value = pan.clamp(-1.0, 1.0);

    // Connect: source → gain → panner → [bus or master]
    source.connect(gain);
    gain.connect(panner);

    final busNode = _busGains[busName] ?? _masterGain!;
    panner.connect(busNode);

    final voice = _WebVoice(
      voiceId: voiceId,
      sourceId: sourceId,
      busName: busName,
      sourceNode: source,
      gainNode: gain,
      stereoPanner: panner,
      volume: volume,
      speed: speed,
      pitch: pitch,
      loop: loop,
    );
    voice.startTime = ctx.currentTime;
    _voices[voiceId] = voice;

    // Natural-end callback
    source.onended = (web.Event _) {
      _voices.remove(voiceId);
      if (!_voiceEndedCtrl.isClosed) _voiceEndedCtrl.add(voiceId);
    }.toJS;

    source.start(0);
    return voiceId;
  }

  @override
  Future<void> stopVoice(String voiceId) async {
    final voice = _voices.remove(voiceId);
    if (voice == null) return;
    try {
      voice.sourceNode.onended = null;
      voice.sourceNode.stop(0);
    } catch (_) {}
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

    newSource.onended = (web.Event _) {
      _voices.remove(voiceId);
      if (!_voiceEndedCtrl.isClosed) _voiceEndedCtrl.add(voiceId);
    }.toJS;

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
    voice?.stereoPanner?.pan.value = pan.clamp(-1.0, 1.0);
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

    final endTime = ctx.currentTime + duration.inMilliseconds / 1000.0;
    voice.gainNode.gain.linearRampToValueAtTime(
      target.clamp(0.0, 1.0),
      endTime,
    );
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
      if (voice == null) continue;
      try {
        voice.sourceNode.onended = null;
        voice.sourceNode.stop(0);
      } catch (_) {}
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

  // ── Global & bus ────────────────────────────────────────────────────────────

  @override
  Future<void> setGlobalVolume(double volume) async {
    _masterGain?.gain.value = volume.clamp(0.0, 1.0);
  }

  /// Sets the gain for a named bus (e.g., 'sfx', 'music').
  @override
  Future<void> setBusVolume(String name, double volume) async {
    _busGains[name]?.gain.value = volume.clamp(0.0, 1.0);
  }

  /// Routes voice output to the named bus instead of master.
  void routeVoiceToBus(String voiceId, String busName) {
    final voice = _voices[voiceId];
    final bus = _busGains[busName] ?? _masterGain;
    if (voice == null || bus == null) return;

    // Reconnect panner (or gainNode if no panner) → target bus.
    final out = voice.stereoPanner ?? voice.gainNode as web.AudioNode;
    out.disconnect();
    out.connect(bus);
  }

  // ── Spatial audio ────────────────────────────────────────────────────────────

  @override
  Future<void> setVoice3DPosition(
    String voiceId,
    Audio3DPosition position,
  ) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null) return;

    // Upgrade to 3D panner on first use.
    if (voice.spatialPanner == null) {
      final panner3d = ctx.createPanner();
      panner3d.panningModel = 'HRTF';
      panner3d.distanceModel = 'inverse';

      // Reconnect: gain → panner3d → bus
      voice.gainNode.disconnect();
      voice.stereoPanner?.disconnect();
      voice.gainNode.connect(panner3d);
      final busNode = _busGains[voice.busName] ?? _masterGain!;
      panner3d.connect(busNode);
      voice.spatialPanner = panner3d;
    }

    final p = voice.spatialPanner!;
    p.positionX.value = position.x;
    p.positionY.value = position.y;
    p.positionZ.value = position.z;
  }

  @override
  Future<void> setListener3D(Audio3DListener listener) async {
    final ctx = _ctx;
    if (ctx == null) return;

    final l = ctx.listener;
    l.positionX.value = listener.position.x;
    l.positionY.value = listener.position.y;
    l.positionZ.value = listener.position.z;
    l.forwardX.value = listener.forward.x;
    l.forwardY.value = listener.forward.y;
    l.forwardZ.value = listener.forward.z;
    l.upX.value = listener.up.x;
    l.upY.value = listener.up.y;
    l.upZ.value = listener.up.z;
  }

  // ── DSP effects ──────────────────────────────────────────────────────────────

  @override
  Future<void> setVoiceEffect(String voiceId, AudioEffect effect) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null) return;

    // Remove previous effects first.
    await clearVoiceEffects(voiceId);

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

    // Re-wire: gainNode → effectNode → bus
    voice.gainNode.disconnect();
    voice.gainNode.connect(effectNode);
    final busNode = _busGains[voice.busName] ?? _masterGain!;
    effectNode.connect(busNode);
    voice.effectNodes
      ..clear()
      ..add(effectNode);
  }

  @override
  Future<void> clearVoiceEffects(String voiceId) async {
    final voice = _voices[voiceId];
    if (voice == null) return;

    for (final n in voice.effectNodes) {
      n.disconnect();
    }
    voice.effectNodes.clear();

    // Reconnect gain → bus directly.
    voice.gainNode.disconnect();
    final busNode = _busGains[voice.busName] ?? _masterGain!;
    (voice.stereoPanner ?? voice.gainNode as web.AudioNode).connect(busNode);
  }

  // ── Private helpers ──────────────────────────────────────────────────────────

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
