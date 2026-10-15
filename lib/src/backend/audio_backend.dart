import 'dart:typed_data';

import '../audio_effect.dart';

/// Abstract contract every platform backend must implement.
///
/// All async methods return quietly (no exception thrown) when the backend
/// is not initialized or when an invalid ID is passed.
///
/// Volumes here are a voice's own: the global volume ([setGlobalVolume]) is
/// applied once, by the backend, on top of them. 3-D audio is worked out by
/// `AudioEngine`, which places a voice with [setVoiceMixes]; a backend knows
/// nothing of positions or a listener.
abstract interface class AudioBackend {
  /// Values per voice in a [setVoiceMixes] batch: gain, pan, pitch, low-pass.
  static const int mixStride = 4;

  // ── Lifecycle ─────────────────────────────────────────────────────────────

  /// Initializes the native audio engine. Returns [true] on success.
  Future<bool> initialize();

  /// Releases all native resources.
  Future<void> dispose();

  // ── Source management ─────────────────────────────────────────────────────

  /// Loads [path] (asset or file) and returns an opaque [sourceId].
  /// Set [stream] = true for large files to avoid buffering the whole file.
  Future<String?> loadSource(String path, {bool stream = false});

  /// Releases memory for a previously loaded source.
  Future<void> disposeSource(String sourceId);

  // ── Voice control ─────────────────────────────────────────────────────────

  /// Starts playback of [sourceId] and returns an opaque [voiceId].
  ///
  /// [busName] routes the voice to the named mixer bus (e.g. 'sfx', 'music')
  /// on the web; native platforms have no buses.
  ///
  /// A [spatial] voice is placed by [setVoiceMixes]: a stereo source is
  /// folded to mono first, so it pans as a point, and it can be muffled — it
  /// starts with [lowPass] as its low-pass cutoff in Hz (0 = open).
  Future<String?> playVoice(
    String sourceId, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    String busName = 'sfx',
    bool spatial = false,
    double lowPass = 0,
  });

  /// Stops and frees the voice immediately.
  Future<void> stopVoice(String voiceId);

  /// Suspends the voice, preserving playback position.
  Future<void> pauseVoice(String voiceId);

  /// Resumes a paused voice from where it was suspended.
  Future<void> resumeVoice(String voiceId);

  /// Sets instantaneous gain [0..1] on a voice.
  Future<void> setVoiceVolume(String voiceId, double volume);

  /// Enables or disables looping on an already-playing voice.
  Future<void> setVoiceLoop(String voiceId, {required bool loop});

  /// Stereo pan: -1.0 = full left, 0 = centre, 1.0 = full right.
  ///
  /// A mono (or spatial) voice pans at equal power — 0.707 to each side at
  /// the centre; a stereo one is balanced — passed through at the centre.
  Future<void> setVoicePan(String voiceId, double pan);

  /// Pitch multiplier: 1.0 = original, 2.0 = one octave up.
  Future<void> setVoicePitch(String voiceId, double pitch);

  /// Playback speed multiplier (also affects pitch unless pitch is locked).
  Future<void> setVoiceSpeed(String voiceId, double speed);

  /// Returns whether a voice is currently active (not stopped/ended).
  Future<bool> isVoiceActive(String voiceId);

  /// Protects the voice from being evicted when the voice limit is hit.
  Future<void> setVoiceProtected(String voiceId, {required bool protect});

  /// Linearly fades the voice gain to [target] over [duration].
  Future<void> fadeVoiceVolume(
    String voiceId,
    double target,
    Duration duration,
  );

  /// Cancels any scheduled gain ramp on the voice and snaps to current volume.
  Future<void> cancelFade(String voiceId);

  // ── Bulk operations ───────────────────────────────────────────────────────

  /// Stops multiple voices in a single batch — reduces platform-channel
  /// round-trips compared to calling [stopVoice] N times serially.
  Future<void> stopVoices(List<String> voiceIds);

  /// Sets the gain for multiple voices in one batch call.
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes);

  /// Places spatial voices, all in one call: for each of [voiceIds], in
  /// order, [mixes] holds [mixStride] values — the voice's gain (as
  /// [setVoiceVolume] sets it, stopping any fade), pan (−1..1), pitch (as
  /// [setVoicePitch] sets it) and low-pass cutoff in Hz (0 = open). Voices
  /// that have gone are skipped.
  Future<void> setVoiceMixes(List<String> voiceIds, Float64List mixes);

  // ── Global & bus ──────────────────────────────────────────────────────────

  /// Sets the master gain applied to all voices.
  Future<void> setGlobalVolume(double volume);

  /// Told a named channel bus's volume (e.g. 'sfx', 'music', 'ambient').
  ///
  /// `AudioEngine` applies channel volumes to every voice itself, the same
  /// on every platform, so a backend must not apply this again.
  Future<void> setBusVolume(String name, double volume);

  // ── DSP effects ───────────────────────────────────────────────────────────

  /// Applies (or replaces) a single [AudioEffect] on a voice.
  Future<void> setVoiceEffect(String voiceId, AudioEffect effect);

  /// Removes all effects from a voice.
  Future<void> clearVoiceEffects(String voiceId);

  // ── Event stream ─────────────────────────────────────────────────────────

  /// A broadcast stream that emits a [voiceId] whenever a non-looping voice
  /// reaches the end of its audio data naturally.
  Stream<String> get voiceEndedStream;
}
