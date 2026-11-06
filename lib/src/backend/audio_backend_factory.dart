import 'package:flutter/foundation.dart';

import 'audio_backend.dart';
import 'native_audio_backend.dart';
import 'web/web_audio_backend_stub.dart'
    if (dart.library.js_interop) 'web/web_audio_backend_web.dart';

/// The [AudioBackend] for this platform: the Web Audio API on the web, the
/// native player (over a method channel) everywhere else. It is not
/// started: `initialize` does that.
AudioBackend createAudioBackend() {
  if (kIsWeb) return createWebBackend();
  return NativeAudioBackend();
}
