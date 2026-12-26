import 'dart:async';

import 'package:flutter/foundation.dart';

import '../backend/audio_asset_key.dart';
import '../backend/audio_backend.dart';
import '../backend/audio_backend_factory.dart';
import '../backend/audio_effect.dart';
import '../spatial/audio_3d_listener.dart';
import '../spatial/audio_3d_position.dart';
import '../spatial/audio_3d_settings.dart';
import '../spatial/audio_3d_voice.dart';
import 'audio_channel.dart';
import 'audio_clip.dart';
import 'audio_state.dart';
import 'audio_stream.dart';
import 'clip_host.dart';
import 'voice_pool.dart';

/// A game's audio: sound effects, music, streams and 3-D sound, played by
/// the platform's own player (an [AudioBackend]).
///
/// Make one, call [update] once a frame, and [dispose] it when done. The
/// first sound asked for starts the backend if [initialize] has not.
///
/// 3-D sound is worked out here, the same for every platform: a sound
/// played with a `position3D` is placed relative to the listener
/// ([setListener3D]) by its [Audio3DSettings] (volume by distance, pan by
/// direction, pitch by doppler, muffling by distance) and every [update]
/// sends what changed to the backend in one batch.
///
/// The native player is one per process: one engine plays at a time. An
/// engine initialized while another plays takes the player over, and the
/// other goes silent.
class AudioEngine {
  /// An engine on this platform's player (`createAudioBackend`), started by
  /// [initialize] or by the first sound asked for.
  AudioEngine() : _given = null;

  /// An engine playing through [backend]: another player, or one for tests.
  AudioEngine.withBackend(AudioBackend backend) : _given = backend;

  final AudioBackend? _given;
  AudioBackend? _backend;
  VoicePool? _pool;
  StreamSubscription<String>? _endedSub;
  late final ClipHost _host = _EngineClipHost(this);

  /// The [initialize] in flight, which a second call waits for.
  Future<void>? _starting;

  /// Bumped by [dispose]: a start that finds it changed has been undone.
  int _lifetime = 0;

  bool _initialized = false;

  /// Whether the backend refused to start (no audio plugin, say): a sound
  /// asked for later does not try again; [initialize] does.
  bool _initFailed = false;

  /// Source IDs by asset key and kind: decoded (sound effects) and streamed
  /// (music) apart, so a path played both ways has one of each. Only
  /// successful loads are cached.
  final Map<_SourceKey, String> _sourceCache = {};

  /// When each source was last asked for, on [_clock].
  final Map<_SourceKey, Duration> _sourceUsed = {};

  /// The loads in flight, by the same key: a second ask for a source still
  /// loading waits for that load, rather than loading another copy.
  final Map<_SourceKey, Future<String?>> _sourceLoads = {};

  /// Every clip with a voice (sound effects, music, a track fading out,
  /// streams), by voice ID.
  final Map<String, AudioClip> _byVoice = {};

  /// The sound effects, by the ID [playSfx] returned.
  final Map<String, AudioClip> _sfx = {};

  /// The 3-D sound effects, by the ID [playSfx] returned.
  final Map<String, AudioClip> _placed = {};

  /// The music [playMusic] started.
  AudioClip? _music;

  /// Bumped by each [playMusic] and [stopMusic]: a [playMusic] that finds it
  /// changed after an await gives up, and stops the voice it made.
  int _musicGeneration = 0;

  /// The streams [openStream] made, until they are disposed.
  final Set<AudioStream> _streams = {};

  /// Timers that stop a track once it has faded out; cancelled by
  /// [dispose].
  final Set<Timer> _timers = {};

  /// Volume levels per channel.
  final Map<AudioChannel, double> _channelVolumes = {
    AudioChannel.master: 1.0,
    AudioChannel.music: 1.0,
    AudioChannel.sfx: 1.0,
    AudioChannel.voice: 1.0,
    AudioChannel.ambient: 1.0,
  };

  bool _isMuted = false;

  /// Whether a channel volume changed since the last [update].
  bool _volumeDirty = false;

  int _sfxCounter = 0;

  // ── 3-D state ──────────────────────────────────────────────────────────────

  Audio3DListener _listener = const Audio3DListener();
  final Audio3DMotion _listenerMotion = Audio3DMotion();

  /// One frame's batch for [AudioBackend.setVoiceMixes], kept from frame to
  /// frame.
  final List<String> _mixIds = [];
  Float64List _mixValues = Float64List(16 * AudioBackend.mixStride);

  /// Time since [initialize], for velocities when [update] is not told the
  /// step, and for fades.
  final Stopwatch _clock = Stopwatch();
  int _lastTickMicros = 0;

