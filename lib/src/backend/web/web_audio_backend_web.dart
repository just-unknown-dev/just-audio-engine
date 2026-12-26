import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;
import 'dart:ui_web' as ui_web;

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import '../audio_asset_key.dart';
import '../audio_backend.dart';
import '../audio_effect.dart';
import 'playback_clock.dart';
import 'reverb_impulse.dart';

/// The web's [AudioBackend], made by `createAudioBackend` through the
/// conditional import.
@internal
AudioBackend createWebBackend() => WebAudioBackend();

/// The web plugin's registration. Flutter's generated web registrant
/// imports this file by its path in pubspec.yaml and calls [registerWith];
/// the backend itself needs nothing registered.
class WebAudioBackendPlugin {
  /// Called by the generated registrant; does nothing.
  static void registerWith(Object registrar) {}
}

/// One stage of a voice's effects: where sound goes in and comes out, and
/// every node in it.
final class _Stage {
  _Stage(this.input, this.output, this.nodes);

  final web.AudioNode input;
  final web.AudioNode output;
  final List<web.AudioNode> nodes;
}

/// A single playing voice in the Web Audio graph.
///
/// Signal path:
///   source → gainNode → [effects] → [lowPass] → panner → master → output
///
/// The source is a buffer source (recreated on each resume) for a decoded
/// source, or a media element read as it plays for a streamed one. A
/// spatial voice's panner takes one channel (a stereo source is folded to
/// mono before it pans) and it has a [lowPass] filter for muffling.
final class _WebVoice {
  _WebVoice({
    required this.voiceId,
    required this.gainNode,
    required this.panner,
    required this.lowPass,
    required this.volume,
    required this.speed,
    required this.pitch,
    required this.loop,
    this.buffer,
    this.element,
  });

  final String voiceId;

  /// What a decoded voice plays; null for a streamed one.
  final web.AudioBuffer? buffer;

  /// The node playing [buffer] now; null while paused.
  web.AudioBufferSourceNode? sourceNode;

  /// What a streamed voice plays from; null for a decoded one.
  final web.HTMLAudioElement? element;

  /// [element]'s node in the graph, made once (an element takes one).
  web.MediaElementAudioSourceNode? elementNode;

  final web.GainNode gainNode;
  final web.StereoPannerNode panner;
  final web.BiquadFilterNode? lowPass;
  final List<_Stage> effects = [];

  /// Where a decoded voice is in its buffer.
  final PlaybackClock clock = PlaybackClock();

  double volume;

  /// Playback speed multiplier (independent of pitch).
  double speed;

  /// Pitch multiplier; the voice plays at [speed] × [pitch].
  double pitch;

  bool loop;
  bool isPaused = false;

  double get rate => speed * pitch;
}

/// The Web Audio API's player, through `package:web` (no `dart:html`).
@internal
class WebAudioBackend implements AudioBackend, AudioSourceSizes {
  web.AudioContext? _ctx;
  web.GainNode? _masterGain;

  /// sourceId → decoded buffer.
  final Map<String, web.AudioBuffer> _buffers = {};

  /// sourceId → the URL a streamed source plays from.
  final Map<String, String> _streamUrls = {};

  /// voiceId → active voice.
  final Map<String, _WebVoice> _voices = {};

  /// Reverb impulses by (room size, damping, sample rate): each is built
  /// once, not on every sound.
  final Map<(double, double, double), web.AudioBuffer> _impulses = {};

  final StreamController<String> _voiceEndedCtrl =
      StreamController<String>.broadcast();

  int _voiceCounter = 0;
  int _sourceCounter = 0;

  /// How fast a placed voice glides to a new gain, pan, pitch or cutoff:
  /// the time constant of [web.AudioParam.setTargetAtTime], short enough to
  /// follow a frame's move, long enough not to click.
  static const double _glideSeconds = 0.015;

  /// Impulses kept at most.
  static const int _maxImpulses = 8;

  /// The URL [path] (an asset key, or a bare path under `assets/`) is
  /// fetched from: Flutter's own mapping, which puts an asset whose key is
  /// `assets/a.wav` at `assets/assets/a.wav` and honours the app's asset
  /// base.
  @visibleForTesting
  static String assetUrl(String path) =>
      ui_web.assetManager.getAssetUrl(audioAssetKey(path));

