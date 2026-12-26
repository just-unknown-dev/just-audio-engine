import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'audio_backend.dart';
import 'audio_effect.dart';

/// The platform-channel bridge to the native player of Windows, iOS,
/// macOS, Android and Linux.
///
/// Calls go over `com.justunknown.justaudioengine/methods`; voice-ended
/// events arrive on `com.justunknown.justaudioengine/events`.
///
/// The native player is one per process. One backend has it at a time: the
/// last one initialized. A backend initialized while another has it takes it
/// over: the other's voices and sources are gone (the native player starts
/// a fresh session), its calls do nothing from then on, and its [dispose]
/// leaves the new session be. Events go to the backend that has the player.
@internal
class NativeAudioBackend implements AudioBackend, AudioSourceSizes {
  static const _methods = MethodChannel(
    'com.justunknown.justaudioengine/methods',
  );
  static const _events = EventChannel('com.justunknown.justaudioengine/events');

  /// The backend that has the native player, if any.
  static NativeAudioBackend? _active;

  /// The one subscription to the event channel, shared by every backend: a
  /// second `listen` would take the channel's handler from the first, and
  /// its `cancel` would leave the other with none.
  static StreamSubscription<dynamic>? _eventSub;

  /// Whether this backend has the native player.
  @visibleForTesting
  bool get isActive => identical(_active, this);

  /// Whether another backend has taken the native player from this one.
  bool _superseded = false;

  bool _disposed = false;

  final StreamController<String> _voiceEndedCtrl =
      StreamController<String>.broadcast();

  @override
  Stream<String> get voiceEndedStream => _voiceEndedCtrl.stream;

  // ── Lifecycle ───────────────────────────────────────────────────────────────

  @override
  Future<bool> initialize() async {
    if (_disposed) return false;
    final bool ok;
    try {
      ok = await _methods.invokeMethod<bool>('initialize') ?? false;
    } on PlatformException catch (e) {
      debugPrint('NativeAudioBackend: initialize failed: ${e.message}');
      return false;
    } on MissingPluginException {
      // No audio plugin here (a test, a headless run): no audio, no crash.
      debugPrint('NativeAudioBackend: no audio plugin on this platform');
      return false;
    }
    if (!ok) return false;
    if (_disposed) {
      // Disposed while the player started: unless another backend has it
      // now, the session it started is no one's.
      if (_active == null) await _invoke('dispose');
      return false;
    }

    final previous = _active;
    if (previous != null && !identical(previous, this)) {
      // The native side has just started afresh: the other backend's
      // voices and sources are gone with its session.
      debugPrint(
        'NativeAudioBackend: a second AudioEngine took over the native '
        'player; the first one is silent from now on',
      );
      previous._superseded = true;
    }
    _active = this;
    _superseded = false;
    _eventSub ??= _events.receiveBroadcastStream().listen(
      _onEvent,
      onError: (Object e) => debugPrint('NativeAudioBackend: event error: $e'),
    );
    return true;
  }

  static void _onEvent(dynamic event) {
    final backend = _active;
    if (backend == null || event is! Map || event['type'] != 'voiceEnded') {
      return;
    }
    final id = event['voiceId'];
    if (id is String && !backend._voiceEndedCtrl.isClosed) {
      backend._voiceEndedCtrl.add(id);
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (!_voiceEndedCtrl.isClosed) await _voiceEndedCtrl.close();
    if (!isActive) return;
    _active = null;
    final sub = _eventSub;
    _eventSub = null;
    await sub?.cancel();
    await _invoke('dispose');
  }

  /// Forgets which backend has the native player and drops the shared event
  /// subscription, so each test starts as a new process would.
  @visibleForTesting
  static Future<void> debugReset() async {
    _active = null;
    final sub = _eventSub;
    _eventSub = null;
    await sub?.cancel();
  }

  // ── Source management ───────────────────────────────────────────────────────

  @override
  Future<String?> loadSource(String path, {bool stream = false}) async {
    final result = await _invokeMap('loadSource', {
      'path': path,
      'stream': stream,
    });
    final id = result?['sourceId'] as String?;
    // Windows and Android say how much it holds.
    if (id != null && result?['bytes'] is int) {
      _sourceBytes[id] = result!['bytes'] as int;
    }
    return id;
  }

  final Map<String, int> _sourceBytes = {};

  @override
  int? bytesOf(String sourceId) => _sourceBytes[sourceId];

  @override
  Future<void> disposeSource(String sourceId) {
    _sourceBytes.remove(sourceId);
    return _invoke('disposeSource', {'sourceId': sourceId});
  }

  // ── Voice control ───────────────────────────────────────────────────────────

  @override
  Future<String?> playVoice(
    String sourceId, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    bool spatial = false,
    double lowPass = 0,
  }) async {
    final result = await _invokeMap('play', {
      'sourceId': sourceId,
      'volume': volume,
      'loop': loop,
      'pan': pan,
      'pitch': pitch,
      'speed': speed,
      'spatial': spatial,
      'lowPass': lowPass,
    });
    return result?['voiceId'] as String?;
  }

  @override
  Future<void> stopVoice(String voiceId) =>
      _invoke('stop', {'voiceId': voiceId});

