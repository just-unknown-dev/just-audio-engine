/// Where a sound is in its life, as `AudioStream.state` says.
enum AudioState {
  /// Not playing: never started, stopped, or played to its end.
  stopped,

  /// Playing.
  playing,

  /// Paused, keeping its place.
  paused,
}
