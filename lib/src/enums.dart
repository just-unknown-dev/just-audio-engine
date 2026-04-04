/// Audio channel identifiers — used to route clips to named mixer buses.
enum AudioChannel { master, music, sfx, voice, ambient }

/// Playback lifecycle state of an [AudioClip].
enum AudioState { stopped, playing, paused }

/// DSP effect types that can be applied per-voice or per-bus.
enum AudioEffectType {
  reverb,
  lowpass,
  highpass,
  bandpass,
  eq,
  distortion,
  chorus,
  delay,
}
