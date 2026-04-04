import 'backend/audio_backend.dart';

/// A named mixer bus that aggregates voices from a logical channel.
///
/// Volume is applied by the [AudioEngine] as a multiplier at play time —
/// the bus does not maintain per-voice references (the native side does).
class AudioBus {
  final String name;
  double _volume;
  final AudioBackend _backend;

  AudioBus({
    required this.name,
    required AudioBackend backend,
    double initialVolume = 1.0,
  }) : _backend = backend,
       _volume = initialVolume.clamp(0.0, 1.0);

  double get volume => _volume;

  /// Updates the bus volume (0.0–1.0). The change is applied immediately.
  void setVolume(double vol) {
    _volume = vol.clamp(0.0, 1.0);
    _backend.setBusVolume(name, _volume);
  }
}

/// Owns all [AudioBus] instances and resolves effective volume for a channel.
class AudioBusGraph {
  final AudioBackend _backend;

  final Map<String, AudioBus> _buses = {};

  AudioBusGraph(this._backend);

  /// Creates or retrieves a named bus.
  AudioBus bus(String name, {double initialVolume = 1.0}) {
    return _buses.putIfAbsent(
      name,
      () =>
          AudioBus(name: name, backend: _backend, initialVolume: initialVolume),
    );
  }

  /// Gets the current volume of [name], or 1.0 if not found.
  double volumeFor(String name) => _buses[name]?.volume ?? 1.0;

  void dispose() => _buses.clear();
}
