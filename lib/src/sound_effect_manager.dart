import 'dart:async';

import 'audio_engine.dart';
import 'enums.dart';
import 'audio_effect.dart';
import 'audio_3d.dart';

/// Convenience wrapper around [AudioEngine] for one-shot & looping SFX.
///
/// Drop-in compatible with the original `SoundEffectManager`.
class SoundEffectManager {
  final AudioEngine _engine;

  SoundEffectManager(this._engine);

  Future<String?> play(
    String path, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    List<AudioEffect> effects = const [],
    Audio3DPosition? position3d,
    AudioSpatial spatial = const AudioSpatial(),
    AudioChannel channel = AudioChannel.sfx,
  }) => _engine.playSfx(
    path,
    volume: volume,
    loop: loop,
    pan: pan,
    pitch: pitch,
    speed: speed,
    effects: effects,
    position3d: position3d,
    spatial: spatial,
    channel: channel,
  );

  Future<void> stop(String id) => _engine.stopSfx(id);

  Future<void> stopAll() => _engine.stopAllSfx();

  Future<void> setVolume(String id, double volume) =>
      _engine.setSfxVolume(id, volume);

  void setChannelVolume(double volume) =>
      _engine.setChannelVolume(AudioChannel.sfx, volume);
}
