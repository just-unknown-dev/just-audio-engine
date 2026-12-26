// How AudioEngine places playing 3-D sounds: once per update, in one batch.

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/just_audio_engine.dart';

import '../support/fake_audio_backend.dart';

/// just_game_engine's axes: +Z forward, −Y up; right is +X.
const _engineListener = Audio3DListener(
  forward: Audio3DPosition(0, 0, 1),
  up: Audio3DPosition(0, -1, 0),
);

void main() {
  late FakeAudioBackend backend;
  late AudioEngine engine;

  setUp(() async {
    backend = FakeAudioBackend();
    engine = AudioEngine.withBackend(backend);
    await engine.initialize();
    engine
      ..setListener3D(_engineListener)
      ..update(dt: 1 / 60);
  });

  tearDown(() async => engine.dispose());

  test('a 3-D sound starts already placed', () async {
    await engine.playSfx(
      'assets/hum.wav',
      volume: 0.8,
      position3D: const Audio3DPosition(4, 0, 0),
      settings3D: const Audio3DSettings(minDistance: 2, maxDistance: 20),
    );
    final play = backend.lastPlay!;
    expect(play.spatial, isTrue);
    expect(play.pan, closeTo(1, 1e-12));
    expect(play.volume, closeTo(0.8 * 0.4 / 0.9, 1e-12));
  });

  test(
    'the world shifting moves its sounds and the listener together: nothing heard changes',
    () async {
      await engine.playSfx(
        'assets/hum.wav',
        position3D: const Audio3DPosition(4, 0, 0),
        settings3D: const Audio3DSettings(minDistance: 2, maxDistance: 20),
      );
      engine.update(dt: 1 / 60);
      backend.mixes.clear();
      engine
        ..shiftOrigin(1000, 0, -500)
        ..update(dt: 1 / 60);
      expect(engine.listener.position.x, -1000);
      expect(engine.listener.position.z, 500);
      expect(
        backend.mixes,
        isEmpty,
        reason: 'the same pan, volume and pitch: no doppler from the move',
      );
    },
  );

  test('a 2-D sound keeps its own pan and is not placed', () async {
    await engine.playSfx('assets/ui.wav', pan: -0.5);
    expect(backend.lastPlay!.spatial, isFalse);
    expect(backend.lastPlay!.pan, -0.5);
    engine.update(dt: 1 / 60);
    expect(backend.mixes, isEmpty);
  });

  test('moves go out at the next update, all in one batch', () async {
    final a = await engine.playSfx(
      'assets/a.wav',
      position3D: const Audio3DPosition(0, 0, 5),
    );
    final b = await engine.playSfx(
      'assets/b.wav',
      position3D: const Audio3DPosition(0, 0, 5),
    );
    engine
      ..updateSfxPosition(a!, const Audio3DPosition(5, 0, 0))
      ..updateSfxPosition(a, const Audio3DPosition(-5, 0, 0)) // last wins
      ..updateSfxPosition(b!, const Audio3DPosition(5, 0, 0));
    expect(backend.mixes, isEmpty);
    engine.update(dt: 1 / 60);
    expect(backend.mixes, hasLength(1));
    final batch = backend.mixes.single;
    expect(batch.ids, ['v_1', 'v_2']);
    expect(batch.values, hasLength(2 * AudioBackend.mixStride));
    expect(batch.values[1], closeTo(-1, 1e-12)); // a: pan
    expect(batch.values[5], closeTo(1, 1e-12)); // b: pan
  });

  test('each frame\'s batch holds only that frame\'s voices', () async {
    final ids = <String>[];
    for (var i = 0; i < 20; i++) {
      ids.add(
        (await engine.playSfx(
          'assets/a.wav',
          position3D: const Audio3DPosition(0, 0, 5),
        ))!,
      );
    }
    for (final id in ids) {
      engine.updateSfxPosition(id, const Audio3DPosition(5, 0, 0));
    }
    engine.update(dt: 1 / 60);
    expect(backend.mixes.single.ids, hasLength(20));
    engine
      ..updateSfxPosition(ids.first, const Audio3DPosition(-5, 0, 0))
      ..update(dt: 1 / 60);
    final second = backend.mixes.last;
    expect(second.ids, ['v_1']);
    expect(second.values, hasLength(AudioBackend.mixStride));
  });

  test('nothing is sent while nothing changes', () async {
    await engine.playSfx(
      'assets/a.wav',
      position3D: const Audio3DPosition(3, 0, 0),
    );
    engine
      ..update(dt: 1 / 60)
      ..update(dt: 1 / 60);
    expect(backend.mixes, isEmpty);
  });

  test('turning the listener re-places every sound', () async {
    await engine.playSfx(
      'assets/a.wav',
      position3D: const Audio3DPosition(3, 0, 0),
    );
    engine
      ..setListener3D(
        const Audio3DListener(
          forward: Audio3DPosition(-1, 0, 0),
          up: Audio3DPosition(0, -1, 0),
        ),
      )
      ..update(dt: 1 / 60);
    // Facing −X, a sound at +X is behind: centred.
    expect(backend.mixes.single.values[1], closeTo(0, 1e-12));
  });

  test('a moving sound gets doppler from its motion', () async {
    final id = await engine.playSfx(
      'assets/car.wav',
      position3D: const Audio3DPosition(0, 0, 30),
      settings3D: const Audio3DSettings(maxDistance: 100, dopplerLevel: 1),
    );
    // Coming closer at 30 m/s, for a while.
    var z = 30.0;
    for (var i = 0; i < 30; i++) {
      z -= 0.5;
      engine
        ..updateSfxPosition(id!, Audio3DPosition(0, 0, z))
        ..update(dt: 1 / 60);
    }
    final pitch = backend.mixes.last.values[2];
    expect(pitch, closeTo(343 / (343 - 30), 0.01));
  });

  test('a jump is not a move: no doppler from a teleport', () async {
    final id = await engine.playSfx(
      'assets/car.wav',
      position3D: const Audio3DPosition(0, 0, 30),
      settings3D: const Audio3DSettings(maxDistance: 1000, dopplerLevel: 1),
    );
    engine
      ..updateSfxPosition(id!, const Audio3DPosition(0, 0, 500))
      ..update(dt: 1 / 60);
    expect(backend.mixes.single.values[2], 1);
  });

  test('channel volume reaches 3-D sounds with their next placement', () async {
    await engine.playSfx(
      'assets/a.wav',
      position3D: const Audio3DPosition(0, 0, 0.5),
    );
    engine
      ..setChannelVolume(AudioChannel.sfx, 0.25)
      ..update(dt: 1 / 60);
    expect(backend.mixes.single.values[0], closeTo(0.25, 1e-12));
    // A 3-D sound's volume is not also sent the 2-D way.
    expect(backend.voiceVolumes, isEmpty);
  });

  test('its own volume reaches it with its next placement', () async {
    final id = await engine.playSfx(
      'assets/a.wav',
      position3D: const Audio3DPosition(0, 0, 0.5),
    );
    await engine.setSfxVolume(id!, 0.5);
    engine.update(dt: 1 / 60);
    expect(backend.mixes.single.values[0], closeTo(0.5, 1e-12));
    expect(backend.voiceVolumes, isEmpty);
  });

  test('changing how a sound fades applies at the next update', () async {
    final id = await engine.playSfx(
      'assets/a.wav',
      position3D: const Audio3DPosition(0, 0, 10),
    );
    engine
      ..setSfx3DSettings(
        id!,
        const Audio3DSettings(rolloff: Audio3DRolloff.none),
      )
      ..update(dt: 1 / 60);
    expect(backend.mixes.single.values[0], closeTo(1, 1e-12));
  });

  test('an ended sound is no longer placed', () async {
    final id = await engine.playSfx(
      'assets/a.wav',
      position3D: const Audio3DPosition(0, 0, 5),
    );
    backend.emitVoiceEnded('v_1');
    await pumpEventQueue();
    engine
      ..updateSfxPosition(id!, const Audio3DPosition(5, 0, 0))
      ..update(dt: 1 / 60);
    expect(backend.mixes, isEmpty);
  });
}
