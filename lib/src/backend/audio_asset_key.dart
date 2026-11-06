import 'package:flutter/foundation.dart';

/// [path] as an asset key: a bare path is taken to be under `assets/`; an
/// app asset (`assets/…`) and a package's (`packages/<name>/…`) are already
/// whole keys.
@internal
String audioAssetKey(String path) =>
    path.startsWith('assets/') || path.startsWith('packages/')
    ? path
    : 'assets/$path';
