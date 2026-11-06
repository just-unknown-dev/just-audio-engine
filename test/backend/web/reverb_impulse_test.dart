// ReverbImpulse: the web reverb's impulse, built at its context's rate.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/src/backend/web/reverb_impulse.dart';

void main() {
  test('is built at the rate it is given, as long as the room', () {
    // A convolver takes only an impulse at its context's rate: 48 kHz
    // here, where 44.1 kHz was once hard-coded.
    final ir = ReverbImpulse.build(
      sampleRate: 48000,
      roomSize: 0.5,
      damping: 0.5,
    );
    expect(ir.sampleRate, 48000);
    expect(ir.frames, 48000 * 1.75);
    expect(ir.right, hasLength(ir.frames));
    expect(ReverbImpulse.lengthFor(sampleRate: 44100, roomSize: 1), 44100 * 3);
  });

  test('decays as (1 - damping) per second', () {
    final ir = ReverbImpulse.build(
      sampleRate: 1000,
      roomSize: 1,
      damping: 0.75,
      random: math.Random(1),
    );
    // Noise in −1..1 under an envelope of 0.25^t: past 2 s, under 1/16.
    final late = ir.left.sublist(2000);
    expect(late.every((s) => s.abs() <= 1 / 16 + 1e-6), isTrue);
    expect(ir.left.take(100).any((s) => s.abs() > 0.5), isTrue);
  });

  test('a seeded random builds the same impulse', () {
    ReverbImpulse build() => ReverbImpulse.build(
      sampleRate: 8000,
      roomSize: 0,
      damping: 0.2,
      random: math.Random(7),
    );
    expect(build().left, build().left);
  });
}
