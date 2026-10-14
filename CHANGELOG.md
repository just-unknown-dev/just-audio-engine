## 1.0.2

* Updates the minimum supported SDK version to Flutter 3.44/Dart 3.12.
* Migrates to built-in Kotlin: the Android plugin no longer applies the Kotlin Gradle plugin, which future Flutter versions refuse to build. It builds with AGP 9.1 and Kotlin 2.4, in apps with `android.builtInKotlin` on or off.
* Android: `loadSource` answers once SoundPool has decoded the sound. A sound played straight after loading (the first play of every sound effect) was silent ("sample not READY").
* Audio from a package's assets plays: a path like `packages/<name>/sfx/jump.wav` is used as the asset key it already is, on every backend, instead of being read as `assets/packages/…`. Asset Store items ship their sounds this way.
* A hot restart no longer crashes the app or leaves the last session's sounds playing. The native player outlives the Dart isolate, and a restarted app initializes it again without having disposed it: Windows now disposes first (a second XAudio2 engine was released under live voices, crashing the next dispose), Linux too (a second poller thread was `std::terminate`), macOS and iOS detach the old environment node and voices, and Android releases the old SoundPool and media players.
* iOS builds again: the player referred to a class from another plugin (`FlutterLocalNotificationsPlugin`) and mixed `Double` and `Float` in the listener's orientation.
* Sounds load on iOS and macOS: assets are looked up in `flutter_assets` through `FlutterDartProject.lookupKey(forAsset:)`, as Android and Windows already did, instead of in the app bundle's own resources, where they never are.
* `setLoop` works on a sound that is playing on Windows, iOS and macOS (it was only kept for the next play): set to loop, it carries on past its end; set back, it ends after the pass that is playing.
* `cancelFadeSfx`/`cancelFadeMusic` stop a fade on every native platform; they threw `MissingPluginException` there. A new fade on a voice also stops the one already running instead of fighting it.
* A method a platform's plugin does not have is a no-op there instead of an exception in the game.
* iOS and macOS let go of a sound's audio nodes when it ends; they were only freed by `stop`.

## 1.0.1

* Shifted memory management responsibilities to the `just_memory` package for cleaner separation of concerns and improved maintainability.

## 1.0.0

* Initial release of `just_audio_engine` — high-performance audio processing pipeline for `just_game_engine`.
* Multi-platform support with platform-native backends:
  * **iOS / macOS** — AVAudioEngine
  * **Windows** — XAudio2
  * **Linux** — OpenAL Soft
  * **Android** — Oboe / SoundPool
  * **Web** — Web Audio API (`dart:js_interop`, no WASM required)
* `AudioEngine` central facade: initialise, play, pause, resume, stop, and dispose audio from a single object.
* Five logical audio channels: `master`, `music`, `sfx`, `voice`, and `ambient`.
* Per-channel and master volume control; global mute/unmute.
* `AudioBus` / `AudioBusGraph` for named mixer-bus routing with per-bus volume.
* `AudioClip` lifecycle management with `AudioState` (`stopped`, `playing`, `paused`).
* `AudioStream` for streaming long-form audio without full preload.
* `SoundEffectManager` and `MusicManager` high-level helpers.
* `VoicePool` for efficient voice reuse and limiting concurrent playback.
* 3D spatial audio via `Audio3DPosition` and `Audio3DListener` (position, forward, up vectors).
* DSP effects pipeline — `AudioEffect` supports: `reverb`, `lowpass`, `highpass`, `bandpass`, `eq`, `distortion`, `chorus`, `delay`.
* Asset-path source cache to avoid redundant backend loads.
* `AudioEngine.withBackend()` constructor for injecting a test double backend.