  /// The speed of sound for doppler, in world units per second: 343 for a
  /// world in metres. Set it to suit the world's scale.
  double speedOfSound = Audio3DSettings.speedOfSoundInAir;

  /// Where the listener is and which way it faces, as last set by
  /// [setListener3D].
  Audio3DListener get listener => _listener;

  /// Whether [mute] silenced everything.
  bool get isMuted => _isMuted;

  /// Whether the backend has started. Until then (on the web, until the
  /// first key or tap, when the engine defers it) a sound asked for starts
  /// the backend itself.
  bool get isInitialized => _initialized;

  /// Whether [initialize] is under way: a sound asked for now plays once
  /// the backend has started.
  bool get isStarting => _starting != null;

  /// Whether the music [playMusic] started is playing (not paused).
  bool get isMusicPlaying => _music?.isPlaying ?? false;

  /// The player this engine plays through: the one given to
  /// [AudioEngine.withBackend], or this platform's.
  AudioBackend get backend => _backend ??= _given ?? createAudioBackend();

  /// The sound effects there now, playing or paused: each one's ID and the
  /// asset it plays, as [playSfx] was given it.
  @visibleForTesting
  Map<String, String> get debugActiveSfx => {
    for (final MapEntry(key: id, value: clip) in _sfx.entries) id: clip.path,
  };

  /// The backend's voice of the sound effect [id], while it has one.
  @visibleForTesting
  String? debugVoiceOf(String id) => _sfx[id]?.voiceId;

  // ── Lifecycle ──────────────────────────────────────────────────────────────

  /// Starts the backend. Safe to call more than once, and while a call is
  /// still running.
  Future<void> initialize() {
    if (_initialized) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    final lifetime = _lifetime;
    final backend = _backend ??= _given ?? createAudioBackend();
    final ok = await backend.initialize();
    // Disposed while it started: dispose has let the backend go.
    if (lifetime != _lifetime) return;
    if (!ok) {
      _initFailed = true;
      debugPrint('AudioEngine: backend initialization failed');
      return;
    }
    _initFailed = false;
    _pool = VoicePool(backend: backend, onEvicted: _onVoiceGone)..attach();
    _endedSub = backend.voiceEndedStream.listen(_onVoiceGone);
    _clock
      ..reset()
      ..start();
    _lastTickMicros = 0;
    _initialized = true;
    // A volume or mute set before the backend was up.
    if (_globalVolume != 1.0) await backend.setGlobalVolume(_globalVolume);
  }

  /// Once per frame, from the game's tick:
  /// - applies channel-volume changes (at most one batch per frame);
  /// - places every 3-D sound for where it and the listener are now, and
  ///   sends what changed to the backend in one batch.
  ///
  /// [dt] is the time since the last update, in seconds, for the velocities
  /// doppler needs; left out, the wall clock gives it.
  void update({double? dt}) {
    if (!_initialized) return;
    final measured = _tick();
    final step = dt ?? measured;
    if (_volumeDirty) {
      _volumeDirty = false;
      _flushVolumes();
    }
    _mixSpatial(step);
  }

  /// Stops every sound, lets go of every source and stream, and stops the
  /// backend. Safe before [initialize], and more than once; [initialize]
  /// starts afresh afterwards.
  Future<void> dispose() async {
    _lifetime++;
    _musicGeneration++;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    final ended = _endedSub;
    _endedSub = null;
    for (final clip in _byVoice.values) {
      clip.markEnded();
    }
    _byVoice.clear();
    _sfx.clear();
    _placed.clear();
    _music = null;
    for (final stream in _streams) {
      stream.close();
    }
    _streams.clear();
    _sourceCache.clear();
    _sourceUsed.clear();
    _sourceLoads.clear();
    _listenerMotion.reset();
    final pool = _pool;
    final backend = _backend;
    _pool = null;
    _backend = null;
    _starting = null;
    _initialized = false;
    _initFailed = false;
    _clock.stop();

    // A cancel takes effect at once; its future only reports it.
    unawaited(ended?.cancel());
    // The pool stops every voice it holds, in one call.
    await pool?.dispose();
    await backend?.dispose();
  }

  // ── SFX ────────────────────────────────────────────────────────────────────

