/// Game audio for Flutter: sound effects, music, streams and 3-D sound.
///
/// [AudioEngine] is the one entry point. It plays through each platform's
/// own player: XAudio2 on Windows, AVAudioEngine on iOS and macOS,
/// SoundPool and MediaPlayer on Android, OpenAL Soft on Linux, and the Web
/// Audio API on the web. 3-D sound is worked out in Dart, the same for
/// every platform.
library;

export 'src/backend/backend.dart';
export 'src/playback/playback.dart';
export 'src/spatial/spatial.dart';
