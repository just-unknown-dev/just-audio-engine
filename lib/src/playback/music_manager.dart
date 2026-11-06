import 'audio_channel.dart';
import 'audio_engine.dart';

/// An [AudioEngine]'s music, by itself: what a game's music code needs.
class MusicManager {
  /// The music of [_engine].
  MusicManager(this._engine);

  final AudioEngine _engine;

  /// Plays [path] as the music; see [AudioEngine.playMusic].
  Future<void> play(
    String path, {
    double volume = 1.0,
    bool loop = true,
    bool fadeIn = false,
    Duration fadeDuration = const Duration(seconds: 2),
  }) => _engine.playMusic(
    path,
    volume: volume,
    loop: loop,
    fadeIn: fadeIn,
    fadeDuration: fadeDuration,
  );

  /// Pauses the music.
  Future<void> pause() => _engine.pauseMusic();

  /// Resumes the music.
  Future<void> resume() => _engine.resumeMusic();

  /// Stops the music; see [AudioEngine.stopMusic].
  Future<void> stop({
    bool fadeOut = false,
    Duration fadeDuration = const Duration(seconds: 1),
  }) => _engine.stopMusic(fadeOut: fadeOut, fadeDuration: fadeDuration);

  /// Sets the music channel's volume, 0..1.
  void setChannelVolume(double volume) =>
      _engine.setChannelVolume(AudioChannel.music, volume);

  /// Whether the music is playing (not paused).
  bool get isPlaying => _engine.isMusicPlaying;
}
