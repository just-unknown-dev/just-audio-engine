import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'audio_3d_listener.dart';
import 'audio_3d_mix.dart';
import 'audio_3d_mix_values.dart';
import 'audio_3d_position.dart';

/// How a 3-D sound gets quieter with distance from the listener.
///
/// Saved by name (`inverse`, `linear`, `none`): the names stay.
enum Audio3DRolloff {
  /// Falls as `minDistance / distance`, the way sound falls off in the open,
  /// eased so it reaches silence at `maxDistance`.
  inverse,

  /// Falls in a straight line, from full volume at `minDistance` to silence
  /// at `maxDistance`.
  linear,

  /// Never fades: the sound is only panned by where it is.
  none,
}

/// How a 3-D sound is heard from the listener: how it fades with distance,
/// how much moving changes its pitch, and how far it is muffled.
///
/// Every platform hears it the same: the engine works out each sound's
/// volume, pan, pitch and low-pass cutoff in Dart ([mix]) and sends them on.
class Audio3DSettings {
  /// Full volume within [minDistance] world units; silent beyond
  /// [maxDistance] (unless the [rolloff] is [Audio3DRolloff.none]); no
  /// doppler and no muffling unless [dopplerLevel] and [farCutoff] say so.
  const Audio3DSettings({
    this.minDistance = 1,
    this.maxDistance = 50,
    this.rolloff = Audio3DRolloff.inverse,
    this.dopplerLevel = 0,
    this.farCutoff = 0,
  }) : assert(minDistance > 0, 'minDistance must be above 0'),
       assert(maxDistance >= minDistance, 'maxDistance below minDistance'),
       assert(dopplerLevel >= 0, 'dopplerLevel below 0'),
       assert(farCutoff >= 0, 'farCutoff below 0');

  /// Within this distance the sound plays at full volume, and its pan eases
  /// to the centre as it nears the listener (so it does not flip from ear to
  /// ear when it passes through).
  final double minDistance;

  /// At and beyond this distance the sound is silent, unless the [rolloff]
  /// is [Audio3DRolloff.none]; [farCutoff] is reached here too.
  final double maxDistance;

  /// How the sound fades between [minDistance] and [maxDistance].
  final Audio3DRolloff rolloff;

  /// How much moving changes the pitch: 0 is none, 1 the real-world doppler
  /// effect at the speed of sound. Velocities are worked out from how
  /// positions change between updates.
  final double dopplerLevel;

  /// The low-pass cutoff, in Hz, the sound is muffled to at [maxDistance]:
  /// it opens as the sound comes closer, fully at [minDistance]. 0 leaves
  /// the sound unmuffled. Android has no per-voice filter and ignores it.
  final double farCutoff;

  /// The speed of sound in metres per second, for a world measured in
  /// metres. `AudioEngine.speedOfSound` holds the one in use.
  static const double speedOfSoundInAir = 343;

  /// Cutoffs at or above this are an open filter, and are sent as 0.
  static const double openCutoff = 20000;

  /// The doppler pitch factor never leaves this range (one octave either
  /// way), whatever the speeds.
  static const double maxDoppler = 2;

  /// A copy with the given fields replaced.
  Audio3DSettings copyWith({
    double? minDistance,
    double? maxDistance,
    Audio3DRolloff? rolloff,
    double? dopplerLevel,
    double? farCutoff,
  }) => Audio3DSettings(
    minDistance: minDistance ?? this.minDistance,
    maxDistance: maxDistance ?? this.maxDistance,
    rolloff: rolloff ?? this.rolloff,
    dopplerLevel: dopplerLevel ?? this.dopplerLevel,
    farCutoff: farCutoff ?? this.farCutoff,
  );

  /// How loud the sound is at [distance], 0..1, by the [rolloff].
  double attenuation(double distance) {
    if (rolloff == Audio3DRolloff.none || distance <= minDistance) return 1;
    if (distance >= maxDistance) return 0;
    if (rolloff == Audio3DRolloff.linear) {
      return 1 - (distance - minDistance) / (maxDistance - minDistance);
    }
    // Inverse distance, shifted and scaled to be 1 at minDistance and 0 at
    // maxDistance: the same curve, without a sudden cut at the far end.
    final far = minDistance / maxDistance;
    return (minDistance / distance - far) / (1 - far);
  }

