// How a 3-D sound is heard from the listener: Audio3DSettings's
// attenuation, cutoff and mix.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/just_audio_engine.dart';
import 'package:just_audio_engine/src/spatial/audio_3d_mix_values.dart';

/// just_game_engine's axes: +Z forward, −Y up; right is +X.
const _engineListener = Audio3DListener(
  forward: Audio3DPosition(0, 0, 1),
  up: Audio3DPosition(0, -1, 0),
);

void main() {
  group('attenuation', () {
    const settings = Audio3DSettings(minDistance: 2, maxDistance: 20);

    test('full within minDistance, silent from maxDistance', () {
      expect(settings.attenuation(0), 1);
      expect(settings.attenuation(2), 1);
      expect(settings.attenuation(20), 0);
      expect(settings.attenuation(100), 0);
    });

    test('inverse falls as min/d, eased to reach silence at max', () {
      // min/d = 0.5 at 4, min/max = 0.1: (0.5 − 0.1) / 0.9.
      expect(settings.attenuation(4), closeTo(0.4 / 0.9, 1e-12));
      // Always falling.
      var last = 1.0;
      for (var d = 2.0; d <= 20; d += 0.5) {
        final a = settings.attenuation(d);
        expect(a, lessThanOrEqualTo(last));
        last = a;
      }
    });

    test('linear falls in a straight line', () {
      const linear = Audio3DSettings(
        minDistance: 2,
        maxDistance: 20,
        rolloff: Audio3DRolloff.linear,
      );
      expect(linear.attenuation(11), closeTo(0.5, 1e-12));
    });

    test('none never fades', () {
      const flat = Audio3DSettings(rolloff: Audio3DRolloff.none);
      expect(flat.attenuation(1e6), 1);
    });

    test('the rolloff names, which the engine saves, stay', () {
      expect(Audio3DRolloff.values.map((r) => r.name), [
        'inverse',
        'linear',
        'none',
      ]);
    });
  });

  group('mix', () {
    test('a sound to the listener\'s right pans right, in either axes', () {
      const settings = Audio3DSettings();
      final engine = settings.mix(
        listener: _engineListener,
        position: const Audio3DPosition(5, 0, 0),
      );
      expect(engine.pan, closeTo(1, 1e-12));
      // OpenGL's axes (the defaults): −Z forward, +Y up; right is +X too.
      final gl = settings.mix(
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
      final mix = const Audio3DSettings().mix(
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
        final mix = const Audio3DSettings().mix(
          listener: _engineListener,
          position: p,
        );
        expect(mix.pan, closeTo(0, 1e-12), reason: '$p');
      }
    });

    test('the pan eases to the centre inside minDistance', () {
      const settings = Audio3DSettings(minDistance: 2);
      final mix = settings.mix(
        listener: _engineListener,
        position: const Audio3DPosition(1, 0, 0),
      );
      expect(mix.pan, closeTo(0.5, 1e-12));
      final at = settings.mix(
        listener: _engineListener,
        position: Audio3DPosition.zero,
      );
      expect((at.gain, at.pan, at.pitch, at.lowPass), (1.0, 0.0, 1.0, 0.0));
    });

    test('muffling closes with distance, open near', () {
      const settings = Audio3DSettings(
        minDistance: 1,
        maxDistance: 21,
        farCutoff: 1000,
      );
      double cutoffAt(double z) => settings
          .mix(listener: _engineListener, position: Audio3DPosition(0, 0, z))
          .lowPass;
      expect(cutoffAt(1), 0); // open
      expect(cutoffAt(21), closeTo(1000, 1e-6));
      // Half way in distance is half way in pitch: √(20000 · 1000).
      expect(cutoffAt(11), closeTo(math.sqrt(20000 * 1000), 1e-6));
      expect(const Audio3DSettings().cutoff(30), 0); // no muffling asked
    });

    test('doppler: approaching raises the pitch, leaving lowers it', () {
      const settings = Audio3DSettings(dopplerLevel: 1);
      double pitch(double vz) => settings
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
      final still = const Audio3DSettings().mix(
        listener: _engineListener,
        position: const Audio3DPosition(0, 0, 10),
        velocity: const Audio3DPosition(0, 0, -100),
      );
      expect(still.pitch, 1);
    });

    test('a listener closing in raises the pitch', () {
      final mix = const Audio3DSettings(dopplerLevel: 1).mix(
        listener: _engineListener,
        position: const Audio3DPosition(0, 0, 10),
        listenerVelocity: const Audio3DPosition(0, 0, 34.3),
      );
      expect(mix.pitch, closeTo(377.3 / 343, 1e-9));
    });

    test('mixInto, the per-frame form, works out the same mix', () {
      const settings = Audio3DSettings(
        maxDistance: 40,
        dopplerLevel: 1,
        farCutoff: 2000,
      );
      final out = Audio3DMixValues();
      settings.mixInto(
        out,
        listener: _engineListener,
        x: 3,
        y: -2,
        z: 9,
        vx: 1,
        vz: -12,
        listenerVz: 4,
      );
      final mix = settings.mix(
        listener: _engineListener,
        position: const Audio3DPosition(3, -2, 9),
        velocity: const Audio3DPosition(1, 0, -12),
        listenerVelocity: const Audio3DPosition(0, 0, 4),
      );
      expect(
        (out.gain, out.pan, out.pitch, out.lowPass),
        (mix.gain, mix.pan, mix.pitch, mix.lowPass),
      );
    });
  });

  test('copyWith replaces what it is given', () {
    const settings = Audio3DSettings(minDistance: 2, maxDistance: 9);
    expect(
      settings.copyWith(rolloff: Audio3DRolloff.linear),
      const Audio3DSettings(
        minDistance: 2,
        maxDistance: 9,
        rolloff: Audio3DRolloff.linear,
      ),
    );
  });
}
