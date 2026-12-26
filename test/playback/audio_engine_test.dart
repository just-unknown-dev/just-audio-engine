// AudioEngine over a fake backend: what it asks the backend for, sound by
// sound, and its life from construction to dispose.

import 'dart:async';

import 'package:fake_async/fake_async.dart';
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

  group('sound effects', () {
    test('play at their own volume times their channel\'s', () async {
      engine.setChannelVolume(AudioChannel.sfx, 0.5);
      await engine.playSfx('assets/hit.wav', volume: 0.8);
      expect(backend.lastPlay!.volume, closeTo(0.4, 1e-12));
    });

    test('a sound plays on the channel it is given', () async {
      engine.setChannelVolume(AudioChannel.ambient, 0.5);
      await engine.playSfx('assets/wind.wav', channel: AudioChannel.ambient);
      expect(backend.lastPlay!.volume, closeTo(0.5, 1e-12));
    });

    test('a bare path is taken to be under assets/', () async {
      await engine.playSfx('sfx/jump.wav');
      await engine.playSfx('packages/kit/a.wav');
      expect(backend.log, contains('load assets/sfx/jump.wav'));
      expect(backend.log, contains('load packages/kit/a.wav'));
    });

    test('the ones there are listed with the asset each plays', () async {
      final a = await engine.playSfx('assets/a.wav');
      final b = await engine.playSfx('sfx/b.wav');
      expect(engine.debugActiveSfx, {a: 'assets/a.wav', b: 'sfx/b.wav'});
      expect(engine.debugVoiceOf(a!), 'v_1');
    });

    test('stopAllSfx stops them all in one call', () async {
      await engine.playSfx('assets/a.wav');
      await engine.playSfx('assets/b.wav');
      await engine.stopAllSfx();
      expect(backend.log, contains('stopMany v_1,v_2'));
      expect(engine.debugActiveSfx, isEmpty);
    });

    test('a channel volume change reaches playing sounds at the next '
        'update', () async {
      await engine.playSfx('assets/a.wav', volume: 0.8);
      engine.setChannelVolume(AudioChannel.sfx, 0.5);
      expect(backend.voiceVolumes, isEmpty);
      engine.update();
      expect(backend.voiceVolumes['v_1'], closeTo(0.4, 1e-12));
    });

    test('setSfxVolume sets its own volume, under its channel', () async {
      engine.setChannelVolume(AudioChannel.sfx, 0.5);
      final id = await engine.playSfx('assets/a.wav');
      await engine.setSfxVolume(id!, 0.6);
      expect(backend.voiceVolumes['v_1'], closeTo(0.3, 1e-12));
    });

    test('setSfxPitch and setSfxSpeed reach its voice while it plays; '
        'nonsense and unknown ids do nothing', () async {
      final id = await engine.playSfx('assets/a.wav', loop: true);
      await engine.setSfxPitch(id!, 1.5);
      await engine.setSfxSpeed(id, 0.75);
      await engine.setSfxPitch(id, 0);
      await engine.setSfxPitch(id, double.nan);
      await engine.setSfxPitch('nope', 2);
      expect(
        backend.log.where(
          (l) => l.startsWith('pitch') || l.startsWith('speed'),
        ),
        ['pitch v_1 1.5', 'speed v_1 0.75'],
      );
    });

    test('cancelFadeSfx asks the backend', () async {
      final id = await engine.playSfx('assets/a.wav');
      await engine.cancelFadeSfx(id!);
      expect(backend.cancelledFades, ['v_1']);
    });

    test('preload loads once; the first play reuses it', () async {
      await engine.preload(['assets/a.wav', 'assets/b.wav']);
      final loaded = backend.sourcesLoaded;
      await engine.playSfx('assets/a.wav');
      expect(backend.sourcesLoaded, loaded);
    });

    test('unloadSource lets the source go; the next play loads it '
        'again', () async {
      await engine.playSfx('assets/a.wav');
      await engine.unloadSource('assets/a.wav');
      expect(backend.disposedSources, ['src_1']);
      await engine.playSfx('assets/a.wav');
      expect(backend.sourcesLoaded, 2);
    });

    test('a path played as music and as a sound effect gets a source of '
        'each kind, in either order', () async {
      await engine.playMusic('assets/theme.ogg');
      await engine.playSfx('assets/theme.ogg');
      await engine.playSfx('assets/hit.wav');
      await engine.playMusic('assets/hit.wav');
      expect(backend.loadedAsStream, [true, false, false, true]);
      expect(backend.plays.map((p) => p.sourceId), [
        'src_1',
        'src_2',
        'src_3',
        'src_4',
      ]);
      // Each kind is reused from then on.
      await engine.playSfx('assets/theme.ogg');
      await engine.playMusic('assets/theme.ogg');
      expect(backend.sourcesLoaded, 4);
      expect(backend.plays.skip(4).map((p) => p.sourceId), ['src_2', 'src_1']);
    });

    test('sources tells what is loaded, what plays and what is idle; '
        'unloadUnused lets go of what nothing plays', () async {
      backend.sourceBytes = 1000;
      await engine.playMusic('assets/theme.ogg');
      await engine.playSfx('assets/a.wav');
      await engine.preload(['assets/b.wav', 'assets/c.wav']);
      final byPath = {for (final s in engine.sources) s.path: s};
      expect(byPath['assets/theme.ogg']!.stream, isTrue);
      expect(byPath['assets/theme.ogg']!.bytes, 0);
      expect(byPath['assets/a.wav']!.playing, isTrue);
      expect(byPath['assets/b.wav']!.playing, isFalse);
      expect(byPath['assets/b.wav']!.bytes, 1000);

      expect(engine.unloadUnused(), 0, reason: 'asked for a moment ago');
      expect(engine.unloadUnused(bytes: 1, idle: Duration.zero), 1000);
      expect(engine.sources, hasLength(3));
      expect(engine.unloadUnused(idle: Duration.zero), 1000);
      expect(
        engine.sources.map((s) => s.path),
        unorderedEquals(['assets/theme.ogg', 'assets/a.wav']),
      );
      await pumpEventQueue();
      expect(backend.disposedSources, unorderedEquals(['src_3', 'src_4']));
      await engine.playSfx('assets/b.wav');
      expect(backend.sourcesLoaded, 5, reason: 'loaded again when played');
    });

    test('unloadSource lets go of both kinds of a path', () async {
      await engine.playMusic('assets/theme.ogg');
      await engine.playSfx('assets/theme.ogg');
      await engine.unloadSource('assets/theme.ogg');
      expect(backend.disposedSources, unorderedEquals(['src_1', 'src_2']));
      await engine.playSfx('assets/theme.ogg');
      expect(backend.sourcesLoaded, 3);
      expect(backend.loadedAsStream.last, isFalse);
    });

    test('asks for a source still loading share its load', () async {
      final gate = backend.loadGate = Completer<void>();
      final first = engine.playSfx('assets/a.wav');
      final second = engine.playSfx('assets/a.wav');
      final preload = engine.preload(['assets/a.wav']);
      gate.complete();
      await Future.wait([first, second, preload]);
      expect(backend.sourcesLoaded, 1);
      expect(backend.plays.map((p) => p.sourceId), ['src_1', 'src_1']);
      await engine.unloadSource('assets/a.wav');
      expect(backend.disposedSources, ['src_1']);
    });

    test('one that played to its end is forgotten', () async {
      final id = await engine.playSfx('assets/a.wav');
      expect(engine.isSfxPlaying(id!), isTrue);
      backend.emitVoiceEnded('v_1');
      await pumpEventQueue();
      expect(engine.isSfxPlaying(id), isFalse);
    });

    test('a paused one is not forgotten', () async {
      final id = await engine.playSfx('assets/a.wav');
      await engine.pauseSfx(id!);
      engine.update();
      expect(engine.isSfxPlaying(id), isTrue);
      expect(backend.log, contains('pause v_1'));
    });

    test('one whose voice was taken to make room is forgotten', () async {
      final ids = <String>[];
      for (var i = 0; i < 65; i++) {
        ids.add((await engine.playSfx('assets/a.wav'))!);
      }
      // The pool holds 64: the first went to make room.
      expect(engine.isSfxPlaying(ids.first), isFalse);
      expect(engine.isSfxPlaying(ids.last), isTrue);
      expect(backend.stoppedVoices, ['v_1']);
    });
  });

  group('effects', () {
    test('a list reaches the backend whole, in order, in one '
        'call', () async {
      final chain = [
        AudioEffect.reverb(roomSize: 0.8),
        AudioEffect.lowpass(frequency: 500),
      ];
      await engine.playSfx('assets/a.wav', effects: chain);
      expect(backend.effects['v_1'], chain);
      expect(backend.log.where((l) => l.startsWith('effects')), [
        'effects v_1 2',
      ]);
    });

    test('effects the backend refuses leave the sound playing, and its ID '
        'with the caller', () async {
      backend.failEffects = true;
      final id = await engine.playSfx(
        'assets/a.wav',
        loop: true,
        effects: [AudioEffect.reverb()],
      );
      expect(id, isNotNull);
      expect(engine.isSfxPlaying(id!), isTrue);
      await engine.stopSfx(id);
      expect(backend.stoppedVoices, ['v_1']);
    });

    test('setSfxEffects replaces them; an empty list takes them '
        'off', () async {
      final id = await engine.playSfx('assets/a.wav');
      await engine.setSfxEffects(id!, [AudioEffect.highpass()]);
      expect(backend.effects['v_1'], [AudioEffect.highpass()]);
      await engine.setSfxEffects(id, const []);
      expect(backend.effects['v_1'], isEmpty);
    });
  });

  group('master volume and mute', () {
    test('mute and unmute set the global volume', () async {
      engine.setMasterVolume(0.6);
      engine.mute();
      expect(engine.isMuted, isTrue);
      engine.unmute();
      expect(engine.isMuted, isFalse);
      expect(backend.globalVolumes, [0.6, 0.0, 0.6]);
    });

    test('the master volume is left to the backend, applied once', () async {
      engine.setMasterVolume(0.5);
      engine.setChannelVolume(AudioChannel.sfx, 0.8);
      await engine.playSfx('assets/a.wav', volume: 0.5);
      // The voice carries its own and its channel's volume, not master's.
      expect(backend.lastPlay!.volume, closeTo(0.4, 1e-12));
      expect(backend.globalVolumes.last, 0.5);
    });

    test('a sound played while muted is heard after unmute', () async {
      engine.mute();
      await engine.playSfx('assets/a.wav', volume: 0.7);
      expect(backend.lastPlay!.volume, closeTo(0.7, 1e-12));
    });

    test('a volume set before the backend started is applied when it '
        'starts', () async {
      final late = FakeAudioBackend();
      final audio = AudioEngine.withBackend(late)..setMasterVolume(0.3);
      await audio.initialize();
      expect(late.globalVolumes, [0.3]);
      await audio.dispose();
    });
  });

  group('music', () {
    test('plays protected, on the music channel', () async {
      engine.setChannelVolume(AudioChannel.music, 0.5);
      await engine.playMusic('assets/bgm.ogg', volume: 0.8);
      expect(backend.lastPlay!.volume, closeTo(0.4, 1e-12));
      expect(backend.lastPlay!.loop, isTrue);
      expect(backend.loadedAsStream, [true]);
      expect(backend.log, contains('protect v_1 true'));
      expect(engine.isMusicPlaying, isTrue);
    });

    test('a new track fades the old one out', () async {
      await engine.playMusic('assets/a.ogg');
      await engine.playMusic('assets/b.ogg');
      expect(backend.fades.first.voiceId, 'v_1');
      expect(backend.fades.first.target, 0);
      expect(engine.isMusicPlaying, isTrue);
    });

    test('of two calls that overlap, the last one plays, and nothing else '
        'is left playing', () async {
      final gate = backend.loadGate = Completer<void>();
      final first = engine.playMusic('assets/a.ogg');
      final second = engine.playMusic('assets/b.ogg');
      gate.complete();
      await Future.wait([first, second]);
      final started = backend.plays.length;
      expect(backend.lastPlay!.sourceId, 'src_2');
      // Every voice started but the one playing was stopped.
      expect(backend.stoppedVoices.length, started - 1);
      expect(engine.isMusicPlaying, isTrue);
    });

    test('a stopMusic while it loads stops it', () async {
      final gate = backend.loadGate = Completer<void>();
      final playing = engine.playMusic('assets/a.ogg');
      await engine.stopMusic();
      gate.complete();
      await playing;
      expect(engine.isMusicPlaying, isFalse);
      expect(backend.stoppedVoices.length, backend.plays.length);
    });

    test('a channel change during a fade-in sends the fade on to the new '
        'target', () async {
      await engine.playMusic(
        'assets/bgm.ogg',
        fadeIn: true,
        fadeDuration: const Duration(seconds: 30),
      );
      expect(backend.lastPlay!.volume, 0);
      expect(backend.fades.single.target, 1.0);
      engine
        ..setChannelVolume(AudioChannel.music, 0.2)
        ..update();
      // Not a volume set, which would end the fade where it is: the fade
      // again, to the new target, over what it has left.
      expect(backend.voiceVolumes, isEmpty);
      final again = backend.fades.last;
      expect(again.target, closeTo(0.2, 1e-12));
      expect(again.duration, lessThanOrEqualTo(const Duration(seconds: 30)));
      expect(again.duration, greaterThan(const Duration(seconds: 25)));
    });

    test('a channel change after a fade-in ended sets the volume', () async {
      await engine.playMusic(
        'assets/bgm.ogg',
        volume: 0.5,
        fadeIn: true,
        fadeDuration: Duration.zero,
      );
      engine
        ..setChannelVolume(AudioChannel.music, 0.2)
        ..update();
      expect(backend.voiceVolumes['v_1'], closeTo(0.1, 1e-12));
    });

    test('pause and resume reach its voice', () async {
      await engine.playMusic('assets/bgm.ogg');
      await engine.pauseMusic();
      expect(engine.isMusicPlaying, isFalse);
      await engine.resumeMusic();
      expect(engine.isMusicPlaying, isTrue);
      expect(backend.log, containsAllInOrder(['pause v_1', 'resume v_1']));
    });

    test('music that played to its end is no longer playing', () async {
      await engine.playMusic('assets/jingle.ogg', loop: false);
      backend.emitVoiceEnded('v_1');
      await pumpEventQueue();
      expect(engine.isMusicPlaying, isFalse);
    });

    test('dispose cancels a fade-out\'s timer, and nothing calls the '
        'backend after', () {
      fakeAsync((async) {
        final quiet = FakeAudioBackend();
        final audio = AudioEngine.withBackend(quiet);
        unawaited(audio.playMusic('assets/bgm.ogg'));
        async.flushMicrotasks();
        unawaited(
          audio.stopMusic(
            fadeOut: true,
            fadeDuration: const Duration(seconds: 1),
          ),
        );
        async.flushMicrotasks();
        // The timer that stops the track once it has faded.
        expect(async.pendingTimers, hasLength(1));
        unawaited(audio.dispose());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
        expect(quiet.log.last, 'dispose');
        final calls = quiet.log.length;
        async.elapse(const Duration(seconds: 3));
        expect(quiet.log.length, calls);
      });
    });
  });

  group('life', () {
    test('dispose before initialize, and twice, is fine', () async {
      await expectLater(AudioEngine().dispose(), completes);
      final unused = FakeAudioBackend();
      final audio = AudioEngine.withBackend(unused);
      await audio.dispose();
      await audio.dispose();
      // Never started, so never told to stop.
      expect(unused.disposeCalls, 0);
    });

    test('the getters answer before initialize', () {
      final audio = AudioEngine.withBackend(FakeAudioBackend());
      expect(audio.isInitialized, isFalse);
      expect(audio.isMusicPlaying, isFalse);
      expect(audio.backend, isA<FakeAudioBackend>());
      expect(audio.debugActiveSfx, isEmpty);
    });

    test('calls that overlap start the backend once', () async {
      final fresh = FakeAudioBackend();
      final audio = AudioEngine.withBackend(fresh);
      await Future.wait([
        audio.initialize(),
        audio.initialize(),
        audio.playSfx('assets/a.wav'),
      ]);
      expect(fresh.initializeCalls, 1);
      await audio.dispose();
    });

    test('a backend that will not start is not asked again by every '
        'sound', () async {
      final refusing = FakeAudioBackend()..initializes = false;
      final audio = AudioEngine.withBackend(refusing);
      expect(await audio.playSfx('assets/a.wav'), isNull);
      expect(await audio.playSfx('assets/a.wav'), isNull);
      expect(refusing.initializeCalls, 1);
      await audio.dispose();
    });

    test('isStarting holds while the backend starts', () async {
      final audio = AudioEngine.withBackend(FakeAudioBackend());
      expect(audio.isStarting, isFalse);
      final starting = audio.initialize();
      expect(audio.isStarting, isTrue);
      expect(audio.isInitialized, isFalse);
      await starting;
      expect(audio.isStarting, isFalse);
      expect(audio.isInitialized, isTrue);
      await audio.dispose();
    });

    test('disposed while it starts, it does not come up', () async {
      final slow = FakeAudioBackend();
      final audio = AudioEngine.withBackend(slow);
      final starting = audio.initialize();
      await audio.dispose();
      await starting;
      expect(audio.isInitialized, isFalse);
    });

    test('dispose stops every voice, and lets the backend go', () async {
      final own = FakeAudioBackend();
      final audio = AudioEngine.withBackend(own);
      await audio.initialize();
      await audio.playSfx('assets/a.wav', loop: true);
      await audio.playMusic('assets/bgm.ogg');
      await audio.dispose();
      expect(own.log, contains('stopMany v_1,v_2'));
      expect(own.disposeCalls, 1);
      expect(audio.isInitialized, isFalse);
    });
  });
}
