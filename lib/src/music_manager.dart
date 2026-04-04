import 'dart:async';

import 'audio_engine.dart';
import 'enums.dart';

/// Convenience wrapper around [AudioEngine] for background music.
///
/// Drop-in compatible with the original `MusicManager`.
class MusicManager {
  final AudioEngine _engine;

  MusicManager(this._engine);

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

  Future<void> pause() => _engine.pauseMusic();

  Future<void> resume() => _engine.resumeMusic();

  Future<void> stop({
    bool fadeOut = false,
    Duration fadeDuration = const Duration(seconds: 1),
  }) => _engine.stopMusic(fadeOut: fadeOut, fadeDuration: fadeDuration);

  void setChannelVolume(double volume) =>
      _engine.setChannelVolume(AudioChannel.music, volume);

  bool get isPlaying => _engine.isMusicPlaying;
}
