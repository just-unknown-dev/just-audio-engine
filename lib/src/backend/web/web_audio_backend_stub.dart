import 'package:flutter/foundation.dart';

import '../audio_backend.dart';

/// The web backend's stand-in off the web: `createAudioBackend` makes a
/// `NativeAudioBackend` there, so this is never called.
@internal
AudioBackend createWebBackend() => throw UnsupportedError(
  'Web Audio backend is only available on the web platform.',
);