  @override
  Stream<String> get voiceEndedStream => _voiceEndedCtrl.stream;

  // ── Lifecycle ───────────────────────────────────────────────────────────────

  @override
  Future<bool> initialize() async {
    try {
      final ctx = _ctx = web.AudioContext();
      _masterGain = ctx.createGain()..gain.value = 1.0;
      _masterGain!.connect(ctx.destination);
      // Made outside a gesture, a context waits for one.
      if (ctx.state == 'suspended') {
        unawaited(
          ctx.resume().toDart.then<void>(
            (_) {},
            onError: (Object e) => debugPrint('WebAudioBackend: $e'),
          ),
        );
      }
      return true;
    } catch (e) {
      debugPrint('WebAudioBackend: init failed: $e');
      return false;
    }
  }

  @override
  Future<void> dispose() async {
    for (final voice in _voices.values) {
      _silence(voice);
    }
    _voices.clear();
    _buffers.clear();
    _streamUrls.clear();
    _impulses.clear();
    try {
      await _ctx?.close().toDart;
    } catch (_) {}
    _ctx = null;
    _masterGain = null;
    if (!_voiceEndedCtrl.isClosed) await _voiceEndedCtrl.close();
  }

  // ── Source management ───────────────────────────────────────────────────────

  @override
  Future<String?> loadSource(String path, {bool stream = false}) async {
    final ctx = _ctx;
    if (ctx == null) return null;
    final url = assetUrl(path);

    if (stream) {
      // Read by a media element as it plays: nothing is fetched now.
      final id = 'src_${++_sourceCounter}';
      _streamUrls[id] = url;
      return id;
    }
    try {
      final response = await web.window.fetch(url.toJS).toDart;
      if (!response.ok) {
        debugPrint('WebAudioBackend: $url answered ${response.status}');
        return null;
      }
      final bytes = await response.arrayBuffer().toDart;
      final buffer = await ctx.decodeAudioData(bytes).toDart;
      final id = 'src_${++_sourceCounter}';
      _buffers[id] = buffer;
      return id;
    } catch (e) {
      debugPrint('WebAudioBackend: loadSource($path) failed: $e');
      return null;
    }
  }

  @override
  int? bytesOf(String sourceId) => switch (_buffers[sourceId]) {
    final buffer? => buffer.length * buffer.numberOfChannels * 4,
    null => null,
  };

