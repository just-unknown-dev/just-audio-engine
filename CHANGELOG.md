## Unreleased

### Added

* `AudioEngine.sources`: what is loaded now — each sound's size in memory (`AudioSourceInfo.bytes`: Windows, Android and the web say), whether it plays, and how long ago it was asked for.
* `AudioEngine.unloadUnused(bytes:, idle:)`: lets go of decoded sounds nothing plays, those unused longest first; the next sound of one loads it again.

### Fixed

* iOS and macOS build: the plugin's `handle` method was private, which Swift refuses (2.0.0 and 2.1.0 did not build there).

## 2.1.0

### Added

* `AudioEngine.setSfxPitch(id, pitch)` and `setSfxSpeed(id, speed)`, and `SoundEffectManager.setPitch` and `setSpeed`: a sound effect's pitch and speed change while it plays (an engine note following its rpm), on every backend. A pitch or speed that is not a positive number, or an id that is not playing, does nothing.
* `AudioEngine.shiftOrigin(x, y, z)`: every placed 3-D voice, the listener and the motion each is heard with move back by that much, so a game whose world's origin shifts (just_game_engine's floating origin) hears nothing jump and no Doppler from the shift.
* `AudioEngine.isStarting`: whether `initialize` is under way. A sound asked for meanwhile plays once the backend has started.

### Changed

* **Windows: the audio device opens off the platform thread.** `initialize` starts Media Foundation and XAudio2 on the plugin's worker thread and answers once the device is open, so the app keeps running meanwhile. This took 0.4–0.7 s on a laptop, all of it on the platform thread, where Flutter also runs Dart. A plugin without a view (a headless engine) still starts audio at once.

## 2.0.0

A restructure (feature folders, 3-D names that say so, one effects API), streams that stream, and fixes on every platform: web assets load, Windows reports a sound's end at once and no longer frees audio it is playing, and iOS/macOS survive interruptions and output changes.

### Breaking

* Renamed (3-D names carry the tag):
  * `AudioSpatial` → `Audio3DSettings`
  * `AudioSpatialMix` → `Audio3DMix`
  * `AudioRolloff` → `Audio3DRolloff` (its values `inverse`, `linear`, `none` are unchanged, so saved names still load)
  * `playSfx(position3d:, spatial:)` and `SoundEffectManager.play(position3d:, spatial:)` → `position3D:`, `settings3D:`
  * `AudioEngine.setSfxSpatial` → `setSfx3DSettings`
  * `AudioEngine.debugActiveClips` (ID → clip) → `debugActiveSfx` (ID → asset path; `debugActiveClips.values.map((c) => c.path)` is `debugActiveSfx.values`)
* Streams belong to the engine: `AudioStream(path:, channel:)` + `open(backend, voicePool:)` → `AudioEngine.openStream(path, {channel})`, which returns the stream, or null when it cannot load. `AudioEngine.voicePool` is gone.
* Effects: `AudioEffectType` is `reverb`, `lowpass`, `highpass`, `eq` (`bandpass`, `distortion`, `chorus` and `delay` did nothing, or nothing on most platforms, and are gone, as is `AudioEffect.delay`). `AudioBackend.setVoiceEffect` + `clearVoiceEffects` → `setVoiceEffects(voiceId, effects)`, which sets the whole chain in order. `AudioEffect.toMap()` sends `type` (was `effectType`). `lowpass`/`highpass` default to `q: 0.7071` (no resonance).
* `AudioBackend`: `playVoice(busName:)` and `setBusVolume` are gone; `setVoiceVolume` and `setBulkVoiceVolumes` stop a fade running on the voice; `setVoiceMixes`'s lists are the engine's own, reused next frame (copy them to keep them).
* `AudioClip` is internal (it was exported, but only the engine could make one play).
* `AudioEngine.withBackend` is a plain public constructor (it was `@visibleForTesting`, which flagged its documented use in apps).
* Native method channel: `setEffects` (`voiceId`, `effects: [{type, params}]`) replaces `setEffect` and `clearEffects`; `loadSource` answers once the source has loaded (off the platform thread on Windows, iOS and macOS).
* iOS: the audio session is `ambient` (it was `playback`): sound mixes with other apps and follows the ring/silent switch.
* iOS and macOS share one source tree (`darwin/`, `sharedDarwinSource`), and build with CocoaPods or Swift Package Manager. iOS needs 13.0, macOS 10.15.

### Added

