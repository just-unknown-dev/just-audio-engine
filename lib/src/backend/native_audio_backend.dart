import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

import 'audio_backend.dart';
import '../audio_effect.dart';

/// Platform-channel bridge to the native audio plugin.
///
/// All calls are forwarded over `com.justunknown.justaudioengine/methods`.
/// Voice-ended events arrive on `com.justunknown.justaudioengine/events`.
class NativeAudioBackend implements AudioBackend {
  static const _kMethod = MethodChannel(
    'com.justunknown.justaudioengine/methods',
  );
  static const _kEvents = EventChannel(
    'com.justunknown.justaudioengine/events',
  );

  final StreamController<String> _voiceEndedCtrl =
      StreamController<String>.broadcast();
  StreamSubscription? _eventSub;

  @override
  Stream<String> get voiceEndedStream => _voiceEndedCtrl.stream;

  // ── Lifecycle ───────────────────────────────────────────────────────────────

  @override
  Future<bool> initialize() async {
    try {
      final ok = await _kMethod.invokeMethod<bool>('initialize') ?? false;

      // Subscribe to native → Dart voice-ended events.
      _eventSub = _kEvents.receiveBroadcastStream().listen((dynamic event) {
        if (event is Map && event['type'] == 'voiceEnded') {
          final id = event['voiceId'] as String?;
          if (id != null && !_voiceEndedCtrl.isClosed) {
            _voiceEndedCtrl.add(id);
          }
        }
      });

      return ok;
    } on PlatformException catch (e) {
      debugPrint('NativeAudioBackend: initialize failed — ${e.message}');
      return false;
    } on MissingPluginException {
      // No audio plugin here (a test, a headless run): no audio, no crash.
      debugPrint('NativeAudioBackend: no audio plugin on this platform');
      return false;
    }
  }

  @override
  Future<void> dispose() async {
    await _eventSub?.cancel();
    if (!_voiceEndedCtrl.isClosed) await _voiceEndedCtrl.close();
    try {
      await _kMethod.invokeMethod('dispose');
    } on PlatformException catch (e) {
      debugPrint('NativeAudioBackend: dispose error — ${e.message}');
    }
  }

  // ── Source management ───────────────────────────────────────────────────────

  @override
  Future<String?> loadSource(String path, {bool stream = false}) async {
    try {
      final result = await _kMethod.invokeMapMethod<String, dynamic>(
        'loadSource',
        {'path': path, 'stream': stream},
      );
      return result?['sourceId'] as String?;
    } on PlatformException catch (e) {
      debugPrint('NativeAudioBackend: loadSource($path) error — ${e.message}');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<void> disposeSource(String sourceId) async {
    await _safeInvoke('disposeSource', {'sourceId': sourceId});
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
    String busName = 'sfx', // bus routing applied Dart-side; ignored by native
    bool spatial = false,
    double lowPass = 0,
  }) async {
    try {
      final result = await _kMethod.invokeMapMethod<String, dynamic>('play', {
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
    } on PlatformException catch (e) {
      debugPrint('NativeAudioBackend: play error — ${e.message}');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<void> stopVoice(String voiceId) =>
      _safeInvoke('stop', {'voiceId': voiceId});

  @override
  Future<void> pauseVoice(String voiceId) =>
      _safeInvoke('pause', {'voiceId': voiceId});

  @override
  Future<void> resumeVoice(String voiceId) =>
      _safeInvoke('resume', {'voiceId': voiceId});

  @override
  Future<void> setVoiceVolume(String voiceId, double volume) =>
      _safeInvoke('setVolume', {'voiceId': voiceId, 'volume': volume});

  @override
  Future<void> setVoiceLoop(String voiceId, {required bool loop}) =>
      _safeInvoke('setLoop', {'voiceId': voiceId, 'loop': loop});

  @override
  Future<void> setVoicePan(String voiceId, double pan) =>
      _safeInvoke('setPan', {'voiceId': voiceId, 'pan': pan});

  @override
  Future<void> setVoicePitch(String voiceId, double pitch) =>
      _safeInvoke('setPitch', {'voiceId': voiceId, 'pitch': pitch});

  @override
  Future<void> setVoiceSpeed(String voiceId, double speed) =>
      _safeInvoke('setSpeed', {'voiceId': voiceId, 'speed': speed});

  @override
  Future<bool> isVoiceActive(String voiceId) async {
    try {
      final result = await _kMethod.invokeMapMethod<String, dynamic>(
        'isVoiceActive',
        {'voiceId': voiceId},
      );
      return result?['active'] as bool? ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> setVoiceProtected(String voiceId, {required bool protect}) =>
      _safeInvoke('setProtected', {'voiceId': voiceId, 'protect': protect});

  @override
  Future<void> fadeVoiceVolume(
    String voiceId,
    double target,
    Duration duration,
  ) => _safeInvoke('fadeVolume', {
    'voiceId': voiceId,
    'target': target,
    'durationMs': duration.inMilliseconds,
  });
  @override
  Future<void> cancelFade(String voiceId) =>
      _safeInvoke('cancelFade', {'voiceId': voiceId});

  // ── Bulk operations ──────────────────────────────────────────────────────────

  @override
  Future<void> stopVoices(List<String> voiceIds) async {
    if (voiceIds.isEmpty) return;
    await _safeInvoke('stopMany', {'ids': List<String>.of(voiceIds)});
  }

  @override
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes) async {
    if (volumes.isEmpty) return;
    await _safeInvoke('setVolumes', {
      'ids': volumes.keys.toList(),
      'values': Float64List.fromList(volumes.values.toList()),
    });
  }

  @override
  Future<void> setVoiceMixes(List<String> voiceIds, Float64List mixes) async {
    if (voiceIds.isEmpty) return;
    await _safeInvoke('setVoiceMixes', {'ids': voiceIds, 'values': mixes});
  }
  // ── Global & bus ────────────────────────────────────────────────────────────

  @override
  Future<void> setGlobalVolume(double volume) =>
      _safeInvoke('setGlobalVolume', {'volume': volume});

  @override
  Future<void> setBusVolume(String name, double volume) async {
    // Bus volume is applied as a Dart-side multiplier in AudioEngine._effectiveVolume
    // before every playVoice call. There is no native mixer bus to update, so
    // this is intentionally a no-op on native platforms.
  }

  // ── DSP effects ──────────────────────────────────────────────────────────────

  @override
  Future<void> setVoiceEffect(String voiceId, AudioEffect effect) =>
      _safeInvoke('setEffect', {'voiceId': voiceId, ...effect.toMap()});

  @override
  Future<void> clearVoiceEffects(String voiceId) =>
      _safeInvoke('clearEffects', {'voiceId': voiceId});

  // ── Helper ───────────────────────────────────────────────────────────────────

  /// Methods this platform's plugin turned out not to have, each told once.
  final Set<String> _missing = {};

  Future<void> _safeInvoke(String method, [Map<String, dynamic>? args]) async {
    try {
      await _kMethod.invokeMethod(method, args);
    } on PlatformException catch (e) {
      debugPrint('NativeAudioBackend: $method error — ${e.message}');
    } on MissingPluginException {
      // What a platform cannot do is nothing to do there, not a crash in
      // the game.
      if (kDebugMode && _missing.add(method)) {
        debugPrint('NativeAudioBackend: $method is not available here');
      }
    }
  }
}
