import '../audio_backend.dart';

/// Returns the stub backend on non-web platforms (never reached at runtime
/// because [AudioBackendFactory] returns a [NativeAudioBackend] instead).
AudioBackend createWebBackend() => throw UnsupportedError(
  'Web Audio backend is only available on the web platform.',
);
