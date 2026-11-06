/// A point, or a direction, in world space, for 3-D sound.
///
/// The audio engine takes the world to be right-handed: a listener's right is
/// `forward × up`. OpenGL's axes (−Z forward, +Y up) and just_game_engine's
/// (+Z forward, −Y up) both are. Units are the world's own: the distances in
/// `Audio3DSettings` and `AudioEngine.speedOfSound` are in the same units.
class Audio3DPosition {
  /// A point at [x], [y], [z].
  const Audio3DPosition(this.x, this.y, this.z);

  /// The origin, or no motion.
  static const zero = Audio3DPosition(0, 0, 0);

  /// The X coordinate.
  final double x;

  /// The Y coordinate.
  final double y;

  /// The Z coordinate.
  final double z;

  @override
  bool operator ==(Object other) =>
      other is Audio3DPosition && other.x == x && other.y == y && other.z == z;

  @override
  int get hashCode => Object.hash(x, y, z);

  @override
  String toString() => 'Audio3DPosition($x, $y, $z)';
}