  /// Plays a one-shot (or [loop]ing) sound effect on [channel], and
  /// returns its ID for [stopSfx], [setSfxVolume] and the rest; null when
  /// it could not play.
  ///
  /// With [position3D] the sound is placed in 3-D, heard from the listener
  /// by [settings3D]: its pan comes from where it is, and [pan] is not
  /// used. Move it with [updateSfxPosition].
  ///
  /// [effects] are applied in order (see [AudioEffectType] for which each
  /// platform does). An effect the platform refuses is left out; the sound
  /// plays on.
  Future<String?> playSfx(
    String path, {
    double volume = 1.0,
    bool loop = false,
    double pan = 0.0,
    double pitch = 1.0,
    double speed = 1.0,
    List<AudioEffect> effects = const [],
    Audio3DPosition? position3D,
    Audio3DSettings settings3D = const Audio3DSettings(),
    AudioChannel channel = AudioChannel.sfx,
  }) async {
    if (!_initialized && !await _lazyInit()) return null;

    try {
      final assetPath = audioAssetKey(path);
      final sourceId = await _loadSource(assetPath);
      if (sourceId == null) {
        debugPrint(
          'AudioEngine: playSfx could not load "$assetPath". '
          'Ensure the file exists and is listed in pubspec.yaml assets.',
        );
        return null;
      }

      var gain = volume * _channelVolume(channel);
      var voicePan = pan;
      var voicePitch = pitch;
      var lowPass = 0.0;
      Audio3DVoice? placed;
      if (position3D != null) {
        // Placed from the first sample: worked out before the voice starts.
        placed = Audio3DVoice(settings3D, position3D, pitch);
        final mix = placed.mix;
        _mix(placed, position3D);
        gain *= mix.gain;
        voicePan = mix.pan;
        voicePitch = pitch * mix.pitch;
        lowPass = mix.lowPass;
        placed
          ..sent(gain, voicePan, voicePitch, lowPass)
          ..motion.track(position3D, 0, speedOfSound);
      }

      final id = 'sfx_${++_sfxCounter}';
      final clip = await _startClip(
        sourceId,
        id: id,
        path: path,
        channel: channel,
        rawVolume: volume,
        loop: loop,
        startVolume: gain,
        pan: voicePan,
        pitch: voicePitch,
        speed: speed,
        placement: placed,
        lowPass: lowPass,
        onStarted: (clip) {
          _sfx[id] = clip;
          if (placed != null) _placed[id] = clip;
        },
      );
      if (clip == null) {
        debugPrint(
          'AudioEngine: playSfx could not start a voice of "$assetPath"',
        );
        return null;
      }

      if (effects.isNotEmpty && clip.voiceId != null) {
        try {
          await _backend!.setVoiceEffects(clip.voiceId!, effects);
        } catch (e) {
          // The voice plays, and is the caller's to stop: an effect the
          // platform refuses costs the effect only.
          debugPrint('AudioEngine: playSfx effects not applied: $e');
        }
      }
      return id;
    } catch (e) {
      debugPrint('AudioEngine: playSfx error: $e');
      return null;
    }
  }

  /// Whether the sound effect [id] is still there: playing or paused, not
  /// yet stopped and not played to its end.
  bool isSfxPlaying(String id) => _sfx.containsKey(id);

  /// Stops the sound effect [id].
  Future<void> stopSfx(String id) async {
    final clip = _sfx[id];
    if (clip != null) await _stopClip(clip);
  }

  /// Stops every sound effect, in one call.
  Future<void> stopAllSfx() async {
    final voiceIds = <String>[];
    for (final clip in _sfx.values.toList()) {
      final voiceId = clip.voiceId;
      _forget(clip);
      if (voiceId != null) voiceIds.add(voiceId);
    }
    if (voiceIds.isNotEmpty && _initialized) {
      await _backend!.stopVoices(voiceIds);
    }
  }

  /// Pauses the sound effect [id], keeping its place.
  Future<void> pauseSfx(String id) async {
    final clip = _sfx[id];
    if (clip != null) await _pauseClip(clip);
  }

  /// Resumes the sound effect [id] from where it was paused.
  Future<void> resumeSfx(String id) async {
    final clip = _sfx[id];
    if (clip != null) await _resumeClip(clip);
  }

  /// Sets the volume of the sound effect [id], before its channel's volume
  /// (and, for a 3-D sound, its distance) scale it.
  Future<void> setSfxVolume(String id, double volume) async {
    final clip = _sfx[id];
    if (clip == null) return;
    // A 3-D sound's volume goes out with its next placement.
    if (clip.placement != null) {
      clip.rawVolume = volume;
      return;
    }
    await _setClipVolume(clip, volume);
  }

  /// Sets the pitch of the sound effect [id] while it plays: 1 as recorded,
  /// 2 an octave up. An engine note follows its rpm this way.
  Future<void> setSfxPitch(String id, double pitch) async {
    final voiceId = _sfx[id]?.voiceId;
    if (voiceId == null || !pitch.isFinite || pitch <= 0) return;
    await _backend!.setVoicePitch(voiceId, pitch);
  }