* `AudioEngine.openStream`, `setSfxEffects`, `debugVoiceOf` (a sound effect's voice ID).
* `AudioStream.state` and `isDisposed`; `isPlaying` turns false when it plays to its end.
* `AudioEffect` equality.
* Every public member has dartdoc (`public_member_api_docs` is on).
* A runnable example app (`example/`) for every platform, whose `integration_test/` checks the native player on a device.
* `test/library_layout_test.dart`: every file is exported or internal, one barrel per folder, no loops, the layer order.

### Changed

* `lib/src` is organised by feature: `backend/` (the contract, effects, the native and web players), `spatial/` (3-D sound), `playback/` (the engine, streams, managers), one barrel each; layers `backend`, `spatial` → `playback`.
* Streams are read as they play on every platform: XAudio2 buffers fed by a worker (Windows), `AVAudioPlayerNode.scheduleFile` (iOS, macOS), OpenAL buffer queues (Linux), MediaPlayer (Android, as before), a media element (web). A 3-minute track no longer becomes ~60 MB of PCM decoded on the UI thread.
* Effects are a real chain on every platform that has them: Windows gained reverb (XAudio2) and low-pass, high-pass and EQ (a biquad effect); Linux gained high-pass; Android's reverb is an auxiliary effect sent to (it was created on the player's session, where it is not heard) and its EQ sets the band that holds the frequency.
* The per-frame 3-D mix makes no objects: one reused batch per frame.
* Fades on Windows and Linux are stepped by one worker the player joins (they were detached threads that outlived it); a fade reaches its target exactly.
* `isVoiceActive` means "still there, playing or paused" on every platform.

### Fixed

* Web: app assets load. The URL was `assets/<key>` with `assets/assets/` cut back to `assets/`, so every `assets/…` sound fetched a 404; the URL is now Flutter's own (`ui_web.assetManager.getAssetUrl`), which also honours the asset base.
* Windows: unloading (or disposing of) a source while a voice plays it no longer frees the audio XAudio2 is reading: each voice holds its source until it is gone.
* Windows: a sound's end is reported at once (posted to the platform thread), not at the next call from Dart; finished voices no longer hold places in the voice pool.
* iOS and macOS: after an interruption or an output change the engine is started again, and a sound played while it is stopped no longer raises "player started when engine not running"; a media-services reset builds a new engine. The podspec says the package's version and licence (BSD-3-Clause; it said 1.0.0 and MIT).
* Overlapping `playMusic` calls leave only the last one playing (one could loop forever, protected from the voice pool), and a `stopMusic` while one loads stops it.
* A channel volume change reaches streams, and a fade running on music or a stream goes on to its target at the new volume instead of overwriting it, or being overwritten.
* A volume set during a fade is the one kept, on every platform.
* `dispose()` before `initialize()`, twice, or with no audio plugin no longer throws; overlapping `initialize` calls start the backend once; a fade-out still running is cancelled by `dispose`.
* Two engines (or a dispose racing a new engine): the newest has the native player and its events, and the old one's dispose no longer kills its session.
* Web: the reverb impulse is built at the context's sample rate (a 44.1 kHz impulse threw on 48 kHz machines) and once per room, not on every sound; an effect the browser refuses no longer loses the sound's ID; pause and resume keep the place when pitch or speed is not 1.
* Linux: a source disposed of while a voice plays it is freed once the voice is (it leaked).
* Windows: a sound effect longer than a second loads. Its decode went round for ever on the player's thread, so it and every load after it never answered, and `dispose` (on the platform thread, which is the Dart thread on desktop) then waited for ever for that thread: closing the app, or an `Engine.dispose`, froze. `dispose` now also stops a decode or a stream read under way at its next sample, so it returns at once whatever is loading or playing.
* A path played both as music and as a sound effect gets a source of each kind: the engine kept one source per path, so the second use played the first one's (music decoded whole, or a sound effect streamed). `unloadSource` lets go of both. Sounds of one path asked for while its source still loads share that load (each loaded a copy, and all but the last were kept until `dispose`).

### Removed

* `AudioBus`, `AudioBusGraph`, `AudioEngine.busGraph`, `AudioBackend.setBusVolume` (a second channel-volume path that every backend ignored), and the web's per-channel gain nodes.

## 1.1.0

3D audio, worked out once in Dart and the same on every platform; Linux builds; and fixes on every platform.

### 3D audio

