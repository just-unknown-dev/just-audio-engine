import 'dart:async';

import 'backend/audio_backend.dart';
import 'enums.dart';
import 'voice_pool.dart';

/// Streams a large audio file without loading the whole buffer into memory.
///
/// Uses [AudioBackend.loadSource] with `stream: true` to hint the native
/// backend to use chunked/streaming decoding (e.g. ExoPlayer on Android,
/// AVPlayer on iOS, XAudio2 streaming on Windows).
class AudioStream {
  final String path;
  final AudioChannel channel;

  AudioBackend? _backend;
  VoicePool? _voicePool;
  String? _sourceId;
  String? _voiceId;

  double _volume = 1.0;
  bool _disposed = false;

  AudioStream({required this.path, this.channel = AudioChannel.music});

  bool get isPlaying => _voiceId != null;

  /// Opens the stream. [voicePool] is optional but recommended so that the
  /// streaming voice participates in eviction and the 64-voice ceiling.
  Future<void> open(AudioBackend backend, {VoicePool? voicePool}) async {
    _backend = backend;
    _voicePool = voicePool;
    _sourceId = await backend.loadSource(path, stream: true);
  }

  Future<void> play({double volume = 1.0, bool loop = true}) async {
    if (_disposed || _backend == null || _sourceId == null) return;
    _volume = volume;

    _voiceId = await _backend!.playVoice(
      _sourceId!,
      volume: volume,
      loop: loop,
      busName: channel.name,
    );

    if (_voiceId != null) {
      await _voicePool?.register(_voiceId!, protected: true);
    }
  }

  Future<void> pause() async {
    if (_voiceId == null) return;
    await _backend?.pauseVoice(_voiceId!);
  }

  Future<void> resume() async {
    if (_voiceId == null) return;
    await _backend?.resumeVoice(_voiceId!);
  }

  Future<void> stop() async {
    if (_voiceId == null) return;
    _voicePool?.unregister(_voiceId!);
    await _backend?.stopVoice(_voiceId!);
    _voiceId = null;
  }

  Future<void> setVolume(double vol) async {
    _volume = vol.clamp(0.0, 1.0);
    if (_voiceId != null) {
      await _backend?.setVoiceVolume(_voiceId!, _volume);
    }
  }

  Future<void> fade(double target, Duration duration) async {
    if (_voiceId == null) return;
    await _backend?.fadeVoiceVolume(_voiceId!, target, duration);
    _volume = target;
  }

  Future<void> dispose() async {
    _disposed = true;
    await stop();
    if (_sourceId != null) {
      await _backend?.disposeSource(_sourceId!);
      _sourceId = null;
    }
  }
}
