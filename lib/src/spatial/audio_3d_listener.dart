import 'audio_3d_position.dart';

/// Where the listener is and which way it faces: its position, the direction
/// it looks in, and its up.
///
/// The defaults face −Z with +Y up (OpenGL's axes); just_game_engine sends
/// its own (+Z forward, −Y up). Either way the listener's right is
/// `forward × up`: +X for both.
class Audio3DListener {
  /// A listener at [position], looking along [forward], with [up] above it.
  const Audio3DListener({
    this.position = Audio3DPosition.zero,
    this.forward = const Audio3DPosition(0, 0, -1),
    this.up = const Audio3DPosition(0, 1, 0),
  });

  /// Where the listener is.
  final Audio3DPosition position;

  /// The direction the listener faces.
  final Audio3DPosition forward;

  /// The listener's up.
  final Audio3DPosition up;

  @override
  bool operator ==(Object other) =>
      other is Audio3DListener &&
      other.position == position &&
      other.forward == forward &&
      other.up == up;

  @override
  int get hashCode => Object.hash(position, forward, up);
}