  @override
  Future<void> pauseVoice(String voiceId) =>
      _invoke('pause', {'voiceId': voiceId});

  @override
  Future<void> resumeVoice(String voiceId) =>
      _invoke('resume', {'voiceId': voiceId});

  @override
  Future<void> setVoiceVolume(String voiceId, double volume) =>
      _invoke('setVolume', {'voiceId': voiceId, 'volume': volume});

  @override
  Future<void> setVoiceLoop(String voiceId, {required bool loop}) =>
      _invoke('setLoop', {'voiceId': voiceId, 'loop': loop});

  @override
  Future<void> setVoicePan(String voiceId, double pan) =>
      _invoke('setPan', {'voiceId': voiceId, 'pan': pan});

  @override
  Future<void> setVoicePitch(String voiceId, double pitch) =>
      _invoke('setPitch', {'voiceId': voiceId, 'pitch': pitch});

  @override
  Future<void> setVoiceSpeed(String voiceId, double speed) =>
      _invoke('setSpeed', {'voiceId': voiceId, 'speed': speed});

  @override
  Future<bool> isVoiceActive(String voiceId) async {
    final result = await _invokeMap('isVoiceActive', {'voiceId': voiceId});
    return result?['active'] as bool? ?? false;
  }

  @override
  Future<void> setVoiceProtected(String voiceId, {required bool protect}) =>
      _invoke('setProtected', {'voiceId': voiceId, 'protect': protect});

  @override
  Future<void> fadeVoiceVolume(
    String voiceId,
    double target,
    Duration duration,
  ) => _invoke('fadeVolume', {
    'voiceId': voiceId,
    'target': target,
    'durationMs': duration.inMilliseconds,
  });

  @override
  Future<void> cancelFade(String voiceId) =>
      _invoke('cancelFade', {'voiceId': voiceId});

  // ── Bulk operations ──────────────────────────────────────────────────────────

  @override
  Future<void> stopVoices(List<String> voiceIds) async {
    if (voiceIds.isEmpty) return;
    await _invoke('stopMany', {'ids': List<String>.of(voiceIds)});
  }

  @override
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes) async {
    if (volumes.isEmpty) return;
    await _invoke('setVolumes', {
      'ids': volumes.keys.toList(),
      'values': Float64List.fromList(volumes.values.toList()),
    });
  }

  @override
  Future<void> setVoiceMixes(List<String> voiceIds, Float64List mixes) async {
    if (voiceIds.isEmpty) return;
    // Encoded before this returns: the engine may reuse both lists.
    await _invoke('setVoiceMixes', {'ids': voiceIds, 'values': mixes});
  }

  // ── Global ──────────────────────────────────────────────────────────────────

  @override
  Future<void> setGlobalVolume(double volume) =>
      _invoke('setGlobalVolume', {'volume': volume});

  // ── Effects ──────────────────────────────────────────────────────────────────

  @override
  Future<void> setVoiceEffects(String voiceId, List<AudioEffect> effects) =>
      _invoke('setEffects', {
        'voiceId': voiceId,
        'effects': [for (final effect in effects) effect.toMap()],
      });

  // ── Diagnostics ──────────────────────────────────────────────────────────────

  /// What the native player holds, by kind (`sources`, `sourceData`,
  /// `voices`), where the platform says; null where it does not.
  @visibleForTesting
  Future<Map<String, int>?> debugCounts() async {
    final result = await _invokeMap('debugCounts');
    return result?.map((k, v) => MapEntry(k, (v as num).toInt()));
  }

  /// A voice as the native player has it (`volume`, and `fading` as 1 or
  /// 0), where the platform says; null where it does not, or for a voice
  /// it does not have.
  @visibleForTesting
  Future<Map<String, double>?> debugVoice(String voiceId) async {
    final result = await _invokeMap('debugVoice', {'voiceId': voiceId});
    return result?.map((k, v) => MapEntry(k, (v as num).toDouble()));
  }

  // ── Helpers ───────────────────────────────────────────────────────────────────

  /// Methods this platform's plugin turned out not to have, each told once.
  final Set<String> _missing = {};

  /// Whether calls reach the native player: not after [dispose], nor once
  /// another backend has taken the player over.
  bool get _live => !_disposed && !_superseded;

  Future<void> _invoke(String method, [Map<String, Object?>? args]) async {
    if (!_live && method != 'dispose') return;
    try {
      await _methods.invokeMethod<void>(method, args);
    } on PlatformException catch (e) {
      debugPrint('NativeAudioBackend: $method error: ${e.message}');
    } on MissingPluginException {
      _reportMissing(method);
    }
  }

  Future<Map<String, Object?>?> _invokeMap(
    String method, [
    Map<String, Object?>? args,
  ]) async {
    if (!_live) return null;
    try {
      return await _methods.invokeMapMethod<String, Object?>(method, args);
    } on PlatformException catch (e) {
      debugPrint('NativeAudioBackend: $method error: ${e.message}');
    } on MissingPluginException {
      _reportMissing(method);
    }
    return null;
  }

  void _reportMissing(String method) {
    // What a platform cannot do is nothing to do there, not a crash in the
    // game.
    if (kDebugMode && _missing.add(method)) {
      debugPrint('NativeAudioBackend: $method is not available here');
    }
  }
}
