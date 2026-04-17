import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/src/audio_3d.dart';
import 'package:just_audio_engine/src/audio_effect.dart';
import 'package:just_audio_engine/src/backend/audio_backend.dart';
import 'package:just_audio_engine/src/voice_pool.dart';

void main() {
  test(
    'voice pool evicts oldest unprotected voice and stops all on dispose',
    () async {
      final backend = _FakeAudioBackend();
      final pool = VoicePool(backend: backend, maxVoices: 2);

      pool.attach();
      await pool.register('voice-1');
      await pool.register('voice-2', protected: true);
      await pool.register('voice-3');

      expect(backend.stoppedVoices, contains('voice-1'));
      expect(pool.isTracked('voice-2'), isTrue);
      expect(pool.isTracked('voice-3'), isTrue);

      await pool.dispose();

      expect(backend.stopVoicesCalls, isNotEmpty);
      expect(pool.isTracked('voice-2'), isFalse);
      expect(pool.isTracked('voice-3'), isFalse);
    },
  );
}

class _FakeAudioBackend implements AudioBackend {
  final StreamController<String> _controller =
      StreamController<String>.broadcast();
  final List<String> stoppedVoices = <String>[];
  final List<List<String>> stopVoicesCalls = <List<String>>[];

  @override
  Stream<String> get voiceEndedStream => _controller.stream;

  @override
  Future<void> cancelFade(String voiceId) async {}

  @override
  Future<void> clearVoiceEffects(String voiceId) async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }

  @override
  Future<void> disposeSource(String sourceId) async {}

  @override
  Future<void> fadeVoiceVolume(
    String voiceId,
    double target,
    Duration duration,
  ) async {}

  @override
  Future<bool> initialize() async => true;

  @override
  Future<bool> isVoiceActive(String voiceId) async => true;

  @override
  Future<String?> loadSource(String path, {bool stream = false}) async => path;

  @override
  Future<String?> playVoice(
    String sourceId, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    String busName = 'sfx',
  }) async => 'voice';

  @override
  Future<void> pauseVoice(String voiceId) async {}

  @override
  Future<void> resumeVoice(String voiceId) async {}

  @override
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes) async {}

  @override
  Future<void> setBusVolume(String name, double volume) async {}

  @override
  Future<void> setGlobalVolume(double volume) async {}

  @override
  Future<void> setListener3D(Audio3DListener listener) async {}

  @override
  Future<void> setVoice3DPosition(
    String voiceId,
    Audio3DPosition position,
  ) async {}

  @override
  Future<void> setVoiceEffect(String voiceId, AudioEffect effect) async {}

  @override
  Future<void> setVoiceLoop(String voiceId, {required bool loop}) async {}

  @override
  Future<void> setVoicePan(String voiceId, double pan) async {}

  @override
  Future<void> setVoicePitch(String voiceId, double pitch) async {}

  @override
  Future<void> setVoiceProtected(
    String voiceId, {
    required bool protect,
  }) async {}

  @override
  Future<void> setVoiceSpeed(String voiceId, double speed) async {}

  @override
  Future<void> setVoiceVolume(String voiceId, double volume) async {}

  @override
  Future<void> stopVoice(String voiceId) async {
    stoppedVoices.add(voiceId);
  }

  @override
  Future<void> stopVoices(List<String> voiceIds) async {
    stopVoicesCalls.add(List<String>.from(voiceIds));
    stoppedVoices.addAll(voiceIds);
  }
}
