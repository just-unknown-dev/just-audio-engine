import 'enums.dart';

/// Parameter bag for a single DSP effect.
///
/// [params] interpretation per [type]:
/// - [AudioEffectType.reverb]    → `roomSize` (0–1), `damping` (0–1), `wetLevel` (0–1)
/// - [AudioEffectType.lowpass]   → `frequency` (Hz), `q` (resonance, default 1.0)
/// - [AudioEffectType.highpass]  → `frequency` (Hz), `q`
/// - [AudioEffectType.bandpass]  → `frequency` (Hz), `q`
/// - [AudioEffectType.eq]        → `frequency` (Hz), `gain` (dB), `q`
/// - [AudioEffectType.distortion]→ `drive` (0–1), `outputGain` (0–1)
/// - [AudioEffectType.chorus]    → `rate` (Hz), `depth` (0–1), `mix` (0–1)
/// - [AudioEffectType.delay]     → `delayMs`, `feedback` (0–1), `mix` (0–1)
class AudioEffect {
  final AudioEffectType type;
  final Map<String, double> params;

  const AudioEffect(this.type, {this.params = const {}});

  static AudioEffect reverb({
    double roomSize = 0.5,
    double damping = 0.5,
    double wetLevel = 0.33,
  }) => AudioEffect(
    AudioEffectType.reverb,
    params: {'roomSize': roomSize, 'damping': damping, 'wetLevel': wetLevel},
  );

  static AudioEffect lowpass({double frequency = 800, double q = 1.0}) =>
      AudioEffect(
        AudioEffectType.lowpass,
        params: {'frequency': frequency, 'q': q},
      );

  static AudioEffect highpass({double frequency = 200, double q = 1.0}) =>
      AudioEffect(
        AudioEffectType.highpass,
        params: {'frequency': frequency, 'q': q},
      );

  static AudioEffect eq({
    double frequency = 1000,
    double gain = 0,
    double q = 1.0,
  }) => AudioEffect(
    AudioEffectType.eq,
    params: {'frequency': frequency, 'gain': gain, 'q': q},
  );

  static AudioEffect delay({
    double delayMs = 250,
    double feedback = 0.3,
    double mix = 0.3,
  }) => AudioEffect(
    AudioEffectType.delay,
    params: {'delayMs': delayMs, 'feedback': feedback, 'mix': mix},
  );

  Map<String, dynamic> toMap() => {'effectType': type.name, 'params': params};
}
