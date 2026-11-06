import 'package:flutter/foundation.dart';

import 'audio_channel.dart';
import 'audio_clip.dart';
import 'audio_state.dart';
import 'clip_host.dart';

/// A long sound, music or ambience, read from its file as it plays rather
/// than decoded into memory first (see `AudioBackend.loadSource`).
///
/// Open one with `AudioEngine.openStream`. It plays one voice at a time,
/// on its [channel]: the channel's volume scales it, it counts towards the
/// voice limit (and is never the voice given up to make room), and it
/// stops [isPlaying] when it plays to its end. [dispose] it when done.
class AudioStream {
  /// A stream of [path] that the engine behind [_host] opened as
  /// [sourceId]. Made by `AudioEngine.openStream`.
  @internal
  AudioStream(
    this._host, {
    required this.path,
    required this.channel,
    required String this._sourceId,
  });

  final ClipHost _host;

  /// The asset it plays.
  final String path;

  /// The channel it plays on.
  final AudioChannel channel;

  String? _sourceId;
  AudioClip? _clip;
  double _volume = 1.0;
  bool _disposed = false;

  /// Bumped by each [play], [stop] and [dispose]: a [play] that finds it
  /// changed when its voice starts gives the voice up.
  int _generation = 0;

  /// Whether its voice is playing now (not paused, stopped or played out).
  bool get isPlaying => _clip?.isPlaying ?? false;

  /// Playing, paused, or stopped (which it is again after playing out).
  AudioState get state {
    final clip = _clip;
    return clip != null && clip.isAlive ? clip.state : AudioState.stopped;
  }

  /// Its own volume, 0..1, before its channel's scales it; during a fade,
  /// the volume the fade is heading for.
  double get volume => _volume;

  /// Whether it was disposed, or its engine was.
  bool get isDisposed => _disposed;

  /// Plays from the start at [volume], looping unless [loop] is false. A
  /// voice it was playing stops first.
  Future<void> play({double volume = 1.0, bool loop = true}) async {
    final sourceId = _sourceId;
    if (_disposed || sourceId == null) return;
    final generation = ++_generation;
    await _drop();
    _volume = volume.clamp(0.0, 1.0);
    final clip = await _host.startClip(
      sourceId,
      id: 'stream',
      path: path,
      channel: channel,
      rawVolume: _volume,
      loop: loop,
      protected: true,
    );
    if (clip == null) return;
    if (generation != _generation || _disposed) {
      // Stopped, played again or disposed while it started.
      await _host.stopClip(clip);
      return;
    }
    _clip = clip;
  }

  /// Pauses it, keeping its place.
  Future<void> pause() async {
    final clip = _clip;
    if (clip != null && clip.isAlive) await _host.pauseClip(clip);
  }

  /// Resumes it from where it was paused.
  Future<void> resume() async {
    final clip = _clip;
    if (clip != null && clip.isAlive) await _host.resumeClip(clip);
  }

  /// Stops it. [play] starts it again, from the start.
  Future<void> stop() async {
    _generation++;
    await _drop();
  }

  /// Sets its own volume, 0..1, ending a fade.
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    final clip = _clip;
    if (clip != null && clip.isAlive) await _host.setClipVolume(clip, _volume);
  }

  /// Fades its own volume to [target], 0..1, over [duration].
  Future<void> fade(double target, Duration duration) async {
    _volume = target.clamp(0.0, 1.0);
    final clip = _clip;
    if (clip != null && clip.isAlive) {
      await _host.fadeClip(clip, _volume, duration);
    }
  }

  /// Stops it and lets go of its source. It plays no more.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    await _drop();
    final sourceId = _sourceId;
    _sourceId = null;
    await _host.releaseStream(this, sourceId);
  }

  /// Its engine has gone, and its voice and source with it.
  @internal
  void close() {
    _disposed = true;
    _generation++;
    _clip = null;
    _sourceId = null;
  }

  Future<void> _drop() async {
    final clip = _clip;
    _clip = null;
    if (clip != null && clip.isAlive) await _host.stopClip(clip);
  }
}