  /// Sets how fast the sound effect [id] plays while it plays: 1 as
  /// recorded.
  Future<void> setSfxSpeed(String id, double speed) async {
    final voiceId = _sfx[id]?.voiceId;
    if (voiceId == null || !speed.isFinite || speed <= 0) return;
    await _backend!.setVoiceSpeed(voiceId, speed);
  }

  /// Sets the effects of the sound effect [id], in order, in place of the
  /// ones it had; an empty list takes them off.
  Future<void> setSfxEffects(String id, List<AudioEffect> effects) async {
    final voiceId = _sfx[id]?.voiceId;
    if (voiceId == null) return;
    await _backend!.setVoiceEffects(voiceId, effects);
  }

  /// Moves the 3-D sound effect [id] to [position].
  ///
  /// Nothing is sent here: the next [update] places every sound that moved,
  /// in one batch. Calls within one frame coalesce (the last one wins). A
  /// sound not played in 3-D is not moved.
  void updateSfxPosition(String id, Audio3DPosition position) {
    _placed[id]?.placement?.position = position;
  }

  /// Changes how the 3-D sound effect [id] is heard with distance; applied
  /// at the next [update].
  void setSfx3DSettings(String id, Audio3DSettings settings) {
    _placed[id]?.placement?.settings = settings;
  }

  /// Stops a fade running on the sound effect [id], at the volume it has
  /// reached.
  Future<void> cancelFadeSfx(String id) async {
    final clip = _sfx[id];
    final voiceId = clip?.voiceId;
    if (clip == null || voiceId == null) return;
    clip.fadeTarget = null;
    await _backend!.cancelFade(voiceId);
  }

  // ── Music ──────────────────────────────────────────────────────────────────

  /// Plays [path] as the music, [loop]ing unless told not to, at [volume]
  /// (fading in over [fadeDuration] with [fadeIn]). The music playing
  /// before fades out over a second.
  ///
  /// Of calls that overlap, the last one wins: an earlier one still loading
  /// gives up, and a [stopMusic] made while one loads stops it.
  Future<void> playMusic(
    String path, {
    double volume = 1.0,
    bool loop = true,
    bool fadeIn = false,
    Duration fadeDuration = const Duration(seconds: 2),
  }) async {
    final generation = ++_musicGeneration;
    // The track playing makes way now.
    unawaited(
      _endMusic(fadeOut: true, fadeDuration: const Duration(seconds: 1)),
    );
    if (!_initialized && !await _lazyInit()) return;
    if (generation != _musicGeneration) return;

    try {
      final assetPath = audioAssetKey(path);
      final sourceId = await _loadSource(assetPath, stream: true);
      if (sourceId == null) {
        debugPrint(
          'AudioEngine: playMusic could not load "$assetPath". '
          'Ensure the file exists and is listed in pubspec.yaml assets.',
        );
        return;
      }
      if (generation != _musicGeneration) return;

      final clip = await _startClip(
        sourceId,
        id: 'music',
        path: path,
        channel: AudioChannel.music,
        rawVolume: volume,
        loop: loop,
        protected: true,
        startVolume: fadeIn ? 0.0 : null,
      );
      if (clip == null) {
        debugPrint(
          'AudioEngine: playMusic could not start a voice of "$assetPath"',
        );
        return;
      }
      if (generation != _musicGeneration) {
        // Another playMusic, or a stopMusic, came while this one started.
        await _stopClip(clip);
        return;
      }
      _music = clip;
      if (fadeIn) await _fadeClip(clip, volume, fadeDuration);
    } catch (e) {
      debugPrint('AudioEngine: playMusic error: $e');
    }
  }

  /// Pauses the music, keeping its place.
  Future<void> pauseMusic() async {
    final music = _music;
    if (music != null) await _pauseClip(music);
  }

  /// Resumes the music from where it was paused.
  Future<void> resumeMusic() async {
    final music = _music;
    if (music != null) await _resumeClip(music);
  }

  /// Stops the music, at once or (with [fadeOut]) fading over
  /// [fadeDuration]. A [playMusic] still loading gives up.
  Future<void> stopMusic({
    bool fadeOut = false,
    Duration fadeDuration = const Duration(seconds: 1),
  }) async {
    _musicGeneration++;
    await _endMusic(fadeOut: fadeOut, fadeDuration: fadeDuration);
  }

  /// Stops a fade running on the music, at the volume it has reached.
  Future<void> cancelFadeMusic() async {
    final music = _music;
    final voiceId = music?.voiceId;
    if (music == null || voiceId == null) return;
    music.fadeTarget = null;
    await _backend!.cancelFade(voiceId);
  }

