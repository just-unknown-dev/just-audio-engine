import 'package:flutter/foundation.dart';

import '../spatial/audio_3d_voice.dart';
import 'audio_channel.dart';
import 'audio_state.dart';

/// One voice the engine plays (a sound effect, the music, a stream's) and
/// what the engine knows of it.
@internal
final class AudioClip {
  /// A clip [id] of [path] playing [voiceId] on [channel] at its own
  /// [rawVolume].
  AudioClip({
    required this.id,
    required this.path,
    required this.channel,
    required this._voiceId,
    required this.rawVolume,
    this.placement,
  });

  /// The engine's name for it (`sfx_3`, `music`, `stream`).
  final String id;

  /// The asset it plays, as it was asked for.
  final String path;

  /// The channel whose volume scales it.
  final AudioChannel channel;

  /// Where a 3-D sound is and how it is heard; null for a 2-D one.
  final Audio3DVoice? placement;

  String? _voiceId;

  /// The backend's voice, until it ends or is stopped.
  String? get voiceId => _voiceId;

  /// The clip's own volume, before its channel's scales it.
  double rawVolume;

  /// Playing or paused; stopped once it has no voice.
  AudioState state = AudioState.playing;

  /// The own volume a fade the backend runs is heading for; null when none
  /// runs.
  double? fadeTarget;

  /// When that fade ends, on the engine's clock (microseconds).
  int fadeEndMicros = 0;

  /// Whether it still has its voice: playing or paused.
  bool get isAlive => _voiceId != null;

  /// Whether it is playing now.
  bool get isPlaying => isAlive && state == AudioState.playing;

  /// The voice played to its end, was stopped, or was taken for another:
  /// the clip holds no voice.
  void markEnded() {
    _voiceId = null;
    state = AudioState.stopped;
    fadeTarget = null;
  }
}
