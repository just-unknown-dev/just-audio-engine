/// A mixer channel: every sound plays on one, and each has its own volume
/// (`AudioEngine.setChannelVolume`).
///
/// The engine scales each voice by its channel's volume itself, the same on
/// every platform; [master] is applied once more, over everything, by the
/// platform's player.
enum AudioChannel {
  /// Everything: the global volume.
  master,

  /// Background music and music streams.
  music,

  /// Sound effects.
  sfx,

  /// Dialogue and voice-over.
  voice,

  /// Ambience: wind, rain, a room's hum.
  ambient,
}
