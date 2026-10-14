import 'dart:async';

import 'package:flutter/foundation.dart';

import 'backend/audio_backend.dart';
import 'backend/audio_backend_factory.dart';
import 'enums.dart';
import 'audio_clip.dart';
import 'audio_bus.dart';
import 'audio_effect.dart';
import 'audio_3d.dart';
import 'voice_pool.dart';

/// Central audio facade for [just_game_engine].
///
/// Drop-in replacement for the original `flutter_soloud`-backed engine.
/// The same public API is preserved — all platform work is delegated to
/// the [AudioBackend] implementation selected by [createAudioBackend()].
class AudioEngine {
  late AudioBackend _backend;
  late VoicePool _voicePool;
  late AudioBusGraph _busGraph;

  /// Creates an engine backed by the platform-appropriate [AudioBackend].
  AudioEngine() : _isInjected = false;

  /// Creates an engine with a pre-supplied [backend] — useful in tests.
  @visibleForTesting
  AudioEngine.withBackend(AudioBackend backend) : _isInjected = true {
    _backend = backend;
    _voicePool = VoicePool(backend: backend);
    _busGraph = AudioBusGraph(backend);
    _initialized = false;
  }

  /// True when the backend was injected via [AudioEngine.withBackend].
  final bool _isInjected;

  bool _initialized = false;

  /// Cached asset-path → sourceId. Only successful loads are inserted.
  final Map<String, String> _sourceCache = {};

  /// Tracked SFX clips, keyed by the opaque ID returned by [playSfx].
  final Map<String, AudioClip> _activeClips = {};

  /// Exposes active SFX clips for testing. Do not mutate.
  @visibleForTesting
  Map<String, AudioClip> get debugActiveClips => _activeClips;

  /// Currently playing music clip.
  AudioClip? _currentMusic;

  /// Volume levels per logical channel.
  final Map<AudioChannel, double> _channelVolumes = {
    AudioChannel.master: 1.0,
    AudioChannel.music: 1.0,
    AudioChannel.sfx: 1.0,
    AudioChannel.voice: 1.0,
    AudioChannel.ambient: 1.0,
  };

  bool _isMuted = false;
  double _rawMusicVolume = 1.0;

  /// True when a channel/master volume change is pending backend flush.
  bool _volumeDirty = false;

  /// Pending 3D source position updates flushed in [update()] — keyed by clipId.
  final Map<String, Audio3DPosition> _pendingSpatialUpdates = {};

  /// Pending listener update flushed in [update()].
  Audio3DListener? _pendingListener;

  int _sfxCounter = 0;

  bool get isMuted => _isMuted;

  bool get isMusicPlaying => _currentMusic?.isPlaying ?? false;

  // ── Lifecycle ──────────────────────────────────────────────────────────────

  /// Initialises the backend. Safe to call multiple times.
  ///
  /// When constructed via [AudioEngine.withBackend] the backend is already set;
  /// this method only calls [AudioBackend.initialize] and attaches the pool.
  Future<void> initialize() async {
    if (_initialized) return;

    // Only create a new backend when using the default constructor.
    if (!_isInjected) {
      _backend = createAudioBackend();
      _voicePool = VoicePool(backend: _backend);
      _busGraph = AudioBusGraph(_backend);
    }

    final ok = await _backend.initialize();
    if (!ok) {
      debugPrint('AudioEngine: backend initialization failed');
      return;
    }

    _voicePool.attach();

    for (final ch in AudioChannel.values) {
      // Master volume is controlled via setGlobalVolume, not a bus.
      if (ch != AudioChannel.master) {
        _busGraph.bus(ch.name);
      }
    }

    _initialized = true;
    debugPrint('AudioEngine: initialized (${_backend.runtimeType})');
  }

  /// Must be called from the game's `update(dt)` tick.
  ///
  /// - Prunes SFX clips that have ended naturally.
  /// - Flushes pending volume changes (dirty flag, at most one batch per tick).
  /// - Flushes pending 3D spatial updates.
  void update() {
    if (!_initialized) return;

    // Prune SFX clips that ended naturally; unregister their voice first
    // so the pool's tracking stays consistent.
    _activeClips.removeWhere((_, clip) {
      if (!clip.isPlaying && !clip.loop) {
        _voicePool.unregister(clip.activeVoiceId ?? '');
        return true;
      }
      return false;
    });

    if (_volumeDirty) {
      _flushVolumes();
      _volumeDirty = false;
    }

    if (_pendingListener != null) {
      _backend.setListener3D(_pendingListener!);
      _pendingListener = null;
    }

    if (_pendingSpatialUpdates.isNotEmpty) {
      for (final entry in _pendingSpatialUpdates.entries) {
        final voiceId = _activeClips[entry.key]?.activeVoiceId;
        if (voiceId != null) {
          _backend.setVoice3DPosition(voiceId, entry.value);
        }
      }
      _pendingSpatialUpdates.clear();
    }
  }

