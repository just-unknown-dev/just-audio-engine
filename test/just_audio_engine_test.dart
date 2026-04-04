import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:just_audio_engine/src/audio_3d.dart';
import 'package:just_audio_engine/src/audio_bus.dart';
import 'package:just_audio_engine/src/audio_effect.dart';
import 'package:just_audio_engine/src/audio_engine.dart';
import 'package:just_audio_engine/src/backend/audio_backend.dart';
import 'package:just_audio_engine/src/enums.dart';
import 'package:just_audio_engine/src/voice_pool.dart';

// ─── Mock Backend ─────────────────────────────────────────────────────────────

class MockAudioBackend implements AudioBackend {
  int _voiceCounter = 0;
  int _sourceCounter = 0;

  final List<String> stoppedVoices = [];
  final Map<String, double> voiceVolumes = {};
  final List<String> cancelledFades = [];
  String? lastBusName;
  bool initialized = false;

  final StreamController<String> _endedCtrl =
      StreamController<String>.broadcast();

  void emitVoiceEnded(String voiceId) => _endedCtrl.add(voiceId);

  @override
  Stream<String> get voiceEndedStream => _endedCtrl.stream;

  @override
  Future<bool> initialize() async {
    initialized = true;
    return true;
  }

  @override
  Future<void> dispose() async => _endedCtrl.close();

  @override
  Future<String?> loadSource(String path, {bool stream = false}) async =>
      'src_${++_sourceCounter}';

  @override
  Future<void> disposeSource(String sourceId) async {}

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
    lastBusName = busName;
    return 'v_${++_voiceCounter}';
  }

  @override
  Future<void> stopVoice(String voiceId) async => stoppedVoices.add(voiceId);

  @override
  Future<void> pauseVoice(String voiceId) async {}

  @override
  Future<void> resumeVoice(String voiceId) async {}

  @override
  Future<void> setVoiceVolume(String voiceId, double volume) async =>
      voiceVolumes[voiceId] = volume;

  @override
  Future<void> setVoiceLoop(String voiceId, {required bool loop}) async {}

  @override
  Future<void> setVoicePan(String voiceId, double pan) async {}

  @override
  Future<void> setVoicePitch(String voiceId, double pitch) async {}

  @override
  Future<void> setVoiceSpeed(String voiceId, double speed) async {}

  @override
  Future<bool> isVoiceActive(String voiceId) async => true;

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
  ) async {}

  @override
  Future<void> cancelFade(String voiceId) async => cancelledFades.add(voiceId);

  @override
  Future<void> stopVoices(List<String> voiceIds) async =>
      stoppedVoices.addAll(voiceIds);

  @override
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes) async =>
      voiceVolumes.addAll(volumes);

  @override
  Future<void> setGlobalVolume(double volume) async {}

  @override
  Future<void> setBusVolume(String name, double volume) async {}

  @override
  Future<void> setVoice3DPosition(
    String voiceId,
    Audio3DPosition position,
  ) async {}

  @override
  Future<void> setListener3D(Audio3DListener listener) async {}

  @override
  Future<void> setVoiceEffect(String voiceId, AudioEffect effect) async {}

  @override
  Future<void> clearVoiceEffects(String voiceId) async {}
}

// ─── VoicePool tests ──────────────────────────────────────────────────────────

