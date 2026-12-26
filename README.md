# Just Audio Engine

Game audio for Flutter, and the audio of [just_game_engine](https://pub.dev/packages/just_game_engine).

`just_audio_engine` is one Dart API over each platform's own player: XAudio2 on Windows, AVAudioEngine on iOS and macOS, SoundPool and MediaPlayer on Android, OpenAL Soft on Linux, and the Web Audio API on the web. 3-D sound is worked out in Dart, so a game sounds the same on every one of them.

---

## Features

- **Music**: fade in and out, loop, and a new track fades the old one out. Overlapping calls are safe: the last one wins.
- **Sound effects**: one-shot or looping; each returns an ID for its volume, pause, resume, stop and effects.
- **Channels**: five (`master`, `music`, `sfx`, `voice`, `ambient`), each with its own volume. A channel change reaches every sound playing on it, music, streams and fades included.
- **Streams**: `AudioStream` reads a long file (music, ambience) as it plays, instead of decoding all of it into memory.
- **3-D sound**: placed in the world and heard from a listener. Volume falls with distance (`Audio3DSettings`: inverse, linear or no rolloff), the pan follows direction, doppler comes from motion, and far sounds are muffled. Every frame's changes go to the platform in one call.
- **Effects**: a chain of reverb, low-pass, high-pass and EQ per sound (see [Effects](#effects) for what each platform does).
- **Voice limit**: 64 voices; past that the oldest sound effect makes room. Music and streams are never the ones taken.

---

## Getting started

```yaml
dependencies:
  just_audio_engine: ^2.2.0
```

```dart
final audio = AudioEngine();
await audio.initialize(); // or let the first sound start it

// Once a frame, from the game loop: channel volumes and 3-D placement.
audio.update(dt: dt);

// When done:
await audio.dispose();
```

Asset paths are asset keys: `assets/audio/hit.wav`, or `packages/<name>/…` for a package's sound. A bare path (`audio/hit.wav`) is taken to be under `assets/`. List the files under `flutter: assets:` in `pubspec.yaml`.

Inside `just_game_engine`, the engine makes and drives it: `engine.audio` is the `AudioEngine`, `engine.music` a `MusicManager`, `engine.sfx` a `SoundEffectManager`.

One `AudioEngine` plays at a time: the native player is one per process. An engine initialized while another plays takes the player over, and the other goes silent.

---

## Usage

### Music

```dart
await audio.playMusic(
  'assets/audio/bgm.mp3',
  fadeIn: true,
  fadeDuration: const Duration(seconds: 2),
); // loops by default

await audio.pauseMusic();
await audio.resumeMusic();
await audio.stopMusic(fadeOut: true);
```

### Sound effects

```dart
final id = await audio.playSfx(
  'assets/audio/hit.wav',
  volume: 0.8,
  pan: -0.5,
  pitch: 1.2,
);
if (id != null) {
  await audio.setSfxVolume(id, 0.5);
  await audio.pauseSfx(id);
  await audio.resumeSfx(id);
  await audio.stopSfx(id);
}
await audio.stopAllSfx();
```

`isSfxPlaying(id)` is true until the sound is stopped or plays to its end.

A path's source loads the first time it plays and is kept: decoded for a sound effect, streamed for music, so a path played both ways has one of each. `preload([...])` loads sound effects ahead of their first play (on a loading screen, say); `unloadSource(path)` lets go of both kinds when a path is no longer needed.

`sources` lists what is loaded now: each one's size in memory (`bytes`, null on iOS, macOS and Linux, which do not say), whether it plays, and how long ago it was asked for. `unloadUnused()` lets go of decoded sounds that nothing plays and nobody asked for in the last 30 seconds, those unused longest first; the next sound of one loads it again:

```dart
audio.unloadUnused(); // all of them
audio.unloadUnused(bytes: 8 << 20); // until about 8 MB are free
```

Where sizes are not known, `bytes` cannot be counted, so all the unused ones go.

### Channels and mute

```dart
audio.setMasterVolume(1.0);
audio.setChannelVolume(AudioChannel.music, 0.7);
audio.setChannelVolume(AudioChannel.ambient, 0.5);

audio.mute();
audio.unmute();
audio.toggleMute();
```

A sound's own volume is scaled by its channel's; the master volume is applied once, over everything, by the platform.

### Streams

```dart
final rain = await audio.openStream(
  'assets/audio/rain.ogg',
  channel: AudioChannel.ambient,
);
if (rain != null) {
  await rain.play(volume: 0.8); // loops by default
  await rain.fade(0.2, const Duration(seconds: 2));
  await rain.pause();
  await rain.resume();
  await rain.dispose(); // stops it and lets its file go
}
```

`rain.isPlaying` turns false when a non-looping stream plays to its end. `state` is `playing`, `paused` or `stopped`.

### Effects

```dart
final id = await audio.playSfx(
  'assets/audio/hit.wav',
  effects: [
    AudioEffect.reverb(roomSize: 0.8, damping: 0.5, wetLevel: 0.4),
    AudioEffect.lowpass(frequency: 800),
    AudioEffect.eq(frequency: 1000, gain: 3, q: 1),
  ],
);
if (id != null) {
  await audio.setSfxEffects(id, [AudioEffect.highpass(frequency: 300)]);
}
```

Effects apply in the order given. A list replaces the sound's effects, and an empty one takes them off. What each platform does:

| Effect     | Windows | iOS, macOS | Android      | Linux | Web |
|------------|---------|------------|--------------|-------|-----|
| `reverb`   | yes     | yes        | streams only | yes   | yes |
| `lowpass`  | yes     | yes        | no           | yes   | yes |
| `highpass` | yes     | yes        | no           | yes   | yes |
| `eq`       | yes     | yes        | streams only | no    | yes |

An effect a platform cannot do is skipped; the sound plays on. On Android, sound effects play on SoundPool, which has no effects. Streams play on MediaPlayer, which takes a reverb and an equaliser band. The reverb is an auxiliary effect on the output mix, and some devices allow it only when the app holds `android.permission.MODIFY_AUDIO_SETTINGS`. On iOS and macOS, low-pass and high-pass have a fixed (Butterworth) resonance, and `q` is not used.

### 3-D sound

A sound played with a `position3D` is heard from the listener. Its volume comes from how far away it is, its pan from which side it is on, its pitch from how fast it and the listener move (doppler), and how muffled it is from its distance. `Audio3DSettings` sets these:

```dart
final hum = await audio.playSfx(
  'assets/audio/hum.wav',
  loop: true,
  position3D: const Audio3DPosition(4, 1, -2),
  settings3D: const Audio3DSettings(
    minDistance: 1,    // full volume within 1 unit
    maxDistance: 20,   // silent beyond 20
    rolloff: Audio3DRolloff.inverse, // or linear, or none
    dopplerLevel: 1,   // 0 = no doppler; 1 = real-world, for metres
    farCutoff: 1500,   // muffled down to 1.5 kHz at maxDistance; 0 = never
  ),
);

// Each frame: where the listener is and which way it faces…
audio.setListener3D(Audio3DListener(
  position: Audio3DPosition(player.x, player.y, player.z),
  forward: const Audio3DPosition(0, 0, -1),
  up: const Audio3DPosition(0, 1, 0),
));
// …where the sound has moved to…
audio.updateSfxPosition(hum!, Audio3DPosition(x, y, z));
// …and the update that places every 3-D sound, in one call to the platform.
audio.update(dt: dt);
```

The world is taken to be right-handed (the listener's right is `forward × up`); OpenGL's axes and just_game_engine's (+Z forward, −Y up) both are. Distances are in the world's units. `AudioEngine.speedOfSound` (343, for metres) sets the doppler's scale. `Audio3DSettings.mix` works out what a sound sounds like from a listener, for tools and tests.

Every platform is given the same volume, pan, pitch and cutoff. Panning is equal-power (−3 dB at the centre for a mono sound), and a stereo file is folded to mono before it is panned. Android has no per-voice filter, so far sounds are not muffled there, and it cannot fold a stereo file: use mono files for 3-D sounds.

---

## Platforms

| Platform | Player | Streams | Formats |
|----------|--------|---------|---------|
| Windows | XAudio2; Media Foundation decodes | read as they play | WAV, MP3, AAC/M4A, FLAC |
| iOS, macOS | AVAudioEngine | read as they play | WAV, AIFF, CAF, MP3, AAC/M4A, FLAC |
| Android | SoundPool (sound effects), MediaPlayer (streams) | read as they play | WAV, MP3, AAC, OGG, FLAC |
| Linux | OpenAL Soft; libsndfile decodes | read as they play | WAV, AIFF, FLAC, OGG, Opus; MP3 with libsndfile 1.1 or later; no AAC |
| Web | Web Audio API | a media element reads them | what the browser decodes |

WAV plays everywhere, and MP3 everywhere but Linux with an older libsndfile. A source that is not streamed is decoded whole when it loads. Windows, iOS and macOS decode it off the platform thread, so a load does not stall a frame.

**Linux** needs OpenAL Soft and libsndfile: `sudo apt install libopenal-dev libsndfile1-dev` to build, and `libopenal1 libsndfile1` to run.

**iOS** plays in the `ambient` audio-session category: it mixes with other apps' audio and is quiet when the ring/silent switch is set to silent. After an interruption (a call, Siri, an alarm) or an output change (headphones, Bluetooth), the player starts again by itself; macOS does the same when the output device changes.

---

## Layout

`lib/just_audio_engine.dart` exports three features from `lib/src/`, one barrel each:

| Folder | What it holds |
|--------|---------------|
| `backend/` | The platform contract (`AudioBackend`), its value types (`AudioEffect`) and the factory; the native and web players behind it (internal). |
| `spatial/` | 3-D sound worked out in Dart: positions, the listener, `Audio3DSettings` and the mix. |
| `playback/` | What a game plays: `AudioEngine`, channels, `AudioStream`, `MusicManager`, `SoundEffectManager`. |

Layers, bottom to top: `backend` and `spatial` (neither imports the other), then `playback`. `test/library_layout_test.dart` checks the layout, the barrels and the layers.

The example app (`example/`) plays every kind of sound, and its `integration_test/` checks the native player on a device: `flutter test integration_test -d <device>`.

---

## Additional information

- **Source**: [github.com/just-unknown-dev/just-audio-engine](https://github.com/just-unknown-dev/just-audio-engine)
- **Issues**: file bugs and feature requests on the [GitHub issue tracker](https://github.com/just-unknown-dev/just-audio-engine/issues)
- **Contributing**: see [CONTRIBUTING.md](CONTRIBUTING.md)
- **Code of Conduct**: see [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