  // ── Streams ────────────────────────────────────────────────────────────────

  /// Opens [path] as a stream on [channel]: a long sound read as it plays.
  /// Null when it cannot be loaded. See [AudioStream].
  Future<AudioStream?> openStream(
    String path, {
    AudioChannel channel = AudioChannel.music,
  }) async {
    if (!_initialized && !await _lazyInit()) return null;
    final backend = _backend!;
    final lifetime = _lifetime;
    final assetPath = audioAssetKey(path);
    final sourceId = await backend.loadSource(assetPath, stream: true);
    if (sourceId == null) {
      debugPrint('AudioEngine: openStream could not load "$assetPath"');
      return null;
    }
    if (lifetime != _lifetime) return null;
    final stream = AudioStream(
      _host,
      path: path,
      channel: channel,
      sourceId: sourceId,
    );
    _streams.add(stream);
    return stream;
  }

  // ── Volume & mute ──────────────────────────────────────────────────────────

  /// The master volume, 0..1; the backend applies it, once, to everything.
  void setMasterVolume(double volume) {
    _channelVolumes[AudioChannel.master] = volume.clamp(0.0, 1.0);
    if (_initialized) unawaited(_backend!.setGlobalVolume(_globalVolume));
  }

  /// Sets [channel]'s volume, 0..1. Sounds playing on it follow at the next
  /// [update]; a fade running on one keeps going, to its target at the new
  /// volume.
  void setChannelVolume(AudioChannel channel, double volume) {
    if (channel == AudioChannel.master) return setMasterVolume(volume);
    _channelVolumes[channel] = volume.clamp(0.0, 1.0);
    _volumeDirty = true;
  }

  /// [channel]'s volume, 0..1.
  double getChannelVolume(AudioChannel channel) =>
      _channelVolumes[channel] ?? 1.0;

  /// Silences everything, keeping every volume for [unmute].
  void mute() {
    _isMuted = true;
    if (_initialized) unawaited(_backend!.setGlobalVolume(0.0));
  }

  /// Undoes [mute].
  void unmute() {
    _isMuted = false;
    if (_initialized) unawaited(_backend!.setGlobalVolume(_globalVolume));
  }

  /// [mute]s, or [unmute]s when muted.
  void toggleMute() => _isMuted ? unmute() : mute();

  // ── 3-D listener ───────────────────────────────────────────────────────────

  /// Moves the listener every 3-D sound is heard from. Applied at the next
  /// [update], with every sound placed for it; calls within one frame
  /// coalesce (the last one wins).
  void setListener3D(Audio3DListener listener) {
    _listener = listener;
  }

  /// The world moved back by ([x], [y], [z]) — a game's floating origin
  /// shifted: every placed sound, the listener, and where each was (their
  /// doppler) moved with it, so nothing jumps or bends in pitch.
  void shiftOrigin(double x, double y, double z) {
    Audio3DPosition moved(Audio3DPosition p) =>
        Audio3DPosition(p.x - x, p.y - y, p.z - z);
    for (final clip in _placed.values) {
      final voice = clip.placement;
      if (voice == null) continue;
      voice
        ..position = moved(voice.position)
        ..motion.shift(x, y, z);
    }
    _listener = Audio3DListener(
      position: moved(_listener.position),
      forward: _listener.forward,
      up: _listener.up,
    );
    _listenerMotion.shift(x, y, z);
  }

  // ── Sources ────────────────────────────────────────────────────────────────

  /// Lets go of the sources loaded for [path] (decoded for sound effects,
  /// streamed for music, or both), freeing their memory. Voices playing
  /// them play on to their end; the next sound of [path] loads it again.
  /// A stream [openStream] made keeps its own source until it is disposed.
  ///
  /// Call it for assets no longer needed (a cutscene's, say), so a long
  /// session does not keep every sound it ever played.
  Future<void> unloadSource(String path) async {
    final asset = audioAssetKey(path);
    await _dropSources([
      for (final stream in const [false, true]) (asset: asset, stream: stream),
    ]);
  }

  Future<void> _dropSources(List<_SourceKey> keys) async {
    final sourceIds = [for (final key in keys) ?_sourceCache.remove(key)];
    keys.forEach(_sourceUsed.remove);
    final backend = _backend;
    if (sourceIds.isEmpty || backend == null || !_initialized) return;
    await Future.wait(sourceIds.map(backend.disposeSource));
  }