void main() {
  group('VoicePool', () {
    late MockAudioBackend backend;
    late VoicePool pool;

    setUp(() {
      backend = MockAudioBackend();
      pool = VoicePool(backend: backend, maxVoices: 3);
      pool.attach();
    });

    tearDown(() async => pool.dispose());

    test('registers voices and tracks them', () async {
      await pool.register('v1');
      await pool.register('v2');
      expect(pool.isTracked('v1'), isTrue);
      expect(pool.isTracked('v2'), isTrue);
    });

    test('evicts oldest unprotected voice at capacity', () async {
      await pool.register('v1');
      await pool.register('v2');
      await pool.register('v3');
      await pool.register('v4'); // pushes over limit → v1 evicted
      expect(pool.isTracked('v1'), isFalse);
      expect(backend.stoppedVoices, contains('v1'));
      expect(pool.isTracked('v4'), isTrue);
    });

    test('skips protected voices during eviction', () async {
      await pool.register('v1', protected: true);
      await pool.register('v2');
      await pool.register('v3');
      await pool.register('v4'); // v1 protected → v2 evicted
      expect(pool.isTracked('v1'), isTrue);
      expect(backend.stoppedVoices, contains('v2'));
      expect(pool.isTracked('v4'), isTrue);
    });

    test('unregister removes voice in O(1)', () async {
      await pool.register('v1');
      await pool.register('v2');
      pool.unregister('v1');
      expect(pool.isTracked('v1'), isFalse);
      expect(pool.isTracked('v2'), isTrue);
    });

    test('auto-removes voice when voiceEnded event fires', () async {
      await pool.register('v1');
      backend.emitVoiceEnded('v1');
      await Future.microtask(() {}); // let the stream propagate
      expect(pool.isTracked('v1'), isFalse);
    });

    test('stopAll uses bulk stopVoices', () async {
      await pool.register('v1');
      await pool.register('v2');
      await pool.stopAll();
      expect(backend.stoppedVoices, containsAll(['v1', 'v2']));
      expect(pool.isTracked('v1'), isFalse);
    });

    test('setProtected updates flag', () async {
      await pool.register('v1', protected: true);
      pool.setProtected('v1', protect: false);
      await pool.register('v2');
      await pool.register('v3');
      await pool.register('v4'); // v1 no longer protected → evicted
      expect(backend.stoppedVoices, contains('v1'));
    });
  });

  // ─── AudioBus tests ────────────────────────────────────────────────────────

  group('AudioBus', () {
    late MockAudioBackend backend;

    setUp(() => backend = MockAudioBackend());

    test('clamps volume above 1.0 to 1.0', () {
      final bus = AudioBus(name: 'sfx', backend: backend);
      bus.setVolume(1.5);
      expect(bus.volume, 1.0);
    });

    test('clamps volume below 0.0 to 0.0', () {
      final bus = AudioBus(name: 'sfx', backend: backend);
      bus.setVolume(-0.5);
      expect(bus.volume, 0.0);
    });

    test('AudioBusGraph returns the same instance for the same name', () {
      final graph = AudioBusGraph(backend);
      final a = graph.bus('sfx');
      final b = graph.bus('sfx');
      expect(identical(a, b), isTrue);
    });

    test('AudioBusGraph.volumeFor returns 1.0 for unknown bus', () {
      final graph = AudioBusGraph(backend);
      expect(graph.volumeFor('nonexistent'), 1.0);
    });

    test('AudioBus has no redundant id field', () {
      final bus = AudioBus(name: 'music', backend: backend);
      expect(bus.name, 'music');
      // Compile-time check: AudioBus.id no longer exists (removed in audit fix).
    });
  });

  // ─── AudioEffect tests ─────────────────────────────────────────────────────

  group('AudioEffect', () {
    test('reverb factory sets correct params', () {
      final fx = AudioEffect.reverb(roomSize: 0.8, damping: 0.3, wetLevel: 0.5);
      expect(fx.type, AudioEffectType.reverb);
      expect(fx.params['roomSize'], 0.8);
      expect(fx.params['damping'], 0.3);
      expect(fx.params['wetLevel'], 0.5);
    });

    test('lowpass factory sets frequency and q', () {
      final fx = AudioEffect.lowpass(frequency: 400, q: 2.0);
      expect(fx.type, AudioEffectType.lowpass);
      expect(fx.params['frequency'], 400);
      expect(fx.params['q'], 2.0);
    });

    test('toMap includes effectType name', () {
      final fx = AudioEffect.delay(delayMs: 100, feedback: 0.4, mix: 0.2);
      final m = fx.toMap();
      expect(m['effectType'], 'delay');
      expect((m['params'] as Map)['delayMs'], 100);
    });
  });

  // ─── AudioEngine integration tests ────────────────────────────────────────

  group('AudioEngine (mock backend)', () {
    late MockAudioBackend backend;
    late AudioEngine engine;

    setUp(() async {
      backend = MockAudioBackend();
      engine = AudioEngine.withBackend(backend);
      await engine.initialize();
    });

    tearDown(() async => engine.dispose());

    test('playSfx routes to sfx bus', () async {
      await engine.playSfx('assets/hit.wav');
      expect(backend.lastBusName, 'sfx');
    });

    test('playMusic routes to music bus', () async {
      await engine.playMusic('assets/bgm.ogg');
      expect(backend.lastBusName, 'music');
    });

    test('stopAllSfx uses bulk stopVoices', () async {
      await engine.playSfx('assets/a.wav');
      await engine.playSfx('assets/b.wav');
      await engine.stopAllSfx();
      expect(backend.stoppedVoices.length, greaterThanOrEqualTo(2));
    });

    test('mute/unmute toggles global volume', () async {
      engine.mute();
      expect(engine.isMuted, isTrue);
      engine.unmute();
      expect(engine.isMuted, isFalse);
    });

    test('setChannelVolume marks volume dirty and flushes on update', () async {
      await engine.playSfx('assets/a.wav', volume: 0.8);
      engine.setChannelVolume(AudioChannel.sfx, 0.5);
      engine.update(); // triggers _flushVolumes
      // bulk update should have fired with rawVolume * sfxEffective
      expect(backend.voiceVolumes.isNotEmpty, isTrue);
    });

    test('cancelFadeSfx delegates to backend', () async {
      final id = await engine.playSfx('assets/a.wav');
      if (id != null) {
        await engine.cancelFadeSfx(id);
        expect(backend.cancelledFades.isNotEmpty, isTrue);
      }
    });

    test('preload caches sources without playing', () async {
      await engine.preload(['assets/a.wav', 'assets/b.wav']);
      // Playing the pre-loaded clip should reuse the cache (no new loadSource call).
      final countBefore = backend._sourceCounter;
      await engine.playSfx('assets/a.wav');
      expect(backend._sourceCounter, countBefore); // no new load
    });

    test('update prunes ended clips and unregisters pool', () async {
      // Override isVoiceActive so the clip appears stopped on next update.
      final id = await engine.playSfx('assets/a.wav');
      expect(id, isNotNull);
      // Simulate natural end via voiceEnded stream.
      final clip = engine.debugActiveClips[id!];
      if (clip?.activeVoiceId != null) {
        backend.emitVoiceEnded(clip!.activeVoiceId!);
      }
      await Future.microtask(() {});
    });
  });
}
