import 'package:flutter/foundation.dart';

/// A mix worked out in place: `Audio3DSettings.mixInto` fills it, so the
/// engine places every 3-D sound, every frame, without making one object
/// per sound.
@internal
final class Audio3DMixValues {
  /// Loudness from distance alone, 0..1.
  double gain = 1;

  /// −1 (left) to 1 (right).
  double pan = 0;

  /// The doppler pitch factor.
  double pitch = 1;

  /// Low-pass cutoff in Hz; 0 when open.
  double lowPass = 0;
}
