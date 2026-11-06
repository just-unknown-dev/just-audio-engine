/// What one 3-D sound sounds like from the listener, as
/// `Audio3DSettings.mix` works it out.
class Audio3DMix {
  /// A mix of [gain], [pan], [pitch] and [lowPass].
  const Audio3DMix({
    required this.gain,
    required this.pan,
    required this.pitch,
    required this.lowPass,
  });

  /// Loudness from distance alone, 0..1 (the sound's own volume not in it).
  final double gain;

  /// −1 (left) to 1 (right).
  final double pan;

  /// The doppler pitch factor; 1 when nothing moves.
  final double pitch;

  /// Low-pass cutoff in Hz; 0 when the filter is open.
  final double lowPass;
}
