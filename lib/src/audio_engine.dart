import 'dart:async';
import 'dart:math' as math;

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
///
/// 3-D sound is worked out here, the same for every platform: a sound
/// played with a `position3d` is placed relative to the listener
/// ([setListener3D]) by its [AudioSpatial] — volume by distance, pan by
/// direction, pitch by doppler, muffling by distance — and every [update]
/// sends what changed to the backend in one batch.
class AudioEngine {
  late AudioBackend _backend;
  late VoicePool _voicePool;
  late AudioBusGraph _busGraph;

  /// Creates an engine backed by the platform-appropriate [AudioBackend].
  AudioEngine() : _isInjected = false;

  /// Creates an engine with a pre-supplied [backend] — useful in tests.
  @visibleForTesting
  AudioEngine.withBackend(AudioBackend backend) : _isInjected = true {
    _attach(backend);
    _initialized = false;
  }

  void _attach(AudioBackend backend) {
    _backend = backend;
    _voicePool = VoicePool(backend: backend, onEvicted: _onVoiceGone);
    _busGraph = AudioBusGraph(backend);
  }

  /// True when the backend was injected via [AudioEngine.withBackend].
  final bool _isInjected;

  bool _initialized = false;

  /// Whether the backend refused to start (no audio plugin, say): a sound
  /// asked for later does not try again — [initialize] does.
  bool _initFailed = false;

  /// Cached asset-path → sourceId. Only successful loads are inserted.
  final Map<String, String> _sourceCache = {};

  /// Tracked SFX clips, keyed by the opaque ID returned by [playSfx].
  final Map<String, AudioClip> _activeClips = {};

  /// Which clip each playing SFX voice belongs to.
  final Map<String, String> _voiceClips = {};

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

  /// True when a channel volume change is pending backend flush.
  bool _volumeDirty = false;

  int _sfxCounter = 0;

  StreamSubscription<String>? _endedSub;

  // ── 3-D state ──────────────────────────────────────────────────────────────

  /// The 3-D sounds playing, keyed by clip ID.
  final Map<String, _SpatialVoice> _spatial = {};

  Audio3DListener _listener = const Audio3DListener();
  final _Motion _listenerMotion = _Motion();

  /// Wall-clock time between updates, for velocities, when [update] is not
  /// told the step.
  final Stopwatch _clock = Stopwatch();
  int _lastTickMicros = 0;

  /// The speed of sound for doppler, in world units per second: 343 for a
  /// world in metres. Set it to suit the world's scale.
  double speedOfSound = AudioSpatial.speedOfSoundInAir;

  /// Where the listener is and which way it faces, as last set by
  /// [setListener3D].
  Audio3DListener get listener => _listener;

  bool get isMuted => _isMuted;

  /// Whether the backend has started. Until then (on the web, until the
  /// first key or tap, when the engine defers it) a sound asked for starts
  /// the backend itself.
  bool get isInitialized => _initialized;

  bool get isMusicPlaying => _currentMusic?.isPlaying ?? false;

  // ── Lifecycle ──────────────────────────────────────────────────────────────

  /// Initialises the backend. Safe to call multiple times.
  ///
  /// When constructed via [AudioEngine.withBackend] the backend is already set;
  /// this method only calls [AudioBackend.initialize] and attaches the pool.
  Future<void> initialize() async {
    if (_initialized) return;

    // Only create a new backend when using the default constructor.
    if (!_isInjected) _attach(createAudioBackend());

    final ok = await _backend.initialize();
    if (!ok) {
      _initFailed = true;
      debugPrint('AudioEngine: backend initialization failed');
      return;
    }
    _initFailed = false;

    _voicePool.attach();
    _endedSub = _backend.voiceEndedStream.listen(_onVoiceGone);

    for (final ch in AudioChannel.values) {
      // Master volume is controlled via setGlobalVolume, not a bus.
      if (ch != AudioChannel.master) {
        _busGraph.bus(ch.name);
      }
    }

    // A volume or mute set before the backend was up.
    if (_globalVolume != 1.0) await _backend.setGlobalVolume(_globalVolume);

    _clock
      ..reset()
      ..start();
    _lastTickMicros = 0;
    _initialized = true;
    debugPrint('AudioEngine: initialized (${_backend.runtimeType})');
  }

  /// Must be called once per frame, from the game's tick.
  ///
  /// - Flushes pending channel-volume changes (at most one batch per tick).
  /// - Places every 3-D sound for where it and the listener are now, and
  ///   sends what changed to the backend in one batch.
  ///
  /// [dt] is the time since the last update, in seconds, for the velocities
  /// doppler needs; left out, the wall clock gives it.
  void update({double? dt}) {
    if (!_initialized) return;
    final measured = _tick();
    final step = dt ?? measured;

    if (_volumeDirty) {
      _flushVolumes();
      _volumeDirty = false;
    }

    _mixSpatial(step);
  }

