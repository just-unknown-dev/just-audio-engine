// 3-D audio: how a sound is heard from the listener (AudioSpatial.mix), and
// how AudioEngine places playing sounds — once per update, in one batch.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/just_audio_engine.dart';

import 'just_audio_engine_test.dart' show MockAudioBackend;

/// just_game_engine's axes: +Z forward, −Y up; right is +X.
const _engineListener = Audio3DListener(
  forward: Audio3DPosition(0, 0, 1),
  up: Audio3DPosition(0, -1, 0),
);

void main() {
  group('AudioSpatial.attenuation', () {
    const spatial = AudioSpatial(minDistance: 2, maxDistance: 20);

    test('full within minDistance, silent from maxDistance', () {
      expect(spatial.attenuation(0), 1);
      expect(spatial.attenuation(2), 1);
      expect(spatial.attenuation(20), 0);
      expect(spatial.attenuation(100), 0);
    });

    test('inverse falls as min/d, eased to reach silence at max', () {
      // min/d = 0.5 at 4, min/max = 0.1: (0.5 − 0.1) / 0.9.
      expect(spatial.attenuation(4), closeTo(0.4 / 0.9, 1e-12));
      // Always falling.
      var last = 1.0;
      for (var d = 2.0; d <= 20; d += 0.5) {
        final a = spatial.attenuation(d);
        expect(a, lessThanOrEqualTo(last));
        last = a;
      }
    });

    test('linear falls in a straight line', () {
      const linear = AudioSpatial(
        minDistance: 2,
        maxDistance: 20,
        rolloff: AudioRolloff.linear,
      );
      expect(linear.attenuation(11), closeTo(0.5, 1e-12));
    });

    test('none never fades', () {
      const flat = AudioSpatial(rolloff: AudioRolloff.none);
      expect(flat.attenuation(1e6), 1);
    });
  });

  group('AudioSpatial.mix', () {
    test('a sound to the listener\'s right pans right, in either axes', () {
      const spatial = AudioSpatial();
      final engine = spatial.mix(
        listener: _engineListener,
        position: const Audio3DPosition(5, 0, 0),
      );
      expect(engine.pan, closeTo(1, 1e-12));
      // OpenGL's axes (the defaults): −Z forward, +Y up — right is +X too.
      final gl = spatial.mix(
        listener: const Audio3DListener(),
        position: const Audio3DPosition(-5, 0, 0),
      );
      expect(gl.pan, closeTo(-1, 1e-12));
    });

    test('turning the listener turns the sound', () {
      // Facing +X (right), a sound at +X is ahead: centred.
      const turned = Audio3DListener(
        forward: Audio3DPosition(1, 0, 0),
        up: Audio3DPosition(0, -1, 0),
      );
      final mix = const AudioSpatial().mix(
        listener: turned,
        position: const Audio3DPosition(5, 0, 0),
      );
      expect(mix.pan, closeTo(0, 1e-12));
    });

    test('ahead, behind, above and below are centred', () {
      for (final p in const [
        Audio3DPosition(0, 0, 5),
        Audio3DPosition(0, 0, -5),
        Audio3DPosition(0, -5, 0),
        Audio3DPosition(0, 5, 0),
      ]) {
        final mix = const AudioSpatial().mix(
          listener: _engineListener,
          position: p,
        );
        expect(mix.pan, closeTo(0, 1e-12), reason: '$p');
      }
    });

    test('the pan eases to the centre inside minDistance', () {
      const spatial = AudioSpatial(minDistance: 2);
      final mix = spatial.mix(
        listener: _engineListener,
        position: const Audio3DPosition(1, 0, 0),
      );
      expect(mix.pan, closeTo(0.5, 1e-12));
      final at = spatial.mix(
        listener: _engineListener,
        position: Audio3DPosition.zero,
      );
      expect((at.gain, at.pan, at.pitch, at.lowPass), (1.0, 0.0, 1.0, 0.0));
    });

    test('muffling closes with distance, open near', () {
      const spatial = AudioSpatial(
        minDistance: 1,
        maxDistance: 21,
        farCutoff: 1000,
      );
      double cutoffAt(double z) => spatial
          .mix(listener: _engineListener, position: Audio3DPosition(0, 0, z))
          .lowPass;
      expect(cutoffAt(1), 0); // open
      expect(cutoffAt(21), closeTo(1000, 1e-6));
      // Half way in distance is half way in pitch: √(20000 · 1000).
      expect(cutoffAt(11), closeTo(math.sqrt(20000 * 1000), 1e-6));
      expect(const AudioSpatial().cutoff(30), 0); // no muffling asked
    });

    test('doppler: approaching raises the pitch, leaving lowers it', () {
      const spatial = AudioSpatial(dopplerLevel: 1);
      double pitch(double vz) => spatial
          .mix(
            listener: _engineListener,
            position: const Audio3DPosition(0, 0, 10),
            velocity: Audio3DPosition(0, 0, vz),
          )
          .pitch;
      // Moving towards the listener at 34.3 m/s: 343 / (343 − 34.3).
      expect(pitch(-34.3), closeTo(343 / 308.7, 1e-9));
      expect(pitch(34.3), closeTo(343 / 377.3, 1e-9));
      expect(pitch(0), 1);
      // No doppler unless asked.
      final still = const AudioSpatial().mix(
        listener: _engineListener,
        position: const Audio3DPosition(0, 0, 10),
        velocity: const Audio3DPosition(0, 0, -100),
      );
      expect(still.pitch, 1);
    });

    test('a listener closing in raises the pitch', () {
      final mix = const AudioSpatial(dopplerLevel: 1).mix(
        listener: _engineListener,
        position: const Audio3DPosition(0, 0, 10),
        listenerVelocity: const Audio3DPosition(0, 0, 34.3),
      );
      expect(mix.pitch, closeTo(377.3 / 343, 1e-9));
    });
  });

  group('AudioEngine 3-D', () {
    late MockAudioBackend backend;
    late AudioEngine engine;

    setUp(() async {
      backend = MockAudioBackend();
      engine = AudioEngine.withBackend(backend);
      await engine.initialize();
      engine.setListener3D(_engineListener);
      engine.update(dt: 1 / 60);
    });

    tearDown(() async => engine.dispose());

    test('a 3-D sound starts already placed', () async {
      await engine.playSfx(
        'assets/hum.wav',
        volume: 0.8,
        position3d: const Audio3DPosition(4, 0, 0),
        spatial: const AudioSpatial(minDistance: 2, maxDistance: 20),
      );
      final play = backend.lastPlay!;
      expect(play.spatial, isTrue);
      expect(play.pan, closeTo(1, 1e-12));
      expect(play.volume, closeTo(0.8 * 0.4 / 0.9, 1e-12));
    });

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
        position3d: const Audio3DPosition(0, 0, 5),
      );
      final b = await engine.playSfx(
        'assets/b.wav',
        position3d: const Audio3DPosition(0, 0, 5),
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

    test('nothing is sent while nothing changes', () async {
      await engine.playSfx(
        'assets/a.wav',
        position3d: const Audio3DPosition(3, 0, 0),
      );
      engine
        ..update(dt: 1 / 60)
        ..update(dt: 1 / 60);
      expect(backend.mixes, isEmpty);
    });

    test('turning the listener re-places every sound', () async {
      await engine.playSfx(
        'assets/a.wav',
        position3d: const Audio3DPosition(3, 0, 0),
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
        position3d: const Audio3DPosition(0, 0, 30),
        spatial: const AudioSpatial(maxDistance: 100, dopplerLevel: 1),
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
        position3d: const Audio3DPosition(0, 0, 30),
        spatial: const AudioSpatial(maxDistance: 1000, dopplerLevel: 1),
      );
      engine
        ..updateSfxPosition(id!, const Audio3DPosition(0, 0, 500))
        ..update(dt: 1 / 60);
      expect(backend.mixes.single.values[2], 1);
    });

    test(
      'channel volume reaches 3-D sounds with their next placement',
      () async {
        await engine.playSfx(
          'assets/a.wav',
          position3d: const Audio3DPosition(0, 0, 0.5),
        );
        engine
          ..setChannelVolume(AudioChannel.sfx, 0.25)
          ..update(dt: 1 / 60);
        expect(backend.mixes.single.values[0], closeTo(0.25, 1e-12));
        // A 3-D sound's volume is not also sent the 2-D way.
        expect(backend.voiceVolumes, isEmpty);
      },
    );

    test('changing how a sound fades applies at the next update', () async {
      final id = await engine.playSfx(
        'assets/a.wav',
        position3d: const Audio3DPosition(0, 0, 10),
      );
      engine
        ..setSfxSpatial(id!, const AudioSpatial(rolloff: AudioRolloff.none))
        ..update(dt: 1 / 60);
      expect(backend.mixes.single.values[0], closeTo(1, 1e-12));
    });

    test('an ended sound is no longer placed', () async {
      final id = await engine.playSfx(
        'assets/a.wav',
        position3d: const Audio3DPosition(0, 0, 5),
      );
      backend.emitVoiceEnded('v_1');
      await Future.microtask(() {});
      engine
        ..updateSfxPosition(id!, const Audio3DPosition(5, 0, 0))
        ..update(dt: 1 / 60);
      expect(backend.mixes, isEmpty);
    });
  });
}