  @override
  Future<void> disposeSource(String sourceId) async {
    // A voice playing it keeps its own reference, and plays on.
    _buffers.remove(sourceId);
    _streamUrls.remove(sourceId);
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
    bool spatial = false,
    double lowPass = 0,
  }) async {
    final ctx = _ctx;
    final buffer = _buffers[sourceId];
    final url = _streamUrls[sourceId];
    if (ctx == null || (buffer == null && url == null)) return null;

    final gain = ctx.createGain()..gain.value = volume.clamp(0.0, 1.0);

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
      filter = ctx.createBiquadFilter()..type = 'lowpass';
      // Butterworth, no bump at the cutoff (a low-pass Q is in dB).
      filter.Q.value = _decibels(0.7071);
      filter.frequency.value = _cutoff(ctx, lowPass);
    }

    web.HTMLAudioElement? element;
    if (buffer == null) {
      element = web.HTMLAudioElement()
        ..src = url!
        ..loop = loop
        ..preservesPitch = false
        ..playbackRate = speed * pitch;
    }

    final voice = _WebVoice(
      voiceId: 'v_${++_voiceCounter}',
      buffer: buffer,
      element: element,
      gainNode: gain,
      panner: panner,
      lowPass: filter,
      volume: volume.clamp(0.0, 1.0),
      speed: speed,
      pitch: pitch,
      loop: loop,
    );
    voice.clock.retime(ctx.currentTime, voice.rate);
    _voices[voice.voiceId] = voice;
    _wire(voice);
    _start(ctx, voice);
    return voice.voiceId;
  }

  @override
  Future<void> stopVoice(String voiceId) async {
    final voice = _voices.remove(voiceId);
    if (voice != null) _silence(voice);
  }

  @override
  Future<void> pauseVoice(String voiceId) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null || voice.isPaused) return;
    voice.isPaused = true;
    if (voice.element case final element?) {
      element.pause();
      return;
    }
    // The buffer advanced at the voice's rate, not by the wall clock.
    voice.clock.pause(ctx.currentTime);
    _dropSourceNode(voice);
  }

  @override
  Future<void> resumeVoice(String voiceId) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null || !voice.isPaused) return;
    voice.isPaused = false;
    _start(ctx, voice);
  }

  @override
  Future<void> setVoiceVolume(String voiceId, double volume) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null) return;
    voice.volume = volume.clamp(0.0, 1.0);
    _hold(voice.gainNode.gain, voice.volume, ctx.currentTime);
  }

  @override
  Future<void> setVoiceLoop(String voiceId, {required bool loop}) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null) return;
    voice.loop = loop;
    voice.element?.loop = loop;
    if (voice.buffer case final buffer?) {
      // From here on, where it is counts within one pass.
      voice.clock.fold(ctx.currentTime, buffer.duration);
      voice.sourceNode?.loop = loop;
    }
  }

  @override
  Future<void> setVoicePan(String voiceId, double pan) async {
    _voices[voiceId]?.panner.pan.value = pan.clamp(-1.0, 1.0);
  }

  @override
  Future<void> setVoicePitch(String voiceId, double pitch) async {
    final voice = _voices[voiceId];
    if (voice == null) return;
    voice.pitch = pitch;
    _applyRate(voice, glide: false);
  }

  @override
  Future<void> setVoiceSpeed(String voiceId, double speed) async {
    final voice = _voices[voiceId];
    if (voice == null) return;
    voice.speed = speed;
    _applyRate(voice, glide: false);
  }

  @override
  Future<bool> isVoiceActive(String voiceId) async =>
      _voices.containsKey(voiceId);

  @override
  Future<void> setVoiceProtected(
    String voiceId, {
    required bool protect,
  }) async {}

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
    final from = gain.value;
    gain.cancelScheduledValues(now);
    gain.setValueAtTime(from, now);
    final endTime = now + duration.inMicroseconds / 1e6;
    gain.linearRampToValueAtTime(target.clamp(0.0, 1.0), endTime);
    voice.volume = target.clamp(0.0, 1.0);
  }

  @override
  Future<void> cancelFade(String voiceId) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null) return;
    // Where the ramp has got to is where it stays.
    final reached = voice.gainNode.gain.value;
    voice.volume = reached;
    _hold(voice.gainNode.gain, reached, ctx.currentTime);
  }

  // ── Bulk operations ──────────────────────────────────────────────────────────

  @override
  Future<void> stopVoices(List<String> voiceIds) async {
    for (final id in List<String>.of(voiceIds)) {
      final voice = _voices.remove(id);
      if (voice != null) _silence(voice);
    }
  }

  @override
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes) async {
    final ctx = _ctx;
    if (ctx == null) return;
    final now = ctx.currentTime;
    for (final MapEntry(key: id, value: volume) in volumes.entries) {
      final voice = _voices[id];
      if (voice == null) continue;
      voice.volume = volume.clamp(0.0, 1.0);
      _hold(voice.gainNode.gain, voice.volume, now);
    }
  }

  @override
  Future<void> setVoiceMixes(List<String> voiceIds, Float64List mixes) async {
    final ctx = _ctx;
    if (ctx == null) return;
    final now = ctx.currentTime;
    final count = math.min(
      voiceIds.length,
      mixes.length ~/ AudioBackend.mixStride,
    );
    for (var i = 0; i < count; i++) {
      final voice = _voices[voiceIds[i]];
      if (voice == null) continue;
      final at = i * AudioBackend.mixStride;
      voice.volume = mixes[at].clamp(0.0, 1.0);
      voice.pitch = mixes[at + 2];
      // Each glides there, so a sound moving every frame does not click.
      _glide(voice.gainNode.gain, voice.volume, now);
      _glide(voice.panner.pan, mixes[at + 1].clamp(-1.0, 1.0), now);
      _applyRate(voice, glide: true);
      if (voice.lowPass case final filter?) {
        _glide(filter.frequency, _cutoff(ctx, mixes[at + 3]), now);
      }
    }
  }

  // ── Global ──────────────────────────────────────────────────────────────────

  @override
  Future<void> setGlobalVolume(double volume) async {
    _masterGain?.gain.value = volume.clamp(0.0, 1.0);
  }

  // ── Effects ──────────────────────────────────────────────────────────────────

  @override
  Future<void> setVoiceEffects(
    String voiceId,
    List<AudioEffect> effects,
  ) async {
    final ctx = _ctx;
    final voice = _voices[voiceId];
    if (ctx == null || voice == null) return;
    _dropEffects(voice);
    for (final effect in effects) {
      try {
        voice.effects.add(_stage(ctx, effect));
      } catch (e) {
        // One effect the browser refuses costs that effect, not the voice.
        debugPrint('WebAudioBackend: ${effect.type.name} skipped: $e');
      }
    }
    _wire(voice);
  }

  // ── Private helpers ──────────────────────────────────────────────────────────

  /// Starts [voice] (or resumes it) from where its clock says.
  void _start(web.AudioContext ctx, _WebVoice voice) {
    if (voice.element case final element?) {
      if (voice.elementNode == null) {
        final node = ctx.createMediaElementSource(element);
        node.connect(voice.gainNode);
        voice.elementNode = node;
      }
      element.onended = ((web.Event _) {
        if (identical(_voices[voice.voiceId], voice) && !voice.loop) {
          _end(voice);
        }
      }).toJS;
      element.onerror = ((web.Event _) {
        if (!identical(_voices[voice.voiceId], voice)) return;
        debugPrint('WebAudioBackend: ${element.src} could not be played');
        _end(voice);
      }).toJS;
      unawaited(
        element.play().toDart.then<void>(
          (_) {},
          onError: (Object e) => debugPrint('WebAudioBackend: $e'),
        ),
      );
      return;
    }
    final buffer = voice.buffer!;
    final node = ctx.createBufferSource()
      ..buffer = buffer
      ..loop = voice.loop;
    node.playbackRate.value = voice.rate;
    node.connect(voice.gainNode);
    voice.sourceNode = node;
    node.onended = ((web.Event _) {
      // A node a pause or a stop let go of says nothing.
      if (identical(_voices[voice.voiceId], voice) &&
          identical(voice.sourceNode, node)) {
        _end(voice);
      }
    }).toJS;
    final now = ctx.currentTime;
    final offset = voice.clock.position(
      now,
      duration: buffer.duration,
      loop: voice.loop,
    );
    voice.clock.start(now);
    node.start(0, offset);
  }

  /// [voice] played to its end: it goes, and says so.
  void _end(_WebVoice voice) {
    _voices.remove(voice.voiceId);
    _silence(voice);
    if (!_voiceEndedCtrl.isClosed) _voiceEndedCtrl.add(voice.voiceId);
  }

  /// Stops [voice]'s source and takes it out of the graph, with no ended
  /// event.
  void _silence(_WebVoice voice) {
    _dropSourceNode(voice);
    if (voice.element case final element?) {
      element
        ..onended = null
        ..onerror = null
        ..pause()
        ..removeAttribute('src')
        ..load();
      voice.elementNode?.disconnect();
    }
    voice.panner.disconnect();
  }

  void _dropSourceNode(_WebVoice voice) {
    final node = voice.sourceNode;
    if (node == null) return;
    voice.sourceNode = null;
    node.onended = null;
    try {
      node.stop(0);
    } catch (_) {}
    node.disconnect();
  }

  /// Plays [voice] at its rate: the clock is told first, so where it is
  /// stays right.
  void _applyRate(_WebVoice voice, {required bool glide}) {
    final ctx = _ctx;
    if (ctx == null) return;
    final now = ctx.currentTime;
    if (voice.buffer != null && voice.clock.rate != voice.rate) {
      voice.clock.retime(now, voice.rate);
    }
    if (voice.element case final element?) {
      element.playbackRate = voice.rate.clamp(0.0625, 16.0);
    } else if (voice.sourceNode case final node?) {
      if (glide) {
        _glide(node.playbackRate, voice.rate, now);
      } else {
        _hold(node.playbackRate, voice.rate, now);
      }
    }
  }

  /// Connects [voice]'s chain, in order (gain → effects → low-pass →
  /// panner → master), after cutting what each part fed before. The links
  /// inside an effect stage stay.
  void _wire(_WebVoice voice) {
    final master = _masterGain;
    if (master == null) return;
    voice.gainNode.disconnect();
    for (final stage in voice.effects) {
      stage.output.disconnect();
    }
    voice.lowPass?.disconnect();
    voice.panner.disconnect();

    web.AudioNode last = voice.gainNode;
    for (final stage in voice.effects) {
      last.connect(stage.input);
      last = stage.output;
    }
    if (voice.lowPass case final filter?) {
      last.connect(filter);
      last = filter;
    }
    last.connect(voice.panner);
    voice.panner.connect(master);
  }

  void _dropEffects(_WebVoice voice) {
    for (final stage in voice.effects) {
      for (final node in stage.nodes) {
        node.disconnect();
      }
    }
    voice.effects.clear();
  }

  /// The nodes of one effect.
  _Stage _stage(web.AudioContext ctx, AudioEffect effect) {
    final p = effect.params;
    switch (effect.type) {
      case AudioEffectType.reverb:
        final wet = (p['wetLevel'] ?? 0.33).clamp(0.0, 1.0);
        final input = ctx.createGain();
        final output = ctx.createGain();
        final dry = ctx.createGain()..gain.value = 1 - wet;
        final send = ctx.createGain()..gain.value = wet;
        final room = ctx.createConvolver()
          ..buffer = _impulse(ctx, p['roomSize'] ?? 0.5, p['damping'] ?? 0.5);
        input
          ..connect(dry)
          ..connect(room);
        dry.connect(output);
        room.connect(send);
        send.connect(output);
        return _Stage(input, output, [input, dry, room, send, output]);
      case AudioEffectType.lowpass:
      case AudioEffectType.highpass:
        final filter = ctx.createBiquadFilter()
          ..type = effect.type == AudioEffectType.lowpass
              ? 'lowpass'
              : 'highpass';
        filter.frequency.value = _cutoff(ctx, p['frequency'] ?? 1000);
        // Their Q is a resonance in dB: q 0.7071 (Butterworth) is −3 dB.
        filter.Q.value = _decibels(p['q'] ?? 0.7071);
        return _Stage(filter, filter, [filter]);
      case AudioEffectType.eq:
        final filter = ctx.createBiquadFilter()..type = 'peaking';
        filter.frequency.value = _cutoff(ctx, p['frequency'] ?? 1000);
        filter.Q.value = math.max(p['q'] ?? 1.0, 0.0001);
        filter.gain.value = p['gain'] ?? 0;
        return _Stage(filter, filter, [filter]);
    }
  }

  /// The reverb impulse at the context's own rate (a convolver refuses any
  /// other), built once for each room.
  web.AudioBuffer _impulse(
    web.AudioContext ctx,
    double roomSize,
    double damping,
  ) {
    final rate = ctx.sampleRate;
    final key = (roomSize, damping, rate);
    if (_impulses[key] case final cached?) return cached;
    final ir = ReverbImpulse.build(
      sampleRate: rate,
      roomSize: roomSize,
      damping: damping,
    );
    final buffer = ctx.createBuffer(2, ir.frames, rate)
      ..copyToChannel(ir.left.toJS, 0)
      ..copyToChannel(ir.right.toJS, 1);
    if (_impulses.length >= _maxImpulses) {
      _impulses.remove(_impulses.keys.first);
    }
    return _impulses[key] = buffer;
  }

  /// Moves [param] smoothly to [value], from where it is now.
  void _glide(web.AudioParam param, double value, double now) {
    param.cancelScheduledValues(now);
    param.setTargetAtTime(value, now, _glideSeconds);
  }

  /// Sets [param] to [value] now, ending any ramp or glide on it.
  void _hold(web.AudioParam param, double value, double now) {
    param.cancelScheduledValues(now);
    param.setValueAtTime(value, now);
  }

  /// [hz] as a filter frequency: 0 (open) is the top of the band.
  double _cutoff(web.AudioContext ctx, double hz) {
    final nyquist = ctx.sampleRate / 2;
    return hz <= 0 ? nyquist : math.min(hz, nyquist);
  }

  static double _decibels(double q) =>
      20 * math.log(q <= 0 ? 0.7071 : q) / math.ln10;
}