  /// What is loaded now, in no particular order: what each sound holds in
  /// memory, whether it plays and how long ago it was last asked for.
  List<AudioSourceInfo> get sources {
    final backend = _backend;
    final sizes = backend is AudioSourceSizes
        ? backend as AudioSourceSizes
        : null;
    final playing = _playingAssets;
    final now = _clock.elapsed;
    return [
      for (final MapEntry(:key, value: id) in _sourceCache.entries)
        AudioSourceInfo(
          path: key.asset,
          stream: key.stream,
          bytes: key.stream ? 0 : sizes?.bytesOf(id),
          idle: now - (_sourceUsed[key] ?? Duration.zero),
          playing: playing.contains(key.asset),
        ),
    ];
  }

  Set<String> get _playingAssets => {
    for (final clip in _byVoice.values) audioAssetKey(clip.path),
  };

  /// Lets go of decoded sounds nothing plays and nobody asked for within
  /// [idle], those unused longest first, until about [bytes] are free (all
  /// of them when null). The next sound of one loads it again. Returns the
  /// bytes let go of, as far as the platform tells sizes: a sound of an
  /// unknown size counts as none.
  int unloadUnused({int? bytes, Duration idle = const Duration(seconds: 30)}) {
    final unused = [
      for (final s in sources)
        if (!s.stream && !s.playing && s.idle >= idle) s,
    ]..sort((a, b) => b.idle.compareTo(a.idle));
    final keys = <_SourceKey>[];
    var freed = 0;
    for (final s in unused) {
      if (bytes != null && freed >= bytes) break;
      keys.add((asset: s.path, stream: false));
      freed += s.bytes ?? 0;
    }
    if (keys.isNotEmpty) unawaited(_dropSources(keys));
    return freed;
  }

  /// Loads [paths] ahead of their first sound, all at once; ones already
  /// loaded are skipped. Call it on a loading screen.
  Future<void> preload(List<String> paths) async {
    if (!_initialized && !await _lazyInit()) return;
    await Future.wait(paths.map((p) => _loadSource(audioAssetKey(p))));
  }

  // ── Clips ──────────────────────────────────────────────────────────────────

  Future<bool> _lazyInit() async {
    if (_initFailed) return false;
    await initialize();
    return _initialized;
  }

  /// [assetPath]'s source of the kind asked for ([stream]ed, or decoded),
  /// loaded once: asks that overlap share one load.
  Future<String?> _loadSource(String assetPath, {bool stream = false}) async {
    final key = (asset: assetPath, stream: stream);
    _sourceUsed[key] = _clock.elapsed;
    if (_sourceCache[key] case final id?) return id;
    final lifetime = _lifetime;
    final loading = _sourceLoads[key] ??= _backend!.loadSource(
      assetPath,
      stream: stream,
    );
    final String? id;
    try {
      id = await loading;
    } finally {
      if (identical(_sourceLoads[key], loading)) _sourceLoads.remove(key);
    }
    if (lifetime != _lifetime) return null;
    if (id != null) _sourceCache[key] = id;
    return id;
  }

  /// Starts a voice of [sourceId] and makes it a clip: known by its voice
  /// (and, through [onStarted], wherever the caller keeps it) before
  /// anything else awaits, so an early end finds it.
  Future<AudioClip?> _startClip(
    String sourceId, {
    required String id,
    required String path,
    required AudioChannel channel,
    required double rawVolume,
    required bool loop,
    bool protected = false,
    double? startVolume,
    double pan = 0,
    double pitch = 1,
    double speed = 1,
    Audio3DVoice? placement,
    double lowPass = 0,
    void Function(AudioClip clip)? onStarted,
  }) async {
    if (!_initialized) return null;
    final backend = _backend!;
    final lifetime = _lifetime;
    final voiceId = await backend.playVoice(
      sourceId,
      volume: startVolume ?? rawVolume * _channelVolume(channel),
      loop: loop,
      pan: pan,
      pitch: pitch,
      speed: speed,
      spatial: placement != null,
      lowPass: lowPass,
    );
    if (voiceId == null) return null;
    if (lifetime != _lifetime) {
      // Disposed while it started: the backend that played it has gone.
      return null;
    }
    final clip = AudioClip(
      id: id,
      path: path,
      channel: channel,
      voiceId: voiceId,
      rawVolume: rawVolume,
      placement: placement,
    );
    _byVoice[voiceId] = clip;
    onStarted?.call(clip);
    if (protected) {
      unawaited(backend.setVoiceProtected(voiceId, protect: true));
    }
    await _pool!.register(voiceId, protected: protected);
    return clip;
  }

