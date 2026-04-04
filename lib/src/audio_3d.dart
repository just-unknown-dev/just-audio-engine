/// 3-dimensional position in world space used for spatial audio.
class Audio3DPosition {
  final double x;
  final double y;
  final double z;

  const Audio3DPosition(this.x, this.y, this.z);

  static const zero = Audio3DPosition(0, 0, 0);

  Map<String, double> toMap() => {'x': x, 'y': y, 'z': z};
}

/// Full listener orientation: position, look-at direction, and up vector.
class Audio3DListener {
  final Audio3DPosition position;
  final Audio3DPosition forward;
  final Audio3DPosition up;

  const Audio3DListener({
    this.position = Audio3DPosition.zero,
    this.forward = const Audio3DPosition(0, 0, -1),
    this.up = const Audio3DPosition(0, 1, 0),
  });

  Map<String, double> toMap() => {
    'px': position.x,
    'py': position.y,
    'pz': position.z,
    'fx': forward.x,
    'fy': forward.y,
    'fz': forward.z,
    'ux': up.x,
    'uy': up.y,
    'uz': up.z,
  };
}
