import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// The impulse response of the web's reverb: decaying noise, two channels,
/// as long as the room is large.
@internal
final class ReverbImpulse {
  ReverbImpulse._(this.sampleRate, this.left, this.right);

  /// Builds the impulse for a room of [roomSize] (0..1) whose highs die by
  /// [damping] (0..1), at [sampleRate]: a convolver takes only an impulse
  /// at its context's own rate.
  factory ReverbImpulse.build({
    required double sampleRate,
    required double roomSize,
    required double damping,
    math.Random? random,
  }) {
    final frames = lengthFor(sampleRate: sampleRate, roomSize: roomSize);
    final rng = random ?? math.Random();
    // (1 − damping) per second, as a factor per frame: multiplied in, with
    // no pow per sample.
    final perFrame = math
        .pow(1.0 - damping.clamp(0.0, 1.0), 1 / sampleRate)
        .toDouble();
    final left = Float32List(frames);
    final right = Float32List(frames);
    var decay = 1.0;
    for (var i = 0; i < frames; i++) {
      left[i] = (rng.nextDouble() * 2 - 1) * decay;
      right[i] = (rng.nextDouble() * 2 - 1) * decay;
      decay *= perFrame;
    }
    return ReverbImpulse._(sampleRate, left, right);
  }

  /// Frames in the impulse of a room of [roomSize] at [sampleRate]: half a
  /// second for the smallest room, three for the largest.
  static int lengthFor({
    required double sampleRate,
    required double roomSize,
  }) => math.max(
    1,
    (sampleRate * (0.5 + roomSize.clamp(0.0, 1.0) * 2.5)).round(),
  );

  /// The rate it was built at.
  final double sampleRate;

  /// The left channel.
  final Float32List left;

  /// The right channel.
  final Float32List right;

  /// Its length in frames.
  int get frames => left.length;
}