  /// Takes [clip] out of everything that tracks it.
  void _forget(AudioClip clip) {
    final voiceId = clip.voiceId;
    if (voiceId != null) {
      _byVoice.remove(voiceId);
      _pool?.unregister(voiceId);
    }
    if (identical(_sfx[clip.id], clip)) _sfx.remove(clip.id);
    if (identical(_placed[clip.id], clip)) _placed.remove(clip.id);
    if (identical(_music, clip)) _music = null;
    clip.markEnded();
  }

  Future<void> _stopClip(AudioClip clip) async {
    final voiceId = clip.voiceId;
    _forget(clip);
    if (voiceId != null && _initialized) await _backend!.stopVoice(voiceId);
  }

  Future<void> _pauseClip(AudioClip clip) async {
    final voiceId = clip.voiceId;
    if (voiceId == null || !_initialized) return;
    clip.state = AudioState.paused;
    await _backend!.pauseVoice(voiceId);
  }

  Future<void> _resumeClip(AudioClip clip) async {
    final voiceId = clip.voiceId;
    if (voiceId == null || !_initialized) return;
    clip.state = AudioState.playing;
    await _backend!.resumeVoice(voiceId);
  }

  Future<void> _setClipVolume(AudioClip clip, double rawVolume) async {
    clip
      ..rawVolume = rawVolume
      ..fadeTarget = null;
    final voiceId = clip.voiceId;
    if (voiceId == null || !_initialized) return;
    await _backend!.setVoiceVolume(
      voiceId,
      rawVolume * _channelVolume(clip.channel),
    );
  }

  /// Fades [clip]'s own volume to [rawTarget]: the backend runs the fade,
  /// and the engine keeps its target and end, so a channel change made
  /// while it runs sends it on to the target at the new volume.
  Future<void> _fadeClip(
    AudioClip clip,
    double rawTarget,
    Duration duration,
  ) async {
    final voiceId = clip.voiceId;
    if (voiceId == null || !_initialized) return;
    clip
      ..rawVolume = rawTarget
      ..fadeTarget = rawTarget
      ..fadeEndMicros = _clock.elapsedMicroseconds + duration.inMicroseconds;
    await _backend!.fadeVoiceVolume(
      voiceId,
      rawTarget * _channelVolume(clip.channel),
      duration,
    );
  }

  /// Lets the music go: at once, or fading out and then stopped.
  Future<void> _endMusic({
    required bool fadeOut,
    required Duration fadeDuration,
  }) async {
    final music = _music;
    _music = null;
    if (music == null || !music.isAlive) return;
    if (!fadeOut || !_initialized) return _stopClip(music);
    late final Timer timer;
    timer = Timer(fadeDuration, () {
      _timers.remove(timer);
      unawaited(_stopClip(music));
    });
    _timers.add(timer);
    await _fadeClip(music, 0, fadeDuration);
  }

  /// A voice ended by itself, or was taken to make room: forget its clip.
  void _onVoiceGone(String voiceId) {
    final clip = _byVoice[voiceId];
    if (clip != null) _forget(clip);
  }

  // ── Volumes ────────────────────────────────────────────────────────────────

  /// Seconds since the last tick, by the wall clock.
  double _tick() {
    final now = _clock.elapsedMicroseconds;
    final step = (now - _lastTickMicros) / Duration.microsecondsPerSecond;
    _lastTickMicros = now;
    return step;
  }

  /// The master volume, or silence when muted: what the backend applies.
  double get _globalVolume =>
      _isMuted ? 0.0 : (_channelVolumes[AudioChannel.master] ?? 1.0);

  /// A channel's own volume. The master volume is not in it: the backend
  /// applies that once, to everything.
  double _channelVolume(AudioChannel channel) {
    if (channel == AudioChannel.master) return 1.0;
    return _channelVolumes[channel] ?? 1.0;
  }

  /// Sends every 2-D voice its volume at the channel volumes now. A voice
  /// fading is sent on to its target at the new volume, over the time its
  /// fade has left; 3-D sounds get theirs with their next placement.
  void _flushVolumes() {
    final backend = _backend!;
    final now = _clock.elapsedMicroseconds;
    final volumes = <String, double>{};
    for (final MapEntry(key: voiceId, value: clip) in _byVoice.entries) {
      if (clip.placement != null) continue;
      final channel = _channelVolume(clip.channel);
      if (clip.fadeTarget case final target?) {
        final left = clip.fadeEndMicros - now;
        if (left > 0) {
          unawaited(
            backend.fadeVoiceVolume(
              voiceId,
              target * channel,
              Duration(microseconds: left),
            ),
          );
          continue;
        }
        clip.fadeTarget = null;
      }
      volumes[voiceId] = clip.rawVolume * channel;
    }
    if (volumes.isNotEmpty) unawaited(backend.setBulkVoiceVolumes(volumes));
  }

