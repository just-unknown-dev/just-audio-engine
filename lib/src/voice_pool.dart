import 'dart:async';
import 'dart:collection';

import 'package:just_memory/just_memory.dart';

import 'backend/audio_backend.dart';

/// Manages a pool of concurrent active voices.
///
/// When [maxVoices] is exceeded the oldest unprotected voice is evicted.
/// Subscribes to [AudioBackend.voiceEndedStream] to auto-remove finished voices.
class VoicePool {
  final int maxVoices;
  final AudioBackend _backend;
  final MemoryProfiler _profiler = MemoryProfiler();

  /// Insertion-ordered map: voiceId → protected flag.
  ///
  /// [LinkedHashMap] preserves insertion order for FIFO eviction and gives
  /// O(1) lookup, insert, and remove — replacing the previous O(n) [List].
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

  VoicePool({required this._backend, this.maxVoices = 64, this.onEvicted}) {
    _profiler.trackPool('audio.voiceBuffers', _voiceIdBufferPool);
  }

  /// Told each voice the pool stops to make room — a stopped voice sends no
  /// ended event, so its owner hears of it only here.
  final void Function(String voiceId)? onEvicted;

  /// Call once after [backend.initialize()] to start listening to ended events.
  void attach() {
    if (_endedSub != null) return;
    _endedSub = _backend.voiceEndedStream.listen(_onVoiceEnded);
    _scope.own(() {
      unawaited(_endedSub?.cancel());
      _endedSub = null;
    });
  }

  void _onVoiceEnded(String voiceId) {
    _voices.remove(voiceId); // O(1)
  }

  /// Registers a newly started [voiceId].
  /// If [maxVoices] is already reached the oldest unprotected voice is evicted.
  Future<void> register(String voiceId, {bool protected = false}) async {
    _voices[voiceId] = protected;
    if (_voices.length > maxVoices) {
      await _evictOne();
    }
  }

  /// Removes a voice from tracking. O(1).
  void unregister(String voiceId) {
    _voices.remove(voiceId);
  }

  /// Updates the protected flag for a tracked voice. O(1).
  void setProtected(String voiceId, {required bool protect}) {
    if (_voices.containsKey(voiceId)) _voices[voiceId] = protect;
  }

  /// Returns [true] if the pool is tracking this voice. O(1).
  bool isTracked(String voiceId) => _voices.containsKey(voiceId);

  Future<void> _evictOne() async {
    // Iterate insertion order (oldest first) to find the first unprotected voice.
    String victim = '';
    for (final entry in _voices.entries) {
      if (!entry.value) {
        victim = entry.key;
        break;
      }
    }
    if (victim.isNotEmpty) {
      _voices.remove(victim);
      onEvicted?.call(victim);
      await _backend.stopVoice(victim);
    }
  }

  Future<void> stopAll() async {
    if (_voices.isEmpty) return;

    final ids = _voiceIdBufferPool.acquire();
    try {
      ids.addAll(_voices.keys);
      await _backend.stopVoices(ids);
      _voices.clear();
    } finally {
      _voiceIdBufferPool.release(ids);
    }
  }

  MemoryProfileSnapshot captureProfile() => _profiler.capture();

  Future<void> dispose() async {
    await _endedSub?.cancel();
    _endedSub = null;
    _scope.dispose();
    await stopAll();
  }
}
