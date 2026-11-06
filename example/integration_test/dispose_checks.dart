// Disposing the engine while everything is still going: a looping stream, a
// looping sound with an effect chain, a 3-D sound, a fade, and loads and a
// stream that are still opening. native_player_test.dart runs these, in its
// app: on desktop, `flutter test integration_test` starts only one app, the
// first file's.
//
// A native dispose that blocks blocks the platform thread, and on desktop
// that is the Dart thread too: no Dart timeout could fire. A watchdog
// isolate, on a thread of its own, ends the app instead, so the run fails
// rather than hangs.
//
// The Windows player once decoded a sound longer than a second for ever:
// the load never answered, and dispose then waited for ever on the thread
// decoding it. So sounds longer than a second are decoded here (music.wav
// played as a sound effect), not only streamed.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/just_audio_engine.dart';

const _blip = 'assets/audio/blip.wav'; // 0.15 s
const _tone = 'assets/audio/tone.wav'; // 0.5 s, loops seamlessly
const _music = 'assets/audio/music.wav'; // 1.5 s, stereo

/// The longest a dispose may take.
const _limit = Duration(seconds: 5);

/// Ends the app with a failure unless the isolate it starts is killed
/// within [limit].
Future<Isolate?> _watchdog(String what, Duration limit) async {
  if (kIsWeb) return null;
  return Isolate.spawn(_bark, [what, limit.inMilliseconds]);
}

void _bark(List<Object> args) {
  Timer(Duration(milliseconds: args[1] as int), () {
    // Seen where the app's own output is (`flutter run`); a test run sees
    // the app end, and the tests left not complete.
    // ignore: avoid_print
    print('WATCHDOG: ${args[0]} did not return in ${args[1]} ms');
    exit(70);
  });
}

/// Runs [body] with a watchdog on it, and returns how long it took.
Future<Duration> _guarded(String what, Future<void> Function() body) async {
  final dog = await _watchdog(what, _limit);
  final watch = Stopwatch()..start();
  try {
    await body();
  } finally {
    dog?.kill(priority: Isolate.immediate);
  }
  return watch.elapsed;
}

/// Starts everything at once on [audio], and leaves it all running.
Future<void> _startEverything(AudioEngine audio) async {
  // A looping stream, read from its file as it plays.
  final stream = await audio.openStream(_music);
  expect(stream, isNotNull);
  await stream!.play();
  // A looping sound through a chain of every effect.
  final looped = await audio.playSfx(
    _tone,
    loop: true,
    effects: [
      AudioEffect.reverb(roomSize: 0.9, wetLevel: 0.5),
      AudioEffect.lowpass(frequency: 1500),
      AudioEffect.highpass(frequency: 200),
      AudioEffect.eq(frequency: 1000, gain: 6),
    ],
  );
  expect(looped, isNotNull);
  // A 3-D sound, placed by the next update.
  final placed = await audio.playSfx(
    _tone,
    loop: true,
    position3D: const Audio3DPosition(3, 0, -3),
    settings3D: const Audio3DSettings(maxDistance: 20, farCutoff: 1500),
  );
  expect(placed, isNotNull);
  audio.update(dt: 1 / 60);
  // Music fading in, from its own stream.
  await audio.playMusic(
    _music,
    fadeIn: true,
    fadeDuration: const Duration(seconds: 2),
  );
  // Let the streams' buffers turn over.
  await Future<void>.delayed(const Duration(milliseconds: 600));
  // And, still loading as the dispose comes: two sounds, one of them longer
  // than a second (decoded, not streamed: a sound effect gets a source of
  // its own, apart from playMusic's stream, which is let go as it plays),
  // and a stream.
  unawaited(audio.unloadSource(_blip));
  unawaited(audio.playSfx(_blip));
  unawaited(audio.unloadSource(_music));
  unawaited(audio.playSfx(_music, volume: 0.2));
  unawaited(audio.openStream(_music));
}

/// A new engine, started under a watchdog (an engine that takes the player
/// over runs the native dispose as it starts), and disposed under one when
/// the test ends, passed or failed: a test that fails cannot leave the next
/// one to hang.
Future<AudioEngine> _started() async {
  final audio = AudioEngine();
  addTearDown(() => _guarded('AudioEngine.dispose (tear-down)', audio.dispose));
  await _guarded('AudioEngine.initialize', audio.initialize);
  expect(audio.isInitialized, isTrue);
  return audio;
}

/// The dispose checks, for an integration test's `main` to run.
void disposeChecks() {
  testWidgets('a sound longer than a second loads, decoded', (_) async {
    final audio = await _started();
    // Decoded whole (playSfx), not streamed. The load answers off the
    // platform thread, so a Dart timeout can fire here.
    final id = await audio
        .playSfx(_music, volume: 0.2)
        .timeout(const Duration(seconds: 5));
    expect(id, isNotNull);
    final ended = audio.backend.voiceEndedStream.first;
    expect(audio.isSfxPlaying(id!), isTrue);
    // The whole file was decoded: it plays its 1.5 s out, and ends.
    await ended.timeout(const Duration(seconds: 5));
    // Loads after it are answered too.
    expect(
      await audio.playSfx(_blip).timeout(const Duration(seconds: 5)),
      isNotNull,
    );
  });

  testWidgets('dispose returns at once with everything still going', (_) async {
    final audio = await _started();
    await _startEverything(audio);

    final took = await _guarded('AudioEngine.dispose', audio.dispose);
    debugPrint('dispose took ${took.inMilliseconds} ms');
    expect(took, lessThan(_limit));
    expect(audio.isInitialized, isFalse);
  });

  testWidgets('a new engine plays after one disposed mid-play', (_) async {
    final first = await _started();
    await _startEverything(first);
    await _guarded('the first AudioEngine.dispose', first.dispose);

    final second = await _started();
    final ended = second.backend.voiceEndedStream.first;
    final id = await second.playSfx(_blip);
    expect(id, isNotNull);
    await ended.timeout(const Duration(seconds: 3));
  });

  testWidgets('an engine that takes the player over from a live one '
      'starts at once', (_) async {
    final first = await _started();
    await _startEverything(first);

    // The native player starts afresh under the first engine's sounds.
    final second = await _started();
    final ended = second.backend.voiceEndedStream.first;
    final id = await second.playSfx(_blip);
    expect(id, isNotNull);
    await ended.timeout(const Duration(seconds: 3));

    await _guarded('the superseded dispose', first.dispose);
    await _guarded('the active dispose', second.dispose);
  });
}
