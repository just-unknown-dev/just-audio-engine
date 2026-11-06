import 'package:flutter/foundation.dart';

import 'audio_channel.dart';
import 'audio_clip.dart';

/// What an `AudioStream` asks of the engine that made it: its voice is one
/// of the engine's, scaled by its channel, kept in the voice pool and
/// forgotten when it ends.
@internal
abstract interface class ClipHost {
  /// Starts a voice of [sourceId] on [channel], at its own [rawVolume]
  /// (or, for a fade in, at [startVolume] as heard); null when it could not
  /// start, or the engine has gone.
  Future<AudioClip?> startClip(
    String sourceId, {
    required String id,
    required String path,
    required AudioChannel channel,
    required double rawVolume,
    required bool loop,
    bool protected = false,
    double? startVolume,
  });

  /// Stops [clip]'s voice.
  Future<void> stopClip(AudioClip clip);

  /// Pauses [clip]'s voice.
  Future<void> pauseClip(AudioClip clip);

  /// Resumes [clip]'s voice.
  Future<void> resumeClip(AudioClip clip);

  /// Sets [clip]'s own volume, ending a fade on it.
  Future<void> setClipVolume(AudioClip clip, double rawVolume);

  /// Fades [clip]'s own volume to [rawTarget] over [duration].
  Future<void> fadeClip(AudioClip clip, double rawTarget, Duration duration);

  /// A stream let go of its [sourceId] (null if it had none left).
  Future<void> releaseStream(Object stream, String? sourceId);
}
