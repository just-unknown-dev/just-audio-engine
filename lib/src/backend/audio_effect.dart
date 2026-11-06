import 'package:flutter/foundation.dart' show mapEquals;

/// The effects a voice can have, applied in the order given.
///
/// What each platform does with them:
///
/// | Effect     | Windows | iOS, macOS | Android      | Linux | Web |
/// |------------|---------|------------|--------------|-------|-----|
/// | `reverb`   | yes     | yes        | streams only | yes   | yes |
/// | `lowpass`  | yes     | yes        | no           | yes   | yes |
/// | `highpass` | yes     | yes        | no           | yes   | yes |
/// | `eq`       | yes     | yes        | streams only | no    | yes |
///
/// Android plays sound effects with SoundPool, which has no effects at all;
/// its streams (music) play on a MediaPlayer, which takes a reverb and an
/// equaliser band. An effect a platform cannot do is skipped there.
enum AudioEffectType {
  /// A room: `roomSize`, `damping` and `wetLevel`, each 0..1.
  reverb,

  /// Cuts above `frequency` (Hz), with resonance `q`.
  lowpass,

  /// Cuts below `frequency` (Hz), with resonance `q`.
  highpass,

  /// Boosts or cuts `gain` dB around `frequency` (Hz), `q` wide.
  eq,
}

/// One effect on a voice: its [type] and its [params].
///
/// Make one with [reverb], [lowpass], [highpass] or [eq]; a voice takes a
/// list of them, applied in order (`AudioEngine.playSfx(effects: …)`).
class AudioEffect {
  /// An effect of [type] with [params]; see [AudioEffectType] for what each
  /// type reads.
  const AudioEffect(this.type, {this.params = const {}});

  /// Which effect it is.
  final AudioEffectType type;

  /// Its settings, by name.
  final Map<String, double> params;

  /// A room: [roomSize] (0 small .. 1 a hall), [damping] (how fast the
  /// highs die, 0..1) and [wetLevel] (how much of it is heard, 0..1).
  static AudioEffect reverb({
    double roomSize = 0.5,
    double damping = 0.5,
    double wetLevel = 0.33,
  }) => AudioEffect(
    AudioEffectType.reverb,
    params: {'roomSize': roomSize, 'damping': damping, 'wetLevel': wetLevel},
  );

  /// Cuts what is above [frequency] Hz; [q] is the resonance at it.
  static AudioEffect lowpass({double frequency = 800, double q = 0.7071}) =>
      AudioEffect(
        AudioEffectType.lowpass,
        params: {'frequency': frequency, 'q': q},
      );

  /// Cuts what is below [frequency] Hz; [q] is the resonance at it.
  static AudioEffect highpass({double frequency = 200, double q = 0.7071}) =>
      AudioEffect(
        AudioEffectType.highpass,
        params: {'frequency': frequency, 'q': q},
      );

  /// Boosts (or, below 0, cuts) [gain] dB around [frequency] Hz, over a
  /// band [q] wide (higher is narrower).
  static AudioEffect eq({
    double frequency = 1000,
    double gain = 0,
    double q = 1.0,
  }) => AudioEffect(
    AudioEffectType.eq,
    params: {'frequency': frequency, 'gain': gain, 'q': q},
  );

  /// The effect as the native players take it.
  Map<String, Object> toMap() => {'type': type.name, 'params': params};

  @override
  bool operator ==(Object other) =>
      other is AudioEffect &&
      other.type == type &&
      mapEquals(other.params, params);

  @override
  int get hashCode =>
      Object.hash(type, Object.hashAllUnordered(params.entries.map(_entry)));

  static int _entry(MapEntry<String, double> e) => Object.hash(e.key, e.value);

  @override
  String toString() => 'AudioEffect(${type.name}, $params)';
}
