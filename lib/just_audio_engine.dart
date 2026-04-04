/// just_audio_engine — High-performance audio processing pipeline for just_game_engine.
///
/// Supported platforms: Android, iOS, macOS, Windows, Linux, Web.
/// Native backends: AVAudioEngine (iOS/macOS), XAudio2 (Windows),
///                  OpenAL Soft (Linux), Oboe/SoundPool (Android).
/// Web backend: Web Audio API (dart:js_interop, no WASM required).
library;

// Public API
export 'src/enums.dart';
export 'src/audio_effect.dart';
export 'src/audio_3d.dart';
export 'src/audio_bus.dart';
export 'src/audio_clip.dart';
export 'src/audio_stream.dart';
export 'src/audio_engine.dart';
export 'src/sound_effect_manager.dart';
export 'src/music_manager.dart';

// Backend interface (for advanced users / testing)
export 'src/backend/audio_backend.dart';
export 'src/backend/audio_backend_factory.dart';
