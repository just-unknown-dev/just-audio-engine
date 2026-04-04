import 'package:flutter/foundation.dart';

import 'audio_backend.dart';
import 'native_audio_backend.dart';
import 'web/web_audio_backend_stub.dart'
    if (dart.library.js_interop) 'web/web_audio_backend_web.dart';

/// Returns the correct [AudioBackend] for the current platform.
AudioBackend createAudioBackend() {
  if (kIsWeb) return createWebBackend();
  return NativeAudioBackend();
}