  // ── 3-D ────────────────────────────────────────────────────────────────────

  /// Works out [voice]'s mix at [position] into `voice.mix`.
  void _mix(Audio3DVoice voice, Audio3DPosition position) {
    final listener = _listenerMotion;
    voice.settings.mixInto(
      voice.mix,
      listener: _listener,
      x: position.x,
      y: position.y,
      z: position.z,
      vx: voice.motion.vx,
      vy: voice.motion.vy,
      vz: voice.motion.vz,
      listenerVx: listener.vx,
      listenerVy: listener.vy,
      listenerVz: listener.vz,
      speedOfSound: speedOfSound,
    );
  }

  /// Places every 3-D sound for where it and the listener are now, and
  /// sends the ones that changed, all in one call.
  void _mixSpatial(double step) {
    _listenerMotion.track(_listener.position, step, speedOfSound);
    if (_placed.isEmpty) return;
    _mixIds.clear();
    var count = 0;
    for (final clip in _placed.values) {
      final voiceId = clip.voiceId;
      final voice = clip.placement;
      if (voiceId == null || voice == null) continue;
      voice.motion.track(voice.position, step, speedOfSound);
      _mix(voice, voice.position);
      final mix = voice.mix;
      final gain = clip.rawVolume * _channelVolume(clip.channel) * mix.gain;
      final pitch = voice.pitch * mix.pitch;
      if (!voice.differs(gain, mix.pan, pitch, mix.lowPass)) continue;
      voice.sent(gain, mix.pan, pitch, mix.lowPass);
      const stride = AudioBackend.mixStride;
      if ((count + 1) * stride > _mixValues.length) {
        _mixValues = Float64List(_mixValues.length * 2)
          ..setRange(0, count * stride, _mixValues);
      }
      final at = count * stride;
      _mixValues[at] = gain;
      _mixValues[at + 1] = mix.pan;
      _mixValues[at + 2] = pitch;
      _mixValues[at + 3] = mix.lowPass;
      _mixIds.add(voiceId);
      count++;
    }
    if (count == 0) return;
    unawaited(
      _backend!
          .setVoiceMixes(
            _mixIds,
            Float64List.sublistView(
              _mixValues,
              0,
              count * AudioBackend.mixStride,
            ),
          )
          .catchError(
            (Object e) => debugPrint('AudioEngine: setVoiceMixes failed: $e'),
          ),
    );
  }
}

/// A sound file an [AudioEngine] holds ([AudioEngine.sources]).
final class AudioSourceInfo {
  /// The source of [path].
  const AudioSourceInfo({
    required this.path,
    required this.stream,
    required this.bytes,
    required this.idle,
    required this.playing,
  });

  /// Its asset key.
  final String path;

  /// Whether it is read from its file as it plays.
  final bool stream;

  /// Bytes it holds decoded; 0 for a stream, null where the platform does
  /// not say.
  final int? bytes;

  /// How long ago it was last asked for.
  final Duration idle;

  /// Whether a voice plays it now.
  final bool playing;
}

/// A cached source: its asset key, and whether it was loaded as a stream.
typedef _SourceKey = ({String asset, bool stream});

/// What the engine's streams ask of it, kept off the engine's public face.
final class _EngineClipHost implements ClipHost {
  _EngineClipHost(this._engine);

  final AudioEngine _engine;

  @override
  Future<AudioClip?> startClip(
    String sourceId, {
    required String id,
    required String path,
    required AudioChannel channel,
    required double rawVolume,
    required bool loop,
    bool protected = false,
    double? startVolume,
  }) => _engine._startClip(
    sourceId,
    id: id,
    path: path,
    channel: channel,
    rawVolume: rawVolume,
    loop: loop,
    protected: protected,
    startVolume: startVolume,
  );

  @override
  Future<void> stopClip(AudioClip clip) => _engine._stopClip(clip);

  @override
  Future<void> pauseClip(AudioClip clip) => _engine._pauseClip(clip);

  @override
  Future<void> resumeClip(AudioClip clip) => _engine._resumeClip(clip);

  @override
  Future<void> setClipVolume(AudioClip clip, double rawVolume) =>
      _engine._setClipVolume(clip, rawVolume);

  @override
  Future<void> fadeClip(AudioClip clip, double rawTarget, Duration duration) =>
      _engine._fadeClip(clip, rawTarget, duration);

  @override
  Future<void> releaseStream(Object stream, String? sourceId) async {
    final engine = _engine;
    final known = engine._streams.remove(stream);
    if (known && sourceId != null && engine._initialized) {
      await engine._backend!.disposeSource(sourceId);
    }
  }
}
