// The one fake backend every test plays through: it plays nothing, and
// records what it was asked.

import 'dart:async';
import 'dart:typed_data';

import 'package:just_audio_engine/just_audio_engine.dart';

/// What one `playVoice` was asked.
typedef PlayCall = ({
  String sourceId,
  double volume,
  bool loop,
  double pan,
  double pitch,
  double speed,
  bool spatial,
  double lowPass,
});

/// A backend that records every call, in [log] and in fields by kind.
class FakeAudioBackend implements AudioBackend, AudioSourceSizes {
  int _voiceCounter = 0;
  int _sourceCounter = 0;

  /// What [bytesOf] answers.
  int? sourceBytes;

  @override
  int? bytesOf(String sourceId) => sourceBytes;

  /// Every call, as `method args`, in order.
  final List<String> log = [];

  /// Whether [initialize] answers true.
  bool initializes = true;

  /// Whether [loadSource] fails.
  bool failLoads = false;

  /// Whether [setVoiceEffects] throws.
  bool failEffects = false;

  /// A future each [loadSource] waits for, when set.
  Completer<void>? loadGate;

  /// How many times [initialize] and [dispose] ran.
  int initializeCalls = 0, disposeCalls = 0;

  /// Sources loaded, and every `stream` flag they were loaded with.
  int get sourcesLoaded => _sourceCounter;
  final List<bool> loadedAsStream = [];

  /// Every [playVoice], in order.
  final List<PlayCall> plays = [];

  /// The last [playVoice].
  PlayCall? get lastPlay => plays.lastOrNull;

  /// Voices stopped, one by one or in bulk.
  final List<String> stoppedVoices = [];

  /// The last volume set on each voice (by [setVoiceVolume] or in bulk).
  final Map<String, double> voiceVolumes = {};

  /// Every fade: voice, target, duration.
  final List<({String voiceId, double target, Duration duration})> fades = [];

  /// Voices whose fade was cancelled.
  final List<String> cancelledFades = [];

  /// Every global volume set.
  final List<double> globalVolumes = [];

  /// Every effects list set, by voice.
  final Map<String, List<AudioEffect>> effects = {};

  /// Every [setVoiceMixes] batch, copied (the engine reuses its lists).
  final List<({List<String> ids, Float64List values})> mixes = [];

  /// Sources let go.
  final List<String> disposedSources = [];

  final StreamController<String> _endedCtrl =
      StreamController<String>.broadcast();

  /// Reports that [voiceId] played to its end.
  void emitVoiceEnded(String voiceId) => _endedCtrl.add(voiceId);

  @override
  Stream<String> get voiceEndedStream => _endedCtrl.stream;

  @override
  Future<bool> initialize() async {
    initializeCalls++;
    log.add('initialize');
    return initializes;
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    log.add('dispose');
  }

  @override
  Future<String?> loadSource(String path, {bool stream = false}) async {
    log.add('load $path');
    await loadGate?.future;
    if (failLoads) return null;
    loadedAsStream.add(stream);
    return 'src_${++_sourceCounter}';
  }

  @override
  Future<void> disposeSource(String sourceId) async {
    log.add('disposeSource $sourceId');
    disposedSources.add(sourceId);
  }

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
    plays.add((
      sourceId: sourceId,
      volume: volume,
      loop: loop,
      pan: pan,
      pitch: pitch,
      speed: speed,
      spatial: spatial,
      lowPass: lowPass,
    ));
    final id = 'v_${++_voiceCounter}';
    log.add('play $sourceId -> $id');
    return id;
  }

  @override
  Future<void> stopVoice(String voiceId) async {
    log.add('stop $voiceId');
    stoppedVoices.add(voiceId);
  }

  @override
  Future<void> pauseVoice(String voiceId) async => log.add('pause $voiceId');

  @override
  Future<void> resumeVoice(String voiceId) async => log.add('resume $voiceId');

  @override
  Future<void> setVoiceVolume(String voiceId, double volume) async {
    log.add('volume $voiceId $volume');
    voiceVolumes[voiceId] = volume;
  }

  @override
  Future<void> setVoiceLoop(String voiceId, {required bool loop}) async =>
      log.add('loop $voiceId $loop');

  @override
  Future<void> setVoicePan(String voiceId, double pan) async =>
      log.add('pan $voiceId $pan');

  @override
  Future<void> setVoicePitch(String voiceId, double pitch) async =>
      log.add('pitch $voiceId $pitch');

  @override
  Future<void> setVoiceSpeed(String voiceId, double speed) async =>
      log.add('speed $voiceId $speed');

  @override
  Future<bool> isVoiceActive(String voiceId) async => true;

  @override
  Future<void> setVoiceProtected(
    String voiceId, {
    required bool protect,
  }) async => log.add('protect $voiceId $protect');

  @override
  Future<void> fadeVoiceVolume(
    String voiceId,
    double target,
    Duration duration,
  ) async {
    log.add('fade $voiceId $target');
    fades.add((voiceId: voiceId, target: target, duration: duration));
  }

  @override
  Future<void> cancelFade(String voiceId) async {
    log.add('cancelFade $voiceId');
    cancelledFades.add(voiceId);
  }

  @override
  Future<void> stopVoices(List<String> voiceIds) async {
    log.add('stopMany ${voiceIds.join(',')}');
    stoppedVoices.addAll(voiceIds);
  }

  @override
  Future<void> setBulkVoiceVolumes(Map<String, double> volumes) async {
    log.add('volumes ${volumes.keys.join(',')}');
    voiceVolumes.addAll(volumes);
  }

  @override
  Future<void> setVoiceMixes(List<String> voiceIds, Float64List mixes) async {
    log.add('mixes ${voiceIds.join(',')}');
    this.mixes.add((
      ids: List.of(voiceIds),
      values: Float64List.fromList(mixes),
    ));
  }

  @override
  Future<void> setGlobalVolume(double volume) async {
    log.add('global $volume');
    globalVolumes.add(volume);
  }

  @override
  Future<void> setVoiceEffects(
    String voiceId,
    List<AudioEffect> effects,
  ) async {
    log.add('effects $voiceId ${effects.length}');
    if (failEffects) throw StateError('effects refused');
    this.effects[voiceId] = List.of(effects);
  }
}
