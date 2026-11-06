// The native player on a real device: what the Dart tests' fake backend
// cannot show. Run on each platform with
//   flutter test integration_test -d <device>
// Checks that need the player's debug probes (debugCounts, debugVoice) run
// where the platform answers them (Windows) and are skipped elsewhere.
// ignore_for_file: invalid_use_of_internal_member

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_audio_engine/just_audio_engine.dart';
// ignore: implementation_imports
import 'package:just_audio_engine/src/backend/native_audio_backend.dart';

import 'dispose_checks.dart';

const _blip = 'assets/audio/blip.wav'; // 0.15 s
const _tone = 'assets/audio/tone.wav'; // 0.5 s, loops seamlessly
const _music = 'assets/audio/music.wav'; // 1.5 s, stereo

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('the native player', () {
    late AudioEngine audio;

    setUp(() async {
      audio = AudioEngine();
      await audio.initialize();
      expect(audio.isInitialized, isTrue);
    });

    tearDown(() async => audio.dispose());

    NativeAudioBackend? native() => audio.backend is NativeAudioBackend
        ? audio.backend as NativeAudioBackend
        : null;

    /// The next voice to end, by itself.
    Future<String> nextEnd() => audio.backend.voiceEndedStream.first;

    testWidgets('a one-shot\'s end comes without another call', (_) async {
      final ended = nextEnd();
      final id = await audio.playSfx(_blip);
      expect(id, isNotNull);
      // No call to the player from here on: the end must come by itself.
      await ended.timeout(const Duration(seconds: 3));
      expect(audio.isSfxPlaying(id!), isFalse);
    });

    testWidgets('a source unloaded while it plays stays until its voice '
        'goes', (_) async {
      final backend = native();
      final before = await backend?.debugCounts();
      if (before == null) return; // The platform has no probe.
      final id = await audio.playSfx(_tone, loop: true);
      await audio.unloadSource(_tone);
      final playing = await backend!.debugCounts();
      expect(playing!['sources'], before['sources']);
      // The voice still holds the sound it plays.
      expect(playing['sourceData'], before['sourceData']! + 1);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await audio.stopSfx(id!);
      final after = await backend.debugCounts();
      expect(after!['sourceData'], before['sourceData']);
    });

    testWidgets('a stream plays from its file and says when it ends', (
      _,
    ) async {
      final stream = await audio.openStream(_music);
      expect(stream, isNotNull);
      final ended = nextEnd();
      await stream!.play(loop: false);
      expect(stream.isPlaying, isTrue);
      await ended.timeout(const Duration(seconds: 5));
      await pumpEventQueue();
      expect(stream.isPlaying, isFalse);
      await stream.dispose();
    });

    testWidgets('a looping stream goes round, pauses and resumes', (_) async {
      final stream = await audio.openStream(_music);
      await stream!.play();
      // Past two ends of the file.
      await Future<void>.delayed(const Duration(milliseconds: 3500));
      expect(stream.isPlaying, isTrue);
      await stream.pause();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(stream.state, AudioState.paused);
      await stream.resume();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(stream.isPlaying, isTrue);
      await stream.dispose();
    });

    testWidgets('a chain of every effect is taken, and the sound plays to its '
        'end', (_) async {
      final ended = nextEnd();
      final id = await audio.playSfx(
        _blip,
        effects: [
          AudioEffect.reverb(roomSize: 0.9, wetLevel: 0.5),
          AudioEffect.lowpass(frequency: 1500),
          AudioEffect.highpass(frequency: 200),
          AudioEffect.eq(frequency: 1000, gain: 6),
        ],
      );
      expect(id, isNotNull);
      await ended.timeout(const Duration(seconds: 3));
    });

    testWidgets('a volume set during a fade is the one kept', (_) async {
      final backend = native();
      final id = await audio.playSfx(_tone, loop: true);
      final voiceId = audio.debugVoiceOf(id!);
      if (backend == null || voiceId == null) return;
      if (await backend.debugVoice(voiceId) == null) return; // No probe.
      await backend.fadeVoiceVolume(voiceId, 0, const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await backend.setVoiceVolume(voiceId, 0.5);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      final voice = await backend.debugVoice(voiceId);
      expect(voice!['volume'], closeTo(0.5, 1e-6));
      expect(voice['fading'], 0);
      await audio.stopSfx(id);
    });

    testWidgets('a fade reaches its target', (_) async {
      final backend = native();
      final id = await audio.playSfx(_tone, loop: true, volume: 1);
      final voiceId = audio.debugVoiceOf(id!);
      if (backend == null || voiceId == null) return;
      if (await backend.debugVoice(voiceId) == null) return; // No probe.
      await backend.fadeVoiceVolume(
        voiceId,
        0.25,
        const Duration(milliseconds: 300),
      );
      await Future<void>.delayed(const Duration(milliseconds: 700));
      final voice = await backend.debugVoice(voiceId);
      expect(voice!['volume'], closeTo(0.25, 1e-6));
      await audio.stopSfx(id);
    });

    testWidgets('3-D sounds are placed every update, and music fades', (
      _,
    ) async {
      final id = await audio.playSfx(
        _tone,
        loop: true,
        position3D: const Audio3DPosition(3, 0, -3),
        settings3D: const Audio3DSettings(maxDistance: 20, farCutoff: 1500),
      );
      for (var i = 0; i < 30; i++) {
        audio
          ..updateSfxPosition(id!, Audio3DPosition(3 - i * 0.2, 0, -3))
          ..update(dt: 1 / 60);
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
      expect(audio.isSfxPlaying(id!), isTrue);
      await audio.playMusic(
        _music,
        fadeIn: true,
        fadeDuration: const Duration(milliseconds: 300),
      );
      expect(audio.isMusicPlaying, isTrue);
      audio
        ..setChannelVolume(AudioChannel.music, 0.5)
        ..update();
      await audio.stopMusic(
        fadeOut: true,
        fadeDuration: const Duration(milliseconds: 200),
      );
      expect(audio.isMusicPlaying, isFalse);
    });

    testWidgets('a missing asset loads nothing and throws nothing', (_) async {
      expect(await audio.playSfx('assets/audio/missing.wav'), isNull);
      expect(await audio.openStream('assets/audio/missing.wav'), isNull);
      if (kIsWeb) return;
      expect(audio.isInitialized, isTrue);
    });
  });

  // Run in this app, not from a file of their own: on desktop,
  // `flutter test integration_test` starts only the first file's app.
  group('dispose', disposeChecks);
}
