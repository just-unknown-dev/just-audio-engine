// MusicManager and SoundEffectManager: an engine's music and sound effects,
// each by itself.

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/just_audio_engine.dart';

import '../support/fake_audio_backend.dart';

void main() {
  late FakeAudioBackend backend;
  late AudioEngine engine;

  setUp(() async {
    backend = FakeAudioBackend();
    engine = AudioEngine.withBackend(backend);
    await engine.initialize();
  });

  tearDown(() async => engine.dispose());

  test('MusicManager plays, pauses, resumes and stops the music', () async {
    final music = MusicManager(engine);
    await music.play('assets/bgm.ogg', volume: 0.5);
    expect(music.isPlaying, isTrue);
    expect(backend.lastPlay!.volume, closeTo(0.5, 1e-12));
    await music.pause();
    expect(music.isPlaying, isFalse);
    await music.resume();
    expect(music.isPlaying, isTrue);
    await music.stop();
    expect(music.isPlaying, isFalse);
    expect(backend.stoppedVoices, ['v_1']);
  });

  test('MusicManager sets the music channel\'s volume', () {
    MusicManager(engine).setChannelVolume(0.3);
    expect(engine.getChannelVolume(AudioChannel.music), 0.3);
  });

  test('SoundEffectManager plays, places, sets and stops sounds', () async {
    final sfx = SoundEffectManager(engine);
    final id = await sfx.play(
      'assets/hit.wav',
      volume: 0.5,
      position3D: const Audio3DPosition(0, 0, -1),
      settings3D: const Audio3DSettings(rolloff: Audio3DRolloff.none),
    );
    expect(backend.lastPlay!.spatial, isTrue);
    expect(engine.isSfxPlaying(id!), isTrue);
    final other = await sfx.play('assets/ui.wav');
    await sfx.setVolume(other!, 0.25);
    expect(backend.voiceVolumes['v_2'], 0.25);
    await sfx.stop(id);
    expect(engine.isSfxPlaying(id), isFalse);
    await sfx.stopAll();
    expect(engine.debugActiveSfx, isEmpty);
  });

  test('SoundEffectManager sets the sound-effect channel\'s volume', () {
    SoundEffectManager(engine).setChannelVolume(0.4);
    expect(engine.getChannelVolume(AudioChannel.sfx), 0.4);
  });
}
