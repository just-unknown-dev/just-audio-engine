import 'dart:typed_data';

import 'audio_effect.dart';

/// An [AudioBackend] that knows how much memory its sources hold.
abstract interface class AudioSourceSizes {
  /// Bytes the source [sourceId] holds decoded; null when not known.
  int? bytesOf(String sourceId);
}

/// What every platform's player does for `AudioEngine`: load sources, play
/// voices of them, and change those voices.
///
/// All async methods return quietly (no exception thrown) when the backend
/// is not initialized or when an unknown ID is passed.
///
/// Volumes here are a voice's own: the global volume ([setGlobalVolume]) is
/// applied once, by the backend, on top of them. Channel volumes and 3-D
/// sound are worked out by `AudioEngine`, which places a voice with
/// [setVoiceMixes]; a backend knows nothing of channels, positions or a
/// listener.
///
/// Implement it to play through something else, or to test without sound,
/// and pass it to `AudioEngine.withBackend`.
abstract interface class AudioBackend {
  /// Values per voice in a [setVoiceMixes] batch: gain, pan, pitch, low-pass.
  static const int mixStride = 4;

  // ── Lifecycle ─────────────────────────────────────────────────────────────

  /// Starts the platform's player. Returns `true` on success.
  Future<bool> initialize();

  /// Stops every voice and releases all native resources.
  Future<void> dispose();

  // ── Source management ─────────────────────────────────────────────────────

  /// Loads [path], an asset key (`assets/…`, `packages/<name>/…`), and
  /// returns an opaque source ID, or null when it cannot be loaded.
  ///
  /// With [stream], the source is read from its file as each voice plays
  /// it, rather than decoded into memory first. Without, it is decoded
  /// whole (off the platform thread on Windows, iOS and macOS).
  Future<String?> loadSource(String path, {bool stream = false});

  /// Releases a source. Voices already playing it play on to their end.
  Future<void> disposeSource(String sourceId);

  // ── Voice control ─────────────────────────────────────────────────────────

  /// Starts playing [sourceId] and returns an opaque voice ID, or null.
  ///
  /// A [spatial] voice is placed by [setVoiceMixes]: a stereo source is
  /// folded to mono first, so it pans as a point, and it can be muffled: it
  /// starts with [lowPass] as its low-pass cutoff in Hz (0 = open).
  Future<String?> playVoice(
    String sourceId, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    bool spatial = false,
    double lowPass = 0,
  });

  /// Stops and frees the voice now. A stopped voice sends no ended event.
  Future<void> stopVoice(String voiceId);

  /// Suspends the voice, keeping its place.
  Future<void> pauseVoice(String voiceId);

  /// Resumes a paused voice from where it was suspended.
  Future<void> resumeVoice(String voiceId);

  /// Sets the voice's gain, 0..1. A fade running on the voice stops: the
  /// volume set here is the one it keeps.
  Future<void> setVoiceVolume(String voiceId, double volume);

  /// Makes a playing voice loop, or play its current pass to the end.
  Future<void> setVoiceLoop(String voiceId, {required bool loop});

  /// Stereo pan: -1.0 = full left, 0 = centre, 1.0 = full right.
  ///
  /// A mono (or spatial) voice pans at equal power (0.707 to each side at
  /// the centre); a stereo one is balanced (passed through at the centre).
  Future<void> setVoicePan(String voiceId, double pan);

  /// Pitch multiplier: 1.0 = original, 2.0 = one octave up.
  Future<void> setVoicePitch(String voiceId, double pitch);

  /// Playback speed multiplier; the voice plays at pitch × speed.
  Future<void> setVoiceSpeed(String voiceId, double speed);

  /// Whether a voice is still there: playing or paused, not stopped or
  /// played to its end.
  Future<bool> isVoiceActive(String voiceId);

  /// Marks the voice as one to keep when voices run out (music).
  Future<void> setVoiceProtected(String voiceId, {required bool protect});

  /// Fades the voice's gain from where it is to [target] over [duration].
  /// A fade already running on the voice stops where it is.
  Future<void> fadeVoiceVolume(
    String voiceId,
    double target,
    Duration duration,
  );

  /// Stops a fade running on the voice, at the volume it has reached.
  Future<void> cancelFade(String voiceId);

  // ── Bulk operations ───────────────────────────────────────────────────────

  /// Stops several voices in one call.
  Future<void> stopVoices(List<String> voiceIds);

  /// Sets several voices' gains in one call, each as [setVoiceVolume] does.
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes);

  /// Places spatial voices, all in one call: for each of [voiceIds], in
  /// order, [mixes] holds [mixStride] values: the voice's gain (as
  /// [setVoiceVolume] sets it, stopping any fade), pan (−1..1), pitch (as
  /// [setVoicePitch] sets it) and low-pass cutoff in Hz (0 = open). Voices
  /// that have gone are skipped; values past the last voice are not read.
  ///
  /// Both lists are the engine's own, used again next frame: a backend
  /// that keeps them past the call copies them.
  Future<void> setVoiceMixes(List<String> voiceIds, Float64List mixes);

  // ── Global ────────────────────────────────────────────────────────────────

  /// Sets the master gain applied to all voices.
  Future<void> setGlobalVolume(double volume);

  // ── Effects ───────────────────────────────────────────────────────────────

  /// Sets the voice's [effects], in order, in place of the ones it had; an
  /// empty list takes them all off. An effect the platform cannot do is
  /// skipped (see [AudioEffectType]).
  Future<void> setVoiceEffects(String voiceId, List<AudioEffect> effects);

  // ── Events ────────────────────────────────────────────────────────────────

  /// A broadcast stream of the voice IDs of voices that played to their
  /// end. A voice that was stopped is not on it.
  Stream<String> get voiceEndedStream;
}
