// PlaybackClock: where a web voice is in its buffer, at whatever rate it
// plays.

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/src/backend/web/playback_clock.dart';

void main() {
  test('a voice at 1.5x paused after 2 s is 3 s into its buffer', () {
    final clock = PlaybackClock()
      ..retime(10, 1.5)
      ..start(10)
      ..pause(12);
    expect(clock.position(20, duration: 60, loop: false), closeTo(3, 1e-12));
  });

  test('a rate change counts each stretch at its own rate', () {
    final clock = PlaybackClock()
      ..start(0)
      ..retime(2, 2) // 2 s at 1x
      ..retime(3, 0.5); // 1 s at 2x
    // Then 2 s at 0.5x.
    expect(clock.position(5, duration: 60, loop: false), closeTo(5, 1e-12));
  });

  test('a looping voice wraps round its buffer', () {
    final clock = PlaybackClock()..start(0);
    expect(clock.position(7, duration: 3, loop: true), closeTo(1, 1e-12));
  });

  test('a one-shot stops at its end', () {
    final clock = PlaybackClock()..start(0);
    expect(clock.position(7, duration: 3, loop: false), 3);
  });

  test('a paused voice stays where it paused', () {
    final clock = PlaybackClock()
      ..start(0)
      ..pause(1);
    expect(clock.position(50, duration: 10, loop: false), closeTo(1, 1e-12));
    clock.start(50);
    expect(clock.position(52, duration: 10, loop: false), closeTo(3, 1e-12));
  });

  test('folding counts on from within the pass it is in', () {
    final clock = PlaybackClock()
      ..start(0)
      ..fold(7, 3);
    expect(clock.position(7.5, duration: 3, loop: false), closeTo(1.5, 1e-12));
  });
}
