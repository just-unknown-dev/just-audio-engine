import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:just_memory/just_memory.dart';

import '../backend/audio_backend.dart';

/// The voices playing, up to [maxVoices]: past that, the oldest one that is
/// not protected (music, streams) is stopped to make room.
///
/// Listens to [AudioBackend.voiceEndedStream] to forget voices that end.
@internal
class VoicePool {
  /// A pool over [_backend], telling [onEvicted] of each voice it stops.
  VoicePool({required this._backend, this.maxVoices = 64, this.onEvicted}) {
    _profiler.trackPool('audio.voiceBuffers', _voiceIdBufferPool);
  }

  /// The most voices kept at once.
  final int maxVoices;
  final AudioBackend _backend;
  final MemoryProfiler _profiler = MemoryProfiler();

  /// Told each voice the pool stops to make room: a stopped voice sends no
  /// ended event, so its owner hears of it only here.
  final void Function(String voiceId)? onEvicted;

  /// voiceId → protected, oldest first: FIFO eviction with O(1) lookup,
  /// insert and remove.
  final LinkedHashMap<String, bool> _voices = LinkedHashMap();
  final ObjectPool<List<String>> _voiceIdBufferPool = ObjectPool<List<String>>(
    create: () => <String>[],
    reset: (ids) => ids.clear(),
    initialSize: 1,
    maxSize: 2,
    debugLabel: 'audio-voice-id-buffers',
  );

  StreamSubscription<String>? _endedSub;
  final MemoryScope _scope = MemoryScope(debugLabel: 'audio-voice-pool');

  /// Starts listening for voices that end. Call once, after the backend's
  /// `initialize`.
  void attach() {
    if (_endedSub != null) return;
    _endedSub = _backend.voiceEndedStream.listen(_voices.remove);
    _scope.own(() {
      unawaited(_endedSub?.cancel());
      _endedSub = null;
    });
  }

  /// Takes in a newly started [voiceId]. Past [maxVoices], the oldest voice
  /// that is not [protected] is stopped.
  Future<void> register(String voiceId, {bool protected = false}) async {
    _voices[voiceId] = protected;
    if (_voices.length > maxVoices) {
      await _evictOne();
    }
  }

  /// Forgets a voice. O(1).
  void unregister(String voiceId) {
    _voices.remove(voiceId);
  }

  /// Changes whether a voice is protected. O(1).
  void setProtected(String voiceId, {required bool protect}) {
    if (_voices.containsKey(voiceId)) _voices[voiceId] = protect;
  }

  /// Whether the pool holds this voice. O(1).
  bool isTracked(String voiceId) => _voices.containsKey(voiceId);

  Future<void> _evictOne() async {
    // Oldest first: the first voice that is not protected goes.
    String? victim;
    for (final MapEntry(key: id, value: protected) in _voices.entries) {
      if (!protected) {
        victim = id;
        break;
      }
    }
    if (victim == null) return;
    _voices.remove(victim);
    onEvicted?.call(victim);
    await _backend.stopVoice(victim);
  }

  /// Stops every voice the pool holds, in one call.
  Future<void> stopAll() async {
    if (_voices.isEmpty) return;
    final ids = _voiceIdBufferPool.acquire();
    try {
      ids.addAll(_voices.keys);
      _voices.clear();
      await _backend.stopVoices(ids);
    } finally {
      _voiceIdBufferPool.release(ids);
    }
  }

  /// What the pool's buffers hold, for memory profiling.
  MemoryProfileSnapshot captureProfile() => _profiler.capture();

  /// Stops listening, and stops every voice it holds.
  Future<void> dispose() async {
    // A cancel takes effect at once; its future only reports it.
    unawaited(_endedSub?.cancel());
    _endedSub = null;
    _scope.dispose();
    await stopAll();
  }
}
