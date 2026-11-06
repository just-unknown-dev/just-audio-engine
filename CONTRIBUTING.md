# Contributing to Just Audio Engine

Thank you for your interest in contributing to **just_audio_engine**! We welcome all contributions — bug fixes, new backends, documentation improvements, and more.

`just_audio_engine` is the audio of [just_game_engine](https://pub.dev/packages/just_game_engine). It plays through each platform's own player (XAudio2 on Windows, AVAudioEngine on iOS and macOS, SoundPool and MediaPlayer on Android, OpenAL Soft on Linux, the Web Audio API on the web) behind one Dart API.

---

## Table of Contents

- [Code of Conduct](#code-of-conduct)
- [Getting Started](#getting-started)
- [How to Contribute](#how-to-contribute)
  - [Reporting Bugs](#reporting-bugs)
  - [Suggesting Features](#suggesting-features)
  - [Submitting a Pull Request](#submitting-a-pull-request)
- [Development Setup](#development-setup)
- [Package Structure](#package-structure)
- [Coding Guidelines](#coding-guidelines)
- [Commit Message Convention](#commit-message-convention)
- [License](#license)

---

## Code of Conduct

This project follows our [Code of Conduct](CODE_OF_CONDUCT.md). By participating you agree to abide by its terms. Please report unacceptable behaviour to the maintainers.

---

## Getting Started

1. **Fork** the repository on GitHub.
2. **Clone** your fork locally:
   ```bash
   git clone https://github.com/just-unknown-dev/just-audio-engine.git
   cd just-audio-engine
   ```
3. **Install dependencies:**
   ```bash
   flutter pub get
   ```
4. **Run the tests** to make sure everything is green before you start:
   ```bash
   flutter test
   ```

---

## How to Contribute

### Reporting Bugs

Before opening an issue please:
- Search [existing issues](../../issues) to avoid duplicates.
- Confirm the bug is reproducible on the latest version.
- Note which platform(s) are affected (Android, iOS, macOS, Windows, Linux, Web).

When opening a bug report, include:
- A clear, descriptive title.
- Steps to reproduce the problem.
- Expected vs. actual behaviour.
- Platform and Flutter/Dart SDK versions (`flutter --version`).
- A minimal code sample or link to a reproduction repo if possible.

### Suggesting Features

- Open a [GitHub Discussion](../../discussions) or issue labelled **`enhancement`**.
- Describe the problem your feature solves and how you'd like it to behave.
- Check that the feature aligns with `just_audio_engine`'s scope — audio playback, mixing, DSP effects, and 3D spatial audio for Flutter games.
- If the feature requires a new native backend method, note which platforms need changes.

### Submitting a Pull Request

1. Create a topic branch from `main`:
   ```bash
   git checkout -b feat/my-new-feature
   ```
2. Make your changes, following the [Coding Guidelines](#coding-guidelines).
3. Add or update tests for any changed behaviour.
4. Ensure all tests pass and analysis is clean:
   ```bash
   flutter test
   flutter analyze
   ```
5. Commit with a [conventional commit message](#commit-message-convention).
6. Push to your fork and open a Pull Request against `main`.
7. Fill in the PR template — describe what changed and why, and list any platforms that need verification.
8. Address any review feedback promptly.

> **Small PRs are easier to review.** If your change touches a native backend, consider opening an issue first to discuss the approach.

---

## Development Setup

| Tool | Minimum version |
|------|-----------------|
| Flutter | 3.44.0 |
| Dart SDK | 3.12.0 |

```bash
# Unit tests (the VM), and the layout guard (test/library_layout_test.dart)
flutter test

# The web backend's tests, in a browser
flutter test --platform chrome test/backend/web/

# Lint
flutter analyze

# The native player on a device: the example app's integration tests
cd example
flutter test integration_test -d windows   # or macos, linux, an iPhone, a phone
```

A change to a native player is built on every platform by CI (`.github/workflows/build.yml`), which builds the example app; run the integration tests on the platforms it touches.

---

## Package Structure

```
lib/
  just_audio_engine.dart       # the public library: exports the three barrels
  src/
    backend/                   # layer 1: the platform contract
      backend.dart             #   barrel
      audio_backend.dart       #   AudioBackend
      audio_backend_factory.dart  # createAudioBackend
      audio_effect.dart        #   AudioEffect, AudioEffectType
      audio_asset_key.dart     #   (internal) path → asset key
      native_audio_backend.dart   # (internal) the method-channel bridge
      web/                     #   (internal) the Web Audio backend and its helpers
    spatial/                   # layer 1: 3-D sound, worked out in Dart
      spatial.dart             #   barrel
      audio_3d_position.dart, audio_3d_listener.dart,
      audio_3d_settings.dart, audio_3d_mix.dart
      audio_3d_mix_values.dart, audio_3d_voice.dart  # (internal)
    playback/                  # layer 2: what a game plays
      playback.dart            #   barrel
      audio_engine.dart, audio_channel.dart, audio_state.dart,
      audio_stream.dart, music_manager.dart, sound_effect_manager.dart
      audio_clip.dart, clip_host.dart, voice_pool.dart  # (internal)
android/                       # SoundPool + MediaPlayer (Kotlin)
darwin/                        # AVAudioEngine, one source for iOS and macOS (Swift; CocoaPods and SwiftPM)
linux/                         # OpenAL Soft + libsndfile (C++)
windows/                       # XAudio2 + Media Foundation (C++)
example/                       # a runnable app, and integration tests of the native players
```

A feature imports only its own layer or the one below; `backend/` and `spatial/` do not import each other. An internal file's declarations are `@internal`. `test/library_layout_test.dart` checks all of this. Tests mirror `lib/src/` (`test/backend/`, `test/spatial/`, `test/playback/`), with one fake backend in `test/support/`.

All platform-specific code lives inside `backend/` and the native folders. The rest of `lib/src/` is pure Dart and must remain platform-independent.

---

## Coding Guidelines

- Follow the official [Dart style guide](https://dart.dev/guides/language/effective-dart/style).
- All public APIs must have **doc comments** (`///`).
- Prefer `const` constructors wherever possible.
- Do not introduce new dependencies without prior discussion in an issue.
- `AudioBackend` is the only seam between platform code and Dart — do not call platform channels or FFI outside of `backend/`.
- A new `AudioEffectType` needs its `AudioEffect` factory, handling in every backend that can do it, and a row in the support table (the `AudioEffectType` dartdoc and the README).
- A native method is added to every platform's player, or answered as not implemented (the Dart side then does nothing).
- Match the existing file and folder structure under `lib/src/`.

---

## Commit Message Convention

We use [Conventional Commits](https://www.conventionalcommits.org/):

```
<type>(<scope>): <short summary>
```

| Type | When to use |
|------|-------------|
| `feat` | New feature |
| `fix` | Bug fix |
| `docs` | Documentation only |
| `refactor` | Code change that neither fixes a bug nor adds a feature |
| `test` | Adding or updating tests |
| `chore` | Build process, tooling, dependencies |

**Examples:**
```
feat(just_audio_engine): add a delay AudioEffect type
fix(just_audio_engine): guard against null voiceId in AudioStream.pause
docs(just_audio_engine): document the effects support table
test(just_audio_engine): cover AudioEngine.pauseSfx/resumeSfx
```

---

## License

By contributing to Just Audio Engine you agree that your contributions will be licensed under the [BSD-3-Clause License](LICENSE).
