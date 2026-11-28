import '../backend/audio_effect.dart';
import '../spatial/audio_3d_position.dart';
import '../spatial/audio_3d_settings.dart';
import 'audio_channel.dart';
import 'audio_engine.dart';

/// An [AudioEngine]'s sound effects, by themselves: what a game's sound
/// code needs.
class SoundEffectManager {
  /// The sound effects of [_engine].
  SoundEffectManager(this._engine);

  final AudioEngine _engine;

  /// Plays [path] as a sound effect and returns its ID; see
  /// [AudioEngine.playSfx].
  Future<String?> play(
    String path, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    List<AudioEffect> effects = const [],
    Audio3DPosition? position3D,
    Audio3DSettings settings3D = const Audio3DSettings(),
    AudioChannel channel = AudioChannel.sfx,
  }) => _engine.playSfx(
    path,
    volume: volume,
    loop: loop,
    pan: pan,
    pitch: pitch,
    speed: speed,
    effects: effects,
    position3D: position3D,
    settings3D: settings3D,
    channel: channel,
  );

  /// Stops the sound effect [id].
  Future<void> stop(String id) => _engine.stopSfx(id);

  /// Stops every sound effect.
  Future<void> stopAll() => _engine.stopAllSfx();

  /// Sets the sound effect [id]'s own volume.
  Future<void> setVolume(String id, double volume) =>
      _engine.setSfxVolume(id, volume);

  /// Sets the sound effect [id]'s pitch while it plays (1 as recorded).
  Future<void> setPitch(String id, double pitch) =>
      _engine.setSfxPitch(id, pitch);

  /// Sets how fast the sound effect [id] plays while it plays (1 as
  /// recorded).
  Future<void> setSpeed(String id, double speed) =>
      _engine.setSfxSpeed(id, speed);

  /// Sets the sound-effect channel's volume, 0..1.
  void setChannelVolume(double volume) =>
      _engine.setChannelVolume(AudioChannel.sfx, volume);
}