* `AudioSpatial` says how a 3-D sound is heard: full volume within `minDistance`, silent beyond `maxDistance`, faded between by `AudioRolloff` (`inverse`, `linear`, `none`); `dopplerLevel` (pitch from how fast the sound and the listener move, at `AudioEngine.speedOfSound`); `farCutoff` (a low-pass that muffles it with distance). `AudioSpatial.mix` works out a sound's volume, pan, pitch and cutoff from a listener — public, for tools and tests.
* `playSfx(position3d:, spatial:)` places a sound from its first sample (it used to start centred and full, and move a message later). `updateSfxPosition` and `setListener3D` take effect at the next `update`, which places every 3-D sound and sends what changed in **one** platform call (`AudioBackend.setVoiceMixes`), instead of one call per sound per frame. `update({dt})` takes the frame's time for velocities; `setSfxSpatial` changes a playing sound's settings.
* The platforms' own 3-D engines are gone (X3DAudio, AVAudioEnvironmentNode, OpenAL positions, the web's PannerNode): every platform now pans at equal power, folds a stereo file to mono for a 3-D sound (not Android), and has a low-pass on 3-D sounds (not Android). Before, Windows ignored the listener and reset pitch on every move, macOS and iOS never placed a sound, Android panned by x alone, and Linux attenuated even music by where the listener stood.

### Playback

* `playSfx(channel:)` plays on any channel, with its volume (and, on the web, its bus); every sound effect used to play on `sfx`.
* Master volume is applied once, by the platform (it was applied two or three times); channel volumes once, in Dart (the web applied them twice). A sound played while muted is heard after unmute.
* A sound effect that plays to its end, or is evicted for another, is forgotten (`isSfxPlaying`); finished clips used to stay forever, and a paused one could be dropped.
* Audio from a package's assets plays: a path like `packages/<name>/sfx/jump.wav` is used as the asset key it already is, on every backend, instead of being read as `assets/packages/…`. Asset Store items ship their sounds this way.
* `setLoop` works on a sound that is playing on Windows, iOS and macOS (it was only kept for the next play): set to loop, it carries on past its end; set back, it ends after the pass that is playing.
* `cancelFadeSfx`/`cancelFadeMusic` stop a fade on every native platform; they threw `MissingPluginException` there. A new fade on a voice also stops the one already running instead of fighting it.
* A hot restart no longer crashes the app or leaves the last session's sounds playing. The native player outlives the Dart isolate, and a restarted app initializes it again without having disposed it: every platform now disposes the old session first (on Windows a second XAudio2 engine was released under live voices, crashing the next dispose; on Linux a second poller thread was `std::terminate`).
* With no audio plugin (a test, a headless run) nothing loads, plays or throws, and a sound asked for later does not try to start the backend again; a method a platform's plugin does not have is a no-op there instead of an exception in the game. `isInitialized` says whether the backend has started.
* `stopAllSfx` and the channel-volume update are one platform call each, not one per voice.

### Platforms

* Updates the minimum supported SDK version to Flutter 3.44/Dart 3.12.
* Windows: pitch and speed no longer overwrite each other (the rate is their product); pan works on a device with more than two channels; the voice's volume no longer carries the master volume too.
* macOS and iOS: sounds load — assets are looked up in `flutter_assets` through `FlutterDartProject.lookupKey(forAsset:)`, as Android and Windows already did, instead of in the app bundle's own resources, where they never are. The volume is no longer squared, a fade-in is heard, and a sound's audio nodes are let go when it ends (they were only freed by `stop`). iOS builds again: the player referred to a class from another plugin (`FlutterLocalNotificationsPlugin`).
* Android: migrates to built-in Kotlin — the plugin no longer applies the Kotlin Gradle plugin, which future Flutter versions refuse to build; it builds with AGP 9.1 and Kotlin 2.4, in apps with `android.builtInKotlin` on or off. `loadSource` answers once SoundPool has decoded the sound (a sound played straight after loading — the first play of every sound effect — was silent, "sample not READY"). Changing a voice's volume or the master volume no longer resets its pan, pitch × speed is honoured, a finished sound effect sends `voiceEnded`, fades no longer queue behind each other, and the unused media3 dependencies are gone.
* Linux builds: its public header was missing and it did not compile; it now does, and plays assets (it cut their `assets/` prefix), with HRTF off so it pans like every other platform.
* Web: clearing a voice's effects no longer silences it. Depends on `flutter_web_plugins`: an app using the package on the web without it failed to build (the generated plugin registrant imports it).

### Breaking

* `AudioBackend`: `setVoiceMixes`, `playVoice(spatial:, lowPass:)`; `setVoice3DPosition` and `setListener3D` are gone, as is `AudioClip.set3DPosition`.
* Native method channel: `play` takes `spatial` and `lowPass`; new `setVoiceMixes`, `setVolumes`, `stopMany`; `set3DPosition` and `setListener3D` are gone.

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
