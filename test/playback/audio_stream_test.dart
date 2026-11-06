// AudioStream: a long sound read as it plays, owned by the engine that
// opened it.

import 'dart:async';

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

  test('opens its source as a stream, not from the cache', () async {
    final a = await engine.openStream('assets/rain.ogg');
    final b = await engine.openStream('assets/rain.ogg');
    expect(a, isNotNull);
    expect(b, isNotNull);
    expect(backend.loadedAsStream, [true, true]);
  });

  test('a source that will not load opens no stream', () async {
    backend.failLoads = true;
    expect(await engine.openStream('assets/missing.ogg'), isNull);
  });

  test('plays scaled by its channel\'s volume', () async {
    engine.setChannelVolume(AudioChannel.ambient, 0.5);
    final stream = await engine.openStream(
      'assets/wind.ogg',
      channel: AudioChannel.ambient,
    );
    await stream!.play(volume: 0.8);
    expect(backend.lastPlay!.volume, closeTo(0.4, 1e-12));
    expect(backend.lastPlay!.loop, isTrue);
  });

  test('a channel volume change reaches it at the next update', () async {
    final stream = await engine.openStream('assets/bgm.ogg');
    await stream!.play(volume: 0.8);
    engine
      ..setChannelVolume(AudioChannel.music, 0.25)
      ..update();
    expect(backend.voiceVolumes['v_1'], closeTo(0.2, 1e-12));
  });

  test('its own volume and fade are scaled by its channel', () async {
    engine.setChannelVolume(AudioChannel.music, 0.5);
    final stream = await engine.openStream('assets/bgm.ogg');
    await stream!.play();
    await stream.setVolume(0.6);
    expect(backend.voiceVolumes['v_1'], closeTo(0.3, 1e-12));
    await stream.fade(0.2, const Duration(seconds: 1));
    expect(backend.fades.single.target, closeTo(0.1, 1e-12));
    expect(stream.volume, 0.2);
  });

  test('stops playing when it plays to its end', () async {
    final stream = await engine.openStream('assets/once.ogg');
    await stream!.play(loop: false);
    expect(stream.isPlaying, isTrue);
    expect(stream.state, AudioState.playing);
    backend.emitVoiceEnded('v_1');
    await pumpEventQueue();
    expect(stream.isPlaying, isFalse);
    expect(stream.state, AudioState.stopped);
    // Nothing is left to stop.
    await stream.stop();
    expect(backend.stoppedVoices, isEmpty);
  });

  test('pause and resume', () async {
    final stream = await engine.openStream('assets/bgm.ogg');
    await stream!.play();
    await stream.pause();
    expect(stream.state, AudioState.paused);
    expect(stream.isPlaying, isFalse);
    await stream.resume();
    expect(stream.state, AudioState.playing);
    expect(backend.log, containsAllInOrder(['pause v_1', 'resume v_1']));
  });

  test('is protected: sound effects never take its voice', () async {
    final stream = await engine.openStream('assets/bgm.ogg');
    await stream!.play();
    for (var i = 0; i < 70; i++) {
      await engine.playSfx('assets/a.wav');
    }
    expect(stream.isPlaying, isTrue);
    expect(backend.stoppedVoices, isNot(contains('v_1')));
  });

  test('playing again stops the voice it had', () async {
    final stream = await engine.openStream('assets/bgm.ogg');
    await stream!.play();
    await stream.play();
    expect(backend.stoppedVoices, ['v_1']);
    expect(stream.isPlaying, isTrue);
  });

  test('stopped while it starts, it gives the voice up', () async {
    final stream = await engine.openStream('assets/bgm.ogg');
    final playing = stream!.play();
    await stream.stop();
    await playing;
    expect(stream.isPlaying, isFalse);
    expect(backend.stoppedVoices, ['v_1']);
  });

  test('dispose stops it and lets its source go', () async {
    final stream = await engine.openStream('assets/bgm.ogg');
    await stream!.play();
    await stream.dispose();
    expect(backend.stoppedVoices, ['v_1']);
    expect(backend.disposedSources, ['src_1']);
    expect(stream.isDisposed, isTrue);
    await stream.play();
    expect(backend.plays, hasLength(1));
  });

  test('the engine\'s dispose closes it', () async {
    final own = FakeAudioBackend();
    final audio = AudioEngine.withBackend(own);
    final stream = await audio.openStream('assets/bgm.ogg');
    await stream!.play();
    await audio.dispose();
    expect(stream.isDisposed, isTrue);
    expect(stream.isPlaying, isFalse);
    unawaited(stream.play());
    await pumpEventQueue();
    expect(own.plays, hasLength(1));
  });
}