  /// The low-pass cutoff at [distance], in Hz; 0 when the filter is open.
  double cutoff(double distance) {
    if (farCutoff <= 0 || farCutoff >= openCutoff) return 0;
    final span = maxDistance - minDistance;
    final t = span <= 0
        ? (distance > minDistance ? 1.0 : 0.0)
        : ((distance - minDistance) / span).clamp(0.0, 1.0);
    if (t == 0) return 0;
    // Even steps in pitch, not in Hz: from wide open down to farCutoff.
    final hz = math.exp(
      math.log(openCutoff) * (1 - t) + math.log(farCutoff) * t,
    );
    return hz >= openCutoff ? 0 : hz;
  }

  /// How a sound at [position], moving at [velocity], is heard by
  /// [listener], moving at [listenerVelocity]; velocities in world units per
  /// second, sound at [speedOfSound] in the same units.
  Audio3DMix mix({
    required Audio3DListener listener,
    required Audio3DPosition position,
    Audio3DPosition velocity = Audio3DPosition.zero,
    Audio3DPosition listenerVelocity = Audio3DPosition.zero,
    double speedOfSound = speedOfSoundInAir,
  }) {
    final out = Audio3DMixValues();
    mixInto(
      out,
      listener: listener,
      x: position.x,
      y: position.y,
      z: position.z,
      vx: velocity.x,
      vy: velocity.y,
      vz: velocity.z,
      listenerVx: listenerVelocity.x,
      listenerVy: listenerVelocity.y,
      listenerVz: listenerVelocity.z,
      speedOfSound: speedOfSound,
    );
    return Audio3DMix(
      gain: out.gain,
      pan: out.pan,
      pitch: out.pitch,
      lowPass: out.lowPass,
    );
  }

  /// [mix], written into [out]: the engine's per-frame form, which makes no
  /// objects. The sound is at ([x], [y], [z]) moving at ([vx], [vy], [vz]);
  /// the listener moves at ([listenerVx], [listenerVy], [listenerVz]).
  @internal
  void mixInto(
    Audio3DMixValues out, {
    required Audio3DListener listener,
    required double x,
    required double y,
    required double z,
    double vx = 0,
    double vy = 0,
    double vz = 0,
    double listenerVx = 0,
    double listenerVy = 0,
    double listenerVz = 0,
    double speedOfSound = speedOfSoundInAir,
  }) {
    final dx = x - listener.position.x;
    final dy = y - listener.position.y;
    final dz = z - listener.position.z;
    final distance = math.sqrt(dx * dx + dy * dy + dz * dz);
    out.gain = attenuation(distance);
    if (distance < 1e-9) {
      out
        ..pan = 0
        ..pitch = 1
        ..lowPass = 0;
      return;
    }
    final ux = dx / distance, uy = dy / distance, uz = dz / distance;

    // Right = forward × up, normalised.
    final f = listener.forward, u = listener.up;
    var rx = f.y * u.z - f.z * u.y;
    var ry = f.z * u.x - f.x * u.z;
    var rz = f.x * u.y - f.y * u.x;
    final rLength = math.sqrt(rx * rx + ry * ry + rz * rz);
    var pan = 0.0;
    if (rLength > 1e-9) {
      rx /= rLength;
      ry /= rLength;
      rz /= rLength;
      pan = (ux * rx + uy * ry + uz * rz).clamp(-1.0, 1.0);
      // Near the listener the side it is on means little: ease to centre.
      if (distance < minDistance) pan *= distance / minDistance;
    }

    var pitch = 1.0;
    if (dopplerLevel > 0 && speedOfSound > 0) {
      // Speeds along the line from the listener to the sound: the listener
      // closing in raises the pitch, the sound moving away lowers it.
      final limit = speedOfSound * 0.5;
      final toward = (listenerVx * ux + listenerVy * uy + listenerVz * uz)
          .clamp(-limit, limit);
      final away = (vx * ux + vy * uy + vz * uz).clamp(-limit, limit);
      final shift = (speedOfSound + toward) / (speedOfSound + away);
      pitch = (1 + (shift - 1) * dopplerLevel).clamp(
        1 / maxDoppler,
        maxDoppler,
      );
    }

    out
      ..pan = pan
      ..pitch = pitch
      ..lowPass = cutoff(distance);
  }

  @override
  bool operator ==(Object other) =>
      other is Audio3DSettings &&
      other.minDistance == minDistance &&
      other.maxDistance == maxDistance &&
      other.rolloff == rolloff &&
      other.dopplerLevel == dopplerLevel &&
      other.farCutoff == farCutoff;

  @override
  int get hashCode =>
      Object.hash(minDistance, maxDistance, rolloff, dopplerLevel, farCutoff);
}