  Future<void> dispose() async {
    _activeClips.clear();
    _currentMusic = null;
    _sourceCache.clear();
    _pendingSpatialUpdates.clear();
    _pendingListener = null;

    // VoicePool.dispose() bulk-stops all tracked voices then tears down the
    // event subscription — no need to individually stop each clip.
    await _voicePool.dispose();
    _busGraph.dispose();
    await _backend.dispose();
    _initialized = false;
    debugPrint('AudioEngine: disposed');
  }

  // ── SFX ────────────────────────────────────────────────────────────────────

  /// Plays a one-shot (or looping) sound effect.
  ///
  /// Returns an opaque [id] that can be passed to [stopSfx] / [setSfxVolume].
  Future<String?> playSfx(
    String path, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    List<AudioEffect> effects = const [],
    Audio3DPosition? position3d,
  }) async {
    if (!_initialized && !await _lazyInit()) return null;

    try {
      final assetPath = _normalisePath(path);
      if (!_sourceCache.containsKey(assetPath)) {
        final id = await _backend.loadSource(assetPath);
        if (id != null) _sourceCache[assetPath] = id;
      }
      final sourceId = _sourceCache[assetPath];
      if (sourceId == null) {
        debugPrint(
          'AudioEngine: playSfx — could not load "$assetPath". '
          'Ensure the file exists and is listed in pubspec.yaml assets.',
        );
        return null;
      }

      final effectiveVol = volume * _effectiveVolume(AudioChannel.sfx);

      final voiceId = await _backend.playVoice(
        sourceId,
        volume: effectiveVol,
        loop: loop,
        pan: pan,
        pitch: pitch,
        speed: speed,
        busName: AudioChannel.sfx.name,
      );
      if (voiceId == null) {
        debugPrint(
          'AudioEngine: playSfx — playVoice returned null for source "$sourceId" ($assetPath). '
          'Check native logs for XAudio2 CreateSourceVoice errors.',
        );
        return null;
      }

      await _voicePool.register(voiceId);

      if (position3d != null) {
        await _backend.setVoice3DPosition(voiceId, position3d);
      }
      for (final fx in effects) {
        await _backend.setVoiceEffect(voiceId, fx);
      }

      final clipId = 'sfx_${++_sfxCounter}';
      final clip = AudioClip(
        id: clipId,
        path: path,
        channel: AudioChannel.sfx,
        volume: effectiveVol,
        rawVolume: volume,
        loop: loop,
        state: AudioState.playing,
      );
      clip.attachBackend(_backend);
      clip.injectIds(sourceId, voiceId);
      _activeClips[clipId] = clip;

      return clipId;
    } catch (e) {
      debugPrint('AudioEngine: playSfx error — $e');
      return null;
    }
  }

  Future<void> stopSfx(String id) async {
    final clip = _activeClips.remove(id);
    if (clip == null) return;
    _pendingSpatialUpdates.remove(id);
    _voicePool.unregister(clip.activeVoiceId ?? '');
    await clip.stop();
  }

  Future<void> stopAllSfx() async {
    final voiceIds = _activeClips.values
        .map((c) => c.activeVoiceId)
        .whereType<String>()
        .toList();
    // Unregister all from pool before clearing the map.
    for (final clip in _activeClips.values) {
      _voicePool.unregister(clip.activeVoiceId ?? '');
    }
    _activeClips.clear();
    _pendingSpatialUpdates.clear();
    if (voiceIds.isNotEmpty) await _backend.stopVoices(voiceIds);
  }

  Future<void> pauseSfx(String id) async {
    await _activeClips[id]?.pause();
  }

  Future<void> resumeSfx(String id) async {
    await _activeClips[id]?.resume();
  }

  Future<void> setSfxVolume(String id, double volume) async {
    final clip = _activeClips[id];
    if (clip == null) return;
    clip.rawVolume = volume;
    await clip.setVolume(volume * _effectiveVolume(AudioChannel.sfx));
  }

  /// Queues a 3D position update for a playing SFX voice.
  ///
  /// The update is batched and flushed on the next [update()] tick — O(1),
  /// no platform-channel call at the call site. Multiple calls for the same
  /// [id] within one tick are coalesced (last write wins).
  void updateSfxPosition(String id, Audio3DPosition position) {
    if (_activeClips.containsKey(id)) {
      _pendingSpatialUpdates[id] = position;
    }
  }

  // ── Music ──────────────────────────────────────────────────────────────────

  Future<void> playMusic(
    String path, {
    double volume = 1.0,
    bool loop = true,
    bool fadeIn = false,
    Duration fadeDuration = const Duration(seconds: 2),
  }) async {
    if (!_initialized && !await _lazyInit()) return;

    try {
      if (_currentMusic != null) {
        await stopMusic(
          fadeOut: true,
          fadeDuration: const Duration(seconds: 1),
        );
      }

      _rawMusicVolume = volume;
      final effectiveVol = volume * _effectiveVolume(AudioChannel.music);
      final assetPath = _normalisePath(path);

      if (!_sourceCache.containsKey(assetPath)) {
        final id = await _backend.loadSource(assetPath, stream: true);
        if (id != null) _sourceCache[assetPath] = id;
      }
      final sourceId = _sourceCache[assetPath];
      if (sourceId == null) {
        debugPrint(
          'AudioEngine: playMusic — could not load "$assetPath". '
          'Ensure the file exists and is listed in pubspec.yaml assets.',
        );
        return;
      }

      final startVol = fadeIn ? 0.0 : effectiveVol;
      final voiceId = await _backend.playVoice(
        sourceId,
        volume: startVol,
        loop: loop,
        busName: AudioChannel.music.name,
      );
      if (voiceId == null) {
        debugPrint(
          'AudioEngine: playMusic — playVoice returned null for source "$sourceId" ($assetPath). '
          'Check native logs for XAudio2 CreateSourceVoice errors.',
        );
        return;
      }

      await _backend.setVoiceProtected(voiceId, protect: true);
      await _voicePool.register(voiceId, protected: true);

      final clip = AudioClip(
        id: 'music',
        path: path,
        channel: AudioChannel.music,
        volume: effectiveVol,
        loop: loop,
        state: AudioState.playing,
      );
      clip.attachBackend(_backend);
      clip.injectIds(sourceId, voiceId);
      _currentMusic = clip;

      if (fadeIn) {
        await _backend.fadeVoiceVolume(voiceId, effectiveVol, fadeDuration);
      }
    } catch (e) {
      debugPrint('AudioEngine: playMusic error — $e');
    }
  }

  Future<void> pauseMusic() async => _currentMusic?.pause();

  Future<void> resumeMusic() async => _currentMusic?.resume();

  Future<void> stopMusic({
    bool fadeOut = false,
    Duration fadeDuration = const Duration(seconds: 1),
  }) async {
    final music = _currentMusic;
    if (music == null) return;

    // Clear immediately so a new track can start while the old one fades out.
    _currentMusic = null;

    if (fadeOut && music.activeVoiceId != null && _initialized) {
      await _backend.fadeVoiceVolume(music.activeVoiceId!, 0.0, fadeDuration);
      // Native backend owns the fade timeline. Schedule cleanup via Timer
      // so the Dart isolate is not blocked for the fade duration.
      Timer(fadeDuration, () async {
        _voicePool.unregister(music.activeVoiceId ?? '');
        await music.stop();
      });
    } else {
      _voicePool.unregister(music.activeVoiceId ?? '');
      await music.stop();
    }
  }

  // ── Volume & mute ──────────────────────────────────────────────────────────

  void setMasterVolume(double volume) {
    _channelVolumes[AudioChannel.master] = volume.clamp(0.0, 1.0);
    _volumeDirty = true;
    if (_initialized) {
      _backend.setGlobalVolume(_isMuted ? 0.0 : volume.clamp(0.0, 1.0));
    }
  }

  void setChannelVolume(AudioChannel channel, double volume) {
    _channelVolumes[channel] = volume.clamp(0.0, 1.0);
    _volumeDirty = true;
    if (_initialized && channel != AudioChannel.master) {
      _busGraph.bus(channel.name).setVolume(volume.clamp(0.0, 1.0));
    }
  }

  double getChannelVolume(AudioChannel channel) =>
      _channelVolumes[channel] ?? 1.0;

  void mute() {
    _isMuted = true;
    if (_initialized) _backend.setGlobalVolume(0.0);
  }

  void unmute() {
    _isMuted = false;
    if (_initialized) {
      _backend.setGlobalVolume(_channelVolumes[AudioChannel.master] ?? 1.0);
    }
  }

  void toggleMute() => _isMuted ? unmute() : mute();

  // ── 3D audio / listener ────────────────────────────────────────────────────

  /// Queues a listener update to be flushed on the next [update()] tick.
  /// Multiple calls within one frame are coalesced (last write wins).
  void setListener3D(Audio3DListener listener) {
    _pendingListener = listener;
  }

  // ── Source cache management ────────────────────────────────────────────────

  /// Unloads a previously cached source and releases its native memory.
  ///
  /// Call this for assets that are no longer needed (cutscene audio, etc.)
  /// to prevent unbounded [_sourceCache] growth over a long session.
  Future<void> unloadSource(String path) async {
    final assetPath = _normalisePath(path);
    final sourceId = _sourceCache.remove(assetPath);
    if (sourceId != null && _initialized) {
      await _backend.disposeSource(sourceId);
    }
  }

  /// Pre-loads [paths] into the source cache so the first play has no hitch.
  ///
  /// All loads run in parallel. Already-cached paths are silently skipped.
  /// Call before a scene begins to front-load IO on the loading screen.
  Future<void> preload(List<String> paths) async {
    if (!_initialized && !await _lazyInit()) return;
    await Future.wait(
      paths.map((p) async {
        final assetPath = _normalisePath(p);
        if (_sourceCache.containsKey(assetPath)) return;
        final id = await _backend.loadSource(assetPath);
        if (id != null) _sourceCache[assetPath] = id;
      }),
    );
  }

  /// Cancels any in-progress fade on the given SFX voice and snaps to its
  /// current volume. No-op if [id] is not tracked.
  Future<void> cancelFadeSfx(String id) async {
    final voiceId = _activeClips[id]?.activeVoiceId;
    if (voiceId == null) return;
    await _backend.cancelFade(voiceId);
  }

  /// Cancels any in-progress fade on the current music voice and snaps to its
  /// current volume. No-op when no music is playing.
  Future<void> cancelFadeMusic() async {
    final voiceId = _currentMusic?.activeVoiceId;
    if (voiceId == null) return;
    await _backend.cancelFade(voiceId);
  }

  // ── Bus access ─────────────────────────────────────────────────────────────

  AudioBusGraph get busGraph => _busGraph;

  /// Exposes the underlying [AudioBackend] for advanced use (e.g. [AudioStream]).
  AudioBackend get backend => _backend;

  /// Exposes the [VoicePool] so [AudioStream] can participate in eviction.
  VoicePool get voicePool => _voicePool;

  // ── Private helpers ────────────────────────────────────────────────────────

  Future<bool> _lazyInit() async {
    await initialize();
    return _initialized;
  }

  double _effectiveVolume(AudioChannel channel) {
    if (_isMuted) return 0.0;
    final master = _channelVolumes[AudioChannel.master] ?? 1.0;
    final ch = _channelVolumes[channel] ?? 1.0;
    return master * ch;
  }

  void _flushVolumes() {
    if (_currentMusic?.activeVoiceId case final vid?) {
      _backend.setVoiceVolume(
        vid,
        _rawMusicVolume * _effectiveVolume(AudioChannel.music),
      );
    }

    // Recompute from rawVolume (user-supplied) × current sfx effective volume
    // so that channel / master volume changes apply to already-playing SFX.
    final sfxEffective = _effectiveVolume(AudioChannel.sfx);
    final volumes = <String, double>{};
    for (final clip in _activeClips.values) {
      if (clip.activeVoiceId case final vid?) {
        volumes[vid] = clip.rawVolume * sfxEffective;
      }
    }
    if (volumes.isNotEmpty) _backend.setBulkVoiceVolumes(volumes);
  }

  /// [path] as an asset key. A bare path is taken to be under assets/; a
  /// package's asset (`packages/<name>/…`) is already a full key.
  String _normalisePath(String path) =>
      path.startsWith('assets/') || path.startsWith('packages/')
      ? path
      : 'assets/$path';
}
