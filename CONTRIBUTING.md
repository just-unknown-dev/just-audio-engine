# Contributing to Just Audio Engine

Thank you for your interest in contributing to **just_audio_engine**! We welcome all contributions — bug fixes, new backends, documentation improvements, and more.

`just_audio_engine` is the high-performance audio pipeline for [just_game_engine](https://pub.dev/packages/just_game_engine). It provides platform-native backends (AVAudioEngine on iOS/macOS, XAudio2 on Windows, OpenAL on Linux/Android, Web Audio API on web) behind a single Dart façade.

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

| Tool | Minimum version | Recommended version |
|------|-----------------| --------------------|
| Flutter | 3.0.0 | 3.41.1 |
| Dart SDK | 3.11.0 | 3.11.0 |

```bash
# From packages/just_audio_engine — run unit tests
flutter test

# Lint
flutter analyze

# Run the companion admin app (workspace root) to exercise the package end-to-end
cd ../..
flutter run
```

---

## Package Structure

```
packages/just_audio_engine/
  lib/src/
    audio_engine.dart        # Central façade — AudioEngine
    audio_clip.dart          # Tracked playback handle
    audio_stream.dart        # Chunked streaming playback
    audio_bus.dart           # AudioBusGraph & channel routing
    audio_effect.dart        # DSP effect parameter bags
    audio_3d.dart            # Spatial audio types (position, listener)
    voice_pool.dart          # VoicePool — bounded handle tracking
    music_manager.dart       # MusicManager convenience wrapper
    sound_effect_manager.dart# SoundEffectManager convenience wrapper
    enums.dart               # AudioChannel, AudioState, AudioEffectType
    backend/
      audio_backend.dart     # AudioBackend abstract interface
      audio_backend_factory.dart  # Platform-selecting factory
      stub/                  # No-op stub (tests / unsupported platforms)
      web/                   # Web Audio API backend
      native/                # Native backend (FFI / platform channels)
```

All platform-specific code lives inside `backend/`. The rest of `lib/src/` is pure Dart and must remain platform-independent.

---

## Coding Guidelines

- Follow the official [Dart style guide](https://dart.dev/guides/language/effective-dart/style).
- All public APIs must have **doc comments** (`///`).
- Prefer `const` constructors wherever possible.
- Do not introduce new dependencies without prior discussion in an issue.
- `AudioBackend` is the only seam between platform code and Dart — do not call platform channels or FFI outside of `backend/`.
- New `AudioEffectType` values require a corresponding entry in `AudioEffect` static factory methods and backend handling.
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
feat(just_audio_engine): add chorus AudioEffect type
fix(just_audio_engine): guard against null voiceId in AudioStream.pause
docs(just_audio_engine): document AudioBusGraph routing
test(just_audio_engine): cover AudioEngine.pauseSfx/resumeSfx
```

---

## License

By contributing to Just Audio Engine you agree that your contributions will be licensed under the [BSD-3-Clause License](LICENSE).
