import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// Where a voice is in its buffer: the web's buffer sources cannot say, so
/// this follows them. The buffer advances at the voice's rate (speed ×
/// pitch), which can change while it plays.
@internal
final class PlaybackClock {
  /// The position, in seconds of the buffer, at [_since].
  double _offset = 0;

  /// The context time the position was last worked out at.
  double _since = 0;

  /// The playback rate since [_since].
  double _rate = 1;

  bool _running = false;

  /// Whether the buffer is advancing.
  bool get isRunning => _running;

  /// The playback rate.
  double get rate => _rate;

  /// Starts (or resumes) at context time [now], from where it was.
  void start(double now) {
    _since = now;
    _running = true;
  }

  /// The rate changes to [rate] at context time [now].
  void retime(double now, double rate) {
    if (_running) {
      _offset += (now - _since) * _rate;
      _since = now;
    }
    _rate = rate;
  }

  /// Stops advancing at context time [now], keeping the position.
  void pause(double now) {
    if (!_running) return;
    _offset += (now - _since) * _rate;
    _since = now;
    _running = false;
  }

  /// Folds the position into one pass of [duration] at context time [now]:
  /// a voice that looped and now plays its pass out counts from that pass.
  void fold(double now, double duration) {
    if (_running) {
      _offset += (now - _since) * _rate;
      _since = now;
    }
    if (duration > 0) _offset %= duration;
  }

  /// The position in the buffer, in seconds, at context time [now]: within
  /// [duration], wrapped round when the voice loops.
  double position(double now, {required double duration, required bool loop}) {
    var at = _offset + (_running ? (now - _since) * _rate : 0);
    if (duration <= 0) return 0;
    if (loop) {
      at %= duration;
    } else {
      at = math.min(at, duration);
    }
    return math.max(at, 0);
  }
}
