import 'dart:async';

import 'package:flutter/foundation.dart';

import 'backend/audio_backend.dart';
import 'enums.dart';
import 'audio_effect.dart';

/// A single audio asset that can be loaded, played, paused, and stopped.
///
/// Drop-in compatible with the original `flutter_soloud`-backed `AudioClip`.
/// Internal state uses opaque string IDs rather than platform types.
class AudioClip {
  final String id;
  final String path;
  final AudioChannel channel;

  double volume;

  /// The user-supplied volume before channel/master scaling.
  /// Used by [AudioEngine._flushVolumes] to correctly recompute effective
  /// volume when channel or master volume changes after the clip was created.
  double rawVolume;

  bool loop;
  AudioState state;

  String? _sourceId;
  String? _voiceId;

  AudioBackend? _backend;

  /// Returns the active voice ID (used by AudioEngine internals).
  String? get activeVoiceId => _voiceId;

  /// Injects pre-resolved backend IDs from AudioEngine after a shared load.
  void injectIds(String? sourceId, String? voiceId) {
    _sourceId = sourceId;
    _voiceId = voiceId;
  }

  /// Told by [AudioEngine] that the voice played to its end (or was taken
  /// for another): the clip is stopped, and holds no voice.
  void markEnded() {
    _voiceId = null;
    state = AudioState.stopped;
  }

  AudioClip({
    required this.id,
    required this.path,
    required this.channel,
    this.volume = 1.0,
    double? rawVolume,
    this.loop = false,
    this.state = AudioState.stopped,
  }) : rawVolume = rawVolume ?? volume;

  /// Attaches a backend. Called by [AudioEngine] before the first [play].
  void attachBackend(AudioBackend backend) {
    _backend = backend;
  }

  // ── Playback ──────────────────────────────────────────────────────────────

  Future<void> play() async {
    assert(
      _backend != null,
      'AudioClip($id): attachBackend() must be called before play(). '
      'This clip must be created via AudioEngine, not standalone.',
    );
    final backend = _backend!;

    _sourceId ??= await backend.loadSource(path);
    if (_sourceId == null) {
      debugPrint('AudioClip($id): failed to load source "$path"');
      return;
    }

    _voiceId = await backend.playVoice(_sourceId!, volume: volume, loop: loop);
    if (_voiceId != null) state = AudioState.playing;
  }

  Future<void> pause() async {
    if (_voiceId == null) return;
    await _backend?.pauseVoice(_voiceId!);
    state = AudioState.paused;
  }

  Future<void> resume() async {
    if (_voiceId == null) return;
    await _backend?.resumeVoice(_voiceId!);
    state = AudioState.playing;
  }

  Future<void> stop() async {
    if (_voiceId != null) {
      await _backend?.stopVoice(_voiceId!);
      _voiceId = null;
    }
    state = AudioState.stopped;
  }

  // ── Properties ────────────────────────────────────────────────────────────

  Future<void> setVolume(double vol) async {
    volume = vol.clamp(0.0, 1.0);
    if (_voiceId != null) {
      await _backend?.setVoiceVolume(_voiceId!, volume);
    }
  }

  Future<void> setLoop(bool shouldLoop) async {
    loop = shouldLoop;
    if (_voiceId != null) {
      await _backend?.setVoiceLoop(_voiceId!, loop: shouldLoop);
    }
  }

  Future<void> setPan(double pan) async {
    if (_voiceId != null) {
      await _backend?.setVoicePan(_voiceId!, pan.clamp(-1.0, 1.0));
    }
  }

  Future<void> setPitch(double pitch) async {
    if (_voiceId != null) {
      await _backend?.setVoicePitch(_voiceId!, pitch.clamp(0.01, 8.0));
    }
  }

  Future<void> setSpeed(double speed) async {
    if (_voiceId != null) {
      await _backend?.setVoiceSpeed(_voiceId!, speed.clamp(0.01, 8.0));
    }
  }

  Future<void> applyEffect(AudioEffect effect) async {
    if (_voiceId != null) {
      await _backend?.setVoiceEffect(_voiceId!, effect);
    }
  }

  Future<void> clearEffects() async {
    if (_voiceId != null) {
      await _backend?.clearVoiceEffects(_voiceId!);
    }
  }

  /// Returns [true] when the underlying voice is still active.
  Future<bool> get isPlayingAsync async {
    if (_voiceId == null) return false;
    return await _backend?.isVoiceActive(_voiceId!) ?? false;
  }

  /// Synchronous best-effort check — true if a voice is registered.
  bool get isPlaying => _voiceId != null && state == AudioState.playing;

  // ── Lifecycle ─────────────────────────────────────────────────────────────

  Future<void> dispose() async {
    await stop();
    if (_sourceId != null) {
      await _backend?.disposeSource(_sourceId!);
      _sourceId = null;
    }
  }
}
