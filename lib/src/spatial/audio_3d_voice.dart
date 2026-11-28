import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'audio_3d_mix_values.dart';
import 'audio_3d_position.dart';
import 'audio_3d_settings.dart';

/// A playing 3-D sound: where it is, how it is heard, what was last sent.
@internal
final class Audio3DVoice {
  /// A sound at [position], heard by [settings], with its own [pitch].
  Audio3DVoice(this.settings, this.position, this.pitch);

  /// How it is heard with distance.
  Audio3DSettings settings;

  /// Where it is now.
  Audio3DPosition position;

  /// The sound's own pitch, before doppler.
  final double pitch;

  /// How it moves, for doppler.
  final Audio3DMotion motion = Audio3DMotion();

  /// The mix worked out for it this frame.
  final Audio3DMixValues mix = Audio3DMixValues();

  double _gain = -1, _pan = 0, _pitch = 1, _lowPass = 0;

  /// Remembers what was sent to the backend.
  void sent(double gain, double pan, double pitch, double lowPass) {
    _gain = gain;
    _pan = pan;
    _pitch = pitch;
    _lowPass = lowPass;
  }

  /// Whether a mix is far enough from the last one sent to be heard as
  /// different.
  bool differs(double gain, double pan, double pitch, double lowPass) =>
      (gain - _gain).abs() > 0.002 ||
      (pan - _pan).abs() > 0.002 ||
      (pitch - _pitch).abs() > 0.0005 ||
      (lowPass == 0) != (_lowPass == 0) ||
      (lowPass - _lowPass).abs() > _lowPass * 0.01;
}

/// A point's velocity, from where it is at each update: smoothed, so an
/// uneven frame rate does not wobble the pitch.
@internal
final class Audio3DMotion {
  static const double _smoothing = 0.08;

  double _x = 0, _y = 0, _z = 0;
  bool _seen = false;

  /// The velocity, in world units per second.
  double vx = 0, vy = 0, vz = 0;

  /// Takes [p] as where the point is [step] seconds after the last call.
  void track(Audio3DPosition p, double step, double speedOfSound) {
    if (_seen && step > 0) {
      final x = (p.x - _x) / step;
      final y = (p.y - _y) / step;
      final z = (p.z - _z) / step;
      final limit = speedOfSound * 0.5;
      if (x * x + y * y + z * z > limit * limit) {
        // A jump (a respawn, a teleport), not a move: no doppler from it.
        vx = vy = vz = 0;
      } else {
        final k = math.min(1.0, step / _smoothing);
        vx += (x - vx) * k;
        vy += (y - vy) * k;
        vz += (z - vz) * k;
      }
    }
    if (step > 0 || !_seen) {
      _x = p.x;
      _y = p.y;
      _z = p.z;
      _seen = true;
    }
  }

  /// Where the point was, moved by −([x], [y], [z]) with the world it is
  /// in: no speed from the move.
  void shift(double x, double y, double z) {
    _x -= x;
    _y -= y;
    _z -= z;
  }

  /// Forgets where the point was: the next [track] starts afresh.
  void reset() {
    _seen = false;
    vx = vy = vz = 0;
  }
}