  Future<void> dispose() async {
    await _endedSub?.cancel();
    _endedSub = null;
    _activeClips.clear();
    _voiceClips.clear();
    _spatial.clear();
    _currentMusic = null;
    _sourceCache.clear();
    _listenerMotion.reset();

    // VoicePool.dispose() bulk-stops all tracked voices then tears down the
    // event subscription — no need to individually stop each clip.
    await _voicePool.dispose();
    _busGraph.dispose();
    await _backend.dispose();
    _clock.stop();
    _initialized = false;
    debugPrint('AudioEngine: disposed');
  }

  // ── SFX ────────────────────────────────────────────────────────────────────

  /// Plays a one-shot (or looping) sound effect on [channel].
  ///
  /// With [position3d] the sound is placed in 3-D, heard from the listener
  /// by [spatial] — its pan comes from where it is, and [pan] is not used.
  /// Move it with [updateSfxPosition].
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
    AudioSpatial spatial = const AudioSpatial(),
    AudioChannel channel = AudioChannel.sfx,
  }) async {
    if (!_initialized && !await _lazyInit()) return null;

    try {
      final assetPath = _normalisePath(path);
      final sourceId = await _loadSource(assetPath);
      if (sourceId == null) {
        debugPrint(
          'AudioEngine: playSfx — could not load "$assetPath". '
          'Ensure the file exists and is listed in pubspec.yaml assets.',
        );
        return null;
      }

      var gain = volume * _effectiveVolume(channel);
      var voicePan = pan;
      var voicePitch = pitch;
      var lowPass = 0.0;
      _SpatialVoice? placed;
      if (position3d != null) {
        // Placed from the first sample: worked out before the voice starts.
        final mix = spatial.mix(
          listener: _listener,
          position: position3d,
          listenerVelocity: _listenerMotion.velocity,
          speedOfSound: speedOfSound,
        );
        gain *= mix.gain;
        voicePan = mix.pan;
        voicePitch = pitch * mix.pitch;
        lowPass = mix.lowPass;
        placed = _SpatialVoice(spatial, position3d, pitch)
          ..sent(gain, voicePan, voicePitch, lowPass);
      }

      final voiceId = await _backend.playVoice(
        sourceId,
        volume: gain,
        loop: loop,
        pan: voicePan,
        pitch: voicePitch,
        speed: speed,
        busName: channel.name,
        spatial: placed != null,
        lowPass: lowPass,
      );
      if (voiceId == null) {
        debugPrint(
          'AudioEngine: playSfx — playVoice returned null for source "$sourceId" ($assetPath). '
          'Check native logs for XAudio2 CreateSourceVoice errors.',
        );
        return null;
      }

      // Tracked before anything else awaits, so an early end finds it.
      final clipId = 'sfx_${++_sfxCounter}';
      final clip = AudioClip(
        id: clipId,
        path: path,
        channel: channel,
        volume: gain,
        rawVolume: volume,
        loop: loop,
        state: AudioState.playing,
      );
      clip.attachBackend(_backend);
      clip.injectIds(sourceId, voiceId);
      _activeClips[clipId] = clip;
      _voiceClips[voiceId] = clipId;
      if (placed != null) {
        placed.motion.track(position3d!, 0, speedOfSound);
        _spatial[clipId] = placed;
      }

      await _voicePool.register(voiceId);
      for (final fx in effects) {
        await _backend.setVoiceEffect(voiceId, fx);
      }

      return clipId;
    } catch (e) {
      debugPrint('AudioEngine: playSfx error — $e');
      return null;
    }
  }

  /// Whether the sound effect [id] is still there — playing or paused, not
  /// yet stopped and not played to its end.
  bool isSfxPlaying(String id) => _activeClips.containsKey(id);

  Future<void> stopSfx(String id) async {
    final clip = _activeClips.remove(id);
    if (clip == null) return;
    _spatial.remove(id);
    final voiceId = clip.activeVoiceId;
    if (voiceId != null) {
      _voiceClips.remove(voiceId);
      _voicePool.unregister(voiceId);
    }
    await clip.stop();
  }

  Future<void> stopAllSfx() async {
    final voiceIds = _activeClips.values
        .map((c) => c.activeVoiceId)
        .whereType<String>()
        .toList();
    // Unregister all from pool before clearing the map.
    for (final voiceId in voiceIds) {
      _voicePool.unregister(voiceId);
    }
    for (final clip in _activeClips.values) {
      clip.markEnded();
    }
    _activeClips.clear();
    _voiceClips.clear();
    _spatial.clear();
    if (voiceIds.isNotEmpty) await _backend.stopVoices(voiceIds);
  }

  Future<void> pauseSfx(String id) async {
    await _activeClips[id]?.pause();
  }

  Future<void> resumeSfx(String id) async {
    await _activeClips[id]?.resume();
  }

  /// Sets the volume of the sound effect [id], before its channel's volume
  /// (and, for a 3-D sound, its distance) scale it.
  Future<void> setSfxVolume(String id, double volume) async {
    final clip = _activeClips[id];
    if (clip == null) return;
    clip.rawVolume = volume;
    // A 3-D sound's volume goes out with its next placement.
    if (_spatial.containsKey(id)) return;
    await clip.setVolume(volume * _effectiveVolume(clip.channel));
  }

  /// Moves the 3-D sound effect [id] to [position].
  ///
  /// Nothing is sent here: the next [update] places every sound that moved,
  /// in one batch. Calls within one frame coalesce (the last one wins). A
  /// sound not played in 3-D is not moved.
  void updateSfxPosition(String id, Audio3DPosition position) {
    _spatial[id]?.position = position;
  }

  /// Changes how the 3-D sound effect [id] is heard with distance; applied
  /// at the next [update].
  void setSfxSpatial(String id, AudioSpatial spatial) {
    _spatial[id]?.spatial = spatial;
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

      final sourceId = await _loadSource(assetPath, stream: true);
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

      await _backend.setVoiceProtected(voiceId, protect: true);
      await _voicePool.register(voiceId, protected: true);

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

  /// The master volume; the backend applies it, once, to everything.
  void setMasterVolume(double volume) {
    _channelVolumes[AudioChannel.master] = volume.clamp(0.0, 1.0);
    if (_initialized) _backend.setGlobalVolume(_globalVolume);
  }

  void setChannelVolume(AudioChannel channel, double volume) {
    if (channel == AudioChannel.master) return setMasterVolume(volume);
    _channelVolumes[channel] = volume.clamp(0.0, 1.0);
    _volumeDirty = true;
    if (_initialized) {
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
    if (_initialized) _backend.setGlobalVolume(_globalVolume);
  }

  void toggleMute() => _isMuted ? unmute() : mute();

  // ── 3D audio / listener ────────────────────────────────────────────────────

  /// Moves the listener every 3-D sound is heard from. Applied at the next
  /// [update], with every sound placed for it; calls within one frame
  /// coalesce (the last one wins).
  void setListener3D(Audio3DListener listener) {
    _listener = listener;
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
    await Future.wait(paths.map((p) => _loadSource(_normalisePath(p))));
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
    if (_initFailed) return false;
    await initialize();
    return _initialized;
  }

  /// [assetPath]'s source, loaded once.
  Future<String?> _loadSource(String assetPath, {bool stream = false}) async {
    if (_sourceCache[assetPath] case final id?) return id;
    final id = await _backend.loadSource(assetPath, stream: stream);
    if (id != null) _sourceCache[assetPath] = id;
    return id;
  }

  /// A voice ended by itself, or was taken to make room: forget its clip.
  void _onVoiceGone(String voiceId) {
    final clipId = _voiceClips.remove(voiceId);
    if (clipId != null) {
      _spatial.remove(clipId);
      _activeClips.remove(clipId)?.markEnded();
    }
    final music = _currentMusic;
    if (music != null && music.activeVoiceId == voiceId) {
      _currentMusic = null;
      music.markEnded();
    }
  }

  /// Seconds since the last tick, by the wall clock.
  double _tick() {
    final now = _clock.elapsedMicroseconds;
    final step = (now - _lastTickMicros) / Duration.microsecondsPerSecond;
    _lastTickMicros = now;
    return step;
  }

  /// The master volume, or silence when muted — what the backend applies.
  double get _globalVolume =>
      _isMuted ? 0.0 : (_channelVolumes[AudioChannel.master] ?? 1.0);

  /// A channel's own volume. The master volume is not in it: the backend
  /// applies that once, to everything.
  double _effectiveVolume(AudioChannel channel) {
    if (channel == AudioChannel.master) return 1.0;
    return _channelVolumes[channel] ?? 1.0;
  }

  void _flushVolumes() {
    if (_currentMusic?.activeVoiceId case final vid?) {
      _backend.setVoiceVolume(
        vid,
        _rawMusicVolume * _effectiveVolume(AudioChannel.music),
      );
    }

    // Recompute from rawVolume (user-supplied) × the clip's channel volume,
    // so that channel changes apply to already-playing SFX. 3-D sounds get
    // theirs with their next placement.
    final volumes = <String, double>{};
    for (final MapEntry(key: id, value: clip) in _activeClips.entries) {
      if (_spatial.containsKey(id)) continue;
      if (clip.activeVoiceId case final vid?) {
        volumes[vid] = clip.rawVolume * _effectiveVolume(clip.channel);
      }
    }
    if (volumes.isNotEmpty) _backend.setBulkVoiceVolumes(volumes);
  }

  /// Places every 3-D sound for where it and the listener are now, and
  /// sends the ones that changed, all in one call.
  void _mixSpatial(double step) {
    _listenerMotion.track(_listener.position, step, speedOfSound);
    if (_spatial.isEmpty) return;
    final listenerVelocity = _listenerMotion.velocity;
    List<String>? ids;
    List<double>? values;
    for (final MapEntry(key: clipId, value: voice) in _spatial.entries) {
      final clip = _activeClips[clipId];
      final voiceId = clip?.activeVoiceId;
      if (clip == null || voiceId == null) continue;
      voice.motion.track(voice.position, step, speedOfSound);
      final mix = voice.spatial.mix(
        listener: _listener,
        position: voice.position,
        velocity: voice.motion.velocity,
        listenerVelocity: listenerVelocity,
        speedOfSound: speedOfSound,
      );
      final gain = clip.rawVolume * _effectiveVolume(clip.channel) * mix.gain;
      final pitch = voice.pitch * mix.pitch;
      if (!voice.differs(gain, mix.pan, pitch, mix.lowPass)) continue;
      voice.sent(gain, mix.pan, pitch, mix.lowPass);
      clip.volume = gain;
      (ids ??= []).add(voiceId);
      (values ??= []).addAll([gain, mix.pan, pitch, mix.lowPass]);
    }
    if (ids == null) return;
    unawaited(
      _backend.setVoiceMixes(ids, Float64List.fromList(values!)).catchError((
        Object e,
      ) {
        debugPrint('AudioEngine: setVoiceMixes failed — $e');
      }),
    );
  }

  /// [path] as an asset key. A bare path is taken to be under assets/; a
  /// package's asset (`packages/<name>/…`) is already a full key.
  String _normalisePath(String path) =>
      path.startsWith('assets/') || path.startsWith('packages/')
      ? path
      : 'assets/$path';
}

/// A playing 3-D sound: where it is, how it is heard, what was last sent.
class _SpatialVoice {
  _SpatialVoice(this.spatial, this.position, this.pitch);

  AudioSpatial spatial;
  Audio3DPosition position;

  /// The sound's own pitch, before doppler.
  final double pitch;

  final _Motion motion = _Motion();

  double _gain = -1, _pan = 0, _pitch = 1, _lowPass = 0;

  void sent(double gain, double pan, double pitch, double lowPass) {
    _gain = gain;
    _pan = pan;
    _pitch = pitch;
    _lowPass = lowPass;
  }

  /// Whether a mix is far enough from the last one sent to be heard as
  /// different.
  bool differs(double gain, double pan, double pitch, double lowPass) =>
      (gain - _gain).abs() > 0.002 ||
      (pan - _pan).abs() > 0.002 ||
      (pitch - _pitch).abs() > 0.0005 ||
      (lowPass == 0) != (_lowPass == 0) ||
      (lowPass - _lowPass).abs() > _lowPass * 0.01;
}

/// A point's velocity, from where it is at each update — smoothed, so an
/// uneven frame rate does not wobble the pitch.
class _Motion {
  static const double _smoothing = 0.08;

  double _x = 0, _y = 0, _z = 0;
  bool _seen = false;
  double _vx = 0, _vy = 0, _vz = 0;

  Audio3DPosition get velocity => Audio3DPosition(_vx, _vy, _vz);

  /// Takes [p] as where the point is [step] seconds after the last call.
  void track(Audio3DPosition p, double step, double speedOfSound) {
    if (_seen && step > 0) {
      final vx = (p.x - _x) / step;
      final vy = (p.y - _y) / step;
      final vz = (p.z - _z) / step;
      final limit = speedOfSound * 0.5;
      if (vx * vx + vy * vy + vz * vz > limit * limit) {
        // A jump — a respawn, a teleport — not a move: no doppler from it.
        _vx = _vy = _vz = 0;
      } else {
        final k = math.min(1.0, step / _smoothing);
        _vx += (vx - _vx) * k;
        _vy += (vy - _vy) * k;
        _vz += (vz - _vz) * k;
      }
    }
    if (step > 0 || !_seen) {
      _x = p.x;
      _y = p.y;
      _z = p.z;
      _seen = true;
    }
  }

  void reset() {
    _seen = false;
    _vx = _vy = _vz = 0;
  }
}
