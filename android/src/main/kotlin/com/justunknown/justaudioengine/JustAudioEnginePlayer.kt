package com.justunknown.justaudioengine

import android.content.Context
import android.content.res.AssetFileDescriptor
import android.media.AudioAttributes
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaPlayer
import android.media.PlaybackParams
import android.media.SoundPool
import android.media.audiofx.AudioEffect
import android.media.audiofx.EnvironmentalReverb
import android.media.audiofx.Equalizer
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.sin

/**
 * The Android player.
 *
 * - Sound effects play on SoundPool, decoded once, with low latency.
 * - Streamed sources (music) play on a MediaPlayer each, read as they play.
 * - Effects: a streamed voice takes a reverb (an auxiliary effect on the
 *   output mix) and an equaliser band (on its own session). SoundPool has
 *   no effects, and neither has a low-pass or high-pass: those are skipped.
 * - 3-D audio is worked out in Dart: a spatial voice gets its gain, pan and
 *   pitch from setVoiceMixes. Neither SoundPool nor MediaPlayer has a
 *   per-voice filter, so the low-pass cutoff is not applied here.
 */
class JustAudioEnginePlayer(private val context: Context) {

    /**
     * One playing voice. It keeps everything asked of it, so every change
     * works the output out again from all of it: a volume change keeps the
     * pan, a fade keeps both, and the global volume is never baked in.
     */
    private class Voice(
        val id: String,
        /** Channels of the source: 1 = mono, 2 = stereo. */
        val channels: Int,
        /** Placed by setVoiceMixes: pans as a point, by the mono law. */
        val spatial: Boolean,
        var volume: Float,
        var pan: Float,
        var pitch: Float,
        var speed: Float
    ) {
        /** SoundPool stream ID; 0 for a streamed voice. */
        var streamId = 0

        /** The MediaPlayer of a streamed voice; null for a sound effect. */
        var player: MediaPlayer? = null

        /** The rate it plays at now, so an unchanged one is not sent again. */
        var appliedRate = 1f

        /** Paused by pause(), until resume(). */
        var paused = false

        /**
         * A one-shot sound effect's sound left to play, in ms at rate 1 —
         * SoundPool never says when a stream ends, so this clock does. Below
         * 0 when there is no end to wait for: looping, streamed, or a source
         * whose duration could not be read.
         */
        var soundLeftMs = -1.0

        /** When the end clock last started, and the rate it runs at since. */
        var clockStartNs = 0L
        var clockRate = 1f

        /** The pending end of a one-shot sound effect, if its clock runs. */
        var endCheck: Runnable? = null

        /** Resist eviction. */
        var isProtected = false

        /** Bumped by each fade, by cancelFade and by setVoiceMixes: an older fade stops. */
        var fadeGeneration = 0

        /** Effects on a streamed voice — held, or the GC releases them under it. */
        var effects: List<AudioEffect> = emptyList()

        /** Whether its player sends to an auxiliary effect (the reverb). */
        var auxAttached = false

        /** Output gains: volume × global volume × pan law. */
        var left = 0f
        var right = 0f
    }

    /** What a source is, read when it loads. */
    private class SourceInfo(
        /** 1 = mono, 2 = stereo — for the pan law. */
        val channels: Int,
        /** Its length at rate 1, in ms; 0 when it could not be read. */
        val durationMs: Double
    )

    // ── SoundPool (SFX) ───────────────────────────────────────────────────────

    private var soundPool: SoundPool? = null

    /** sourceId → SoundPool sound ID */
    private val spSounds = ConcurrentHashMap<String, Int>()

    /** SoundPool sample ID → what a load waiting on it answers (loaded or not). */
    private val pendingLoads = ConcurrentHashMap<Int, (Boolean) -> Unit>()

    // ── MediaPlayer (music/streaming) ─────────────────────────────────────────

    /** sourceId → asset path for streaming sources */
    private val streamPaths = ConcurrentHashMap<String, String>()

    // ── Sources and voices ────────────────────────────────────────────────────

    /** sourceId → its channel count and duration */
    private val sourceInfo = ConcurrentHashMap<String, SourceInfo>()

    /** voiceId → the voice, SoundPool or MediaPlayer */
    private val voices = ConcurrentHashMap<String, Voice>()

    // ── Global state ──────────────────────────────────────────────────────────

    private var globalVolume = 1.0f
    private val sourceCounter = AtomicInteger(0)
    private val voiceCounter = AtomicInteger(0)
    private val mainHandler = Handler(Looper.getMainLooper())

    // ── Event stream (voice ended) ────────────────────────────────────────────

    private var eventSink: EventChannel.EventSink? = null

    val streamHandler = object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
            eventSink = events
        }
        override fun onCancel(arguments: Any?) {
            eventSink = null
        }
    }

    private fun emitVoiceEnded(voiceId: String) {
        mainHandler.post {
            eventSink?.success(mapOf("type" to "voiceEnded", "voiceId" to voiceId))
        }
    }

    // ── Lifecycle ─────────────────────────────────────────────────────────────

    fun initialize(): Boolean {
        // A hot restart initializes again without having disposed. Start
        // clean, or the last session's sounds play on in a pool no one holds.
        if (soundPool != null || voices.isNotEmpty()) dispose()

        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_GAME)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

        soundPool = SoundPool.Builder()
            .setMaxStreams(64)
            .setAudioAttributes(attrs)
            .build()

        soundPool!!.setOnLoadCompleteListener { _, sampleId, status ->
            pendingLoads.remove(sampleId)?.invoke(status == 0)
        }

        return true
    }

    fun dispose() {
        // Loads still decoding never finish now: answer them, so nothing in
        // Dart waits for ever.
        val waiting = pendingLoads.values.toList()
        pendingLoads.clear()
        for (answer in waiting) answer(false)
        for (v in voices.values) {
            v.endCheck?.let { mainHandler.removeCallbacks(it) }
            v.player?.let { try { it.stop(); it.release() } catch (_: Exception) {} }
            releaseEffects(v)
        }
        // Every fade still stepping finds its voice gone, and stops.
        voices.clear()
        soundPool?.release()
        soundPool = null
        spSounds.clear()
        streamPaths.clear()
        sourceInfo.clear()
    }

    // ── Source management ─────────────────────────────────────────────────────

    /**
     * Loads [path] and answers [done] with its source ID (null if it could
     * not load) — for a sound effect, once SoundPool has decoded it: one
     * played before then does not sound ("sample not READY").
     */
    fun loadSource(path: String, stream: Boolean, done: (Map<String, Any?>) -> Unit) {
        val sourceId = "src_${sourceCounter.incrementAndGet()}"

        if (stream) {
            // Streaming: just store the path — MediaPlayer opens it on play —
            // and its channel count.
            sourceInfo[sourceId] = try {
                context.assets.openFd("flutter_assets/$path").use { probe(it) }
            } catch (_: Exception) {
                UNREAD_SOURCE
            }
            streamPaths[sourceId] = path
            done(mapOf("sourceId" to sourceId))
            return
        }
        // SFX: load into SoundPool.
        val sp = soundPool ?: run { done(mapOf("sourceId" to null)); return }
        try {
            // Flutter assets are stored at flutter_assets/<assetKey> inside the APK.
            val afd: AssetFileDescriptor = context.assets.openFd("flutter_assets/$path")
            val soundId = afd.use {
                // Read before SoundPool starts decoding the same file.
                sourceInfo[sourceId] = probe(it)
                sp.load(it, 1)
            }
            spSounds[sourceId] = soundId
            // The listener runs on this (the main) thread, so not before this.
            pendingLoads[soundId] = { loaded ->
                if (!loaded) {
                    spSounds.remove(sourceId)
                    sourceInfo.remove(sourceId)
                }
                done(
                    mapOf(
                        "sourceId" to if (loaded) sourceId else null,
                        "bytes" to soundPoolBytes(sourceInfo[sourceId])
                    )
                )
            }
        } catch (_: Exception) {
            sourceInfo.remove(sourceId)
            done(mapOf("sourceId" to null))
        }
    }

    /**
     * About how much SoundPool holds of a sound: 16-bit samples at 44.1 kHz,
     * of which it keeps a megabyte at most.
     */
    private fun soundPoolBytes(info: SourceInfo?): Int {
        if (info == null) return 0
        val samples = info.durationMs / 1000 * 44100
        return (samples * 2 * info.channels).coerceAtMost(1048576.0).toInt()
    }

    fun disposeSource(sourceId: String) {
        spSounds.remove(sourceId)?.let { soundPool?.unload(it) }
        streamPaths.remove(sourceId)
        sourceInfo.remove(sourceId)
    }

    /**
     * The channel count (1 = mono) and duration of the audio in [afd] —
     * stereo of no known length when they cannot be read.
     */
    private fun probe(afd: AssetFileDescriptor): SourceInfo {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(afd.fileDescriptor, afd.startOffset, afd.length)
            for (track in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(track)
                if (format.getString(MediaFormat.KEY_MIME)?.startsWith("audio/") != true) continue
                val channels =
                    if (format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                        format.getInteger(MediaFormat.KEY_CHANNEL_COUNT).coerceAtLeast(1)
                    } else 2
                // KEY_DURATION is in microseconds.
                val durationMs =
                    if (format.containsKey(MediaFormat.KEY_DURATION)) {
                        (format.getLong(MediaFormat.KEY_DURATION) / 1000.0).coerceAtLeast(0.0)
                    } else 0.0
                return SourceInfo(channels, durationMs)
            }
        } catch (_: Exception) {
            // Not a file the extractor reads.
        } finally {
            extractor.release()
        }
        return UNREAD_SOURCE
    }

    // ── Mix (volume, pan, rate) ───────────────────────────────────────────────

    /**
     * Works out [v]'s output gains. Volume and global volume are applied
     * here, once, over the pan law, which is channel routing only:
     * - a mono source, or a spatial voice — equal power:
     *   θ = (pan + 1)·π/4, L = cos θ, R = sin θ (0.7071 each at the centre);
     * - a stereo source, not spatial — balance: both channels pass at the
     *   centre, and the far one fades out as the pan moves away from it.
     * SoundPool and MediaPlayer cannot fold a stereo file to mono, so a
     * spatial voice on one gets the equal-power gains on its two channels as
     * they are: mono files are the ones to use for 3-D sound on Android.
     */
    private fun computeGains(v: Voice) {
        val gain = (v.volume * globalVolume).coerceIn(0f, 1f)
        val pan = v.pan.coerceIn(-1f, 1f)
        if (v.channels == 1 || v.spatial) {
            val theta = (pan + 1f) * (PI.toFloat() / 4f)
            // cos(π/2) in floats is a hair below 0: no negative gains.
            v.left = (gain * cos(theta)).coerceIn(0f, 1f)
            v.right = (gain * sin(theta)).coerceIn(0f, 1f)
        } else {
            v.left = gain * min(1f, 1f - pan)
            v.right = gain * min(1f, 1f + pan)
        }
    }

    /** Hands [v]'s volume, pan and the global volume to what plays it. */
    private fun applyMix(v: Voice) {
        computeGains(v)
        if (v.streamId != 0) soundPool?.setVolume(v.streamId, v.left, v.right)
        v.player?.let {
            try { it.setVolume(v.left, v.right) } catch (_: IllegalStateException) {}
        }
    }

    /** Plays [v] at pitch × speed, as a resampling (varispeed) plays it. */
    private fun applyRate(v: Voice) {
        val rate = v.pitch * v.speed
        if (v.streamId != 0) {
            val r = rate.coerceIn(SOUND_POOL_MIN_RATE, SOUND_POOL_MAX_RATE)
            if (r != v.appliedRate) {
                soundPool?.setRate(v.streamId, r)
                v.appliedRate = r
                // What is left of a one-shot plays out at the new rate.
                if (v.endCheck != null) startEndClock(v)
            }
        }
        val mp = v.player ?: return
        // PlaybackParams is API 23: below it, a stream plays at its own rate.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val r = rate.coerceIn(STREAM_MIN_RATE, STREAM_MAX_RATE)
        if (r == v.appliedRate) return
        try {
            // Setting the params of a paused player starts it on some API
            // levels: a paused voice takes its rate when it resumes.
            if (!mp.isPlaying) return
            // Speed and pitch both at the rate: AudioTrack then resamples,
            // with no time stretch — pitch and tempo move together.
            mp.playbackParams = PlaybackParams().setSpeed(r).setPitch(r)
            v.appliedRate = r
        } catch (_: Exception) {
            // A player in its error state, or a rate this device refuses.
        }
    }

    // ── End of a one-shot sound effect ────────────────────────────────────────

    /**
     * Starts (or starts again) the clock on a one-shot sound effect's end:
     * what it has left, at the rate it plays at now, plus a margin for
     * SoundPool's start. When that runs out, the voice ends as a streamed
     * one does — it is removed, and voiceEnded is sent.
     */
    private fun startEndClock(v: Voice) {
        holdEndClock(v)
        if (v.soundLeftMs < 0 || v.paused) return
        v.clockStartNs = System.nanoTime()
        v.clockRate = v.appliedRate
        val check = Runnable {
            if (voices[v.id] === v) {
                stop(v.id)
                emitVoiceEnded(v.id)
            }
        }
        v.endCheck = check
        mainHandler.postDelayed(check, (v.soundLeftMs / v.clockRate).toLong() + END_MARGIN_MS)
    }

    /** Stops the clock on [v]'s end, keeping what it has left to play. */
    private fun holdEndClock(v: Voice) {
        val check = v.endCheck ?: return
        mainHandler.removeCallbacks(check)
        v.endCheck = null
        val playedMs = (System.nanoTime() - v.clockStartNs) / 1e6 * v.clockRate
        v.soundLeftMs = (v.soundLeftMs - playedMs).coerceAtLeast(0.0)
    }

    // ── Voice control ─────────────────────────────────────────────────────────

    fun play(
        sourceId: String,
        volume: Double,
        loop: Boolean,
        pan: Double,
        pitch: Double,
        speed: Double,
        spatial: Boolean
    ): Map<String, Any?> {
        val voiceId = "v_${voiceCounter.incrementAndGet()}"
        val info = sourceInfo[sourceId] ?: UNREAD_SOURCE
        val v = Voice(
            id = voiceId,
            channels = info.channels,
            spatial = spatial,
            volume = volume.toFloat().coerceIn(0f, 1f),
            pan = pan.toFloat().coerceIn(-1f, 1f),
            pitch = pitch.toFloat(),
            speed = speed.toFloat()
        )
        computeGains(v)

        spSounds[sourceId]?.let { soundId -> return playSound(v, soundId, loop, info.durationMs) }
        val path = streamPaths[sourceId] ?: return mapOf("voiceId" to null)
        return playStream(voiceId, v, path, loop)
    }

    private fun playSound(v: Voice, soundId: Int, loop: Boolean, durationMs: Double): Map<String, Any?> {
        val sp = soundPool ?: return mapOf("voiceId" to null)
        val priority = 1
        val loopCount = if (loop) -1 else 0
        val playbackRate = (v.pitch * v.speed).coerceIn(SOUND_POOL_MIN_RATE, SOUND_POOL_MAX_RATE)

        val streamId = sp.play(soundId, v.left, v.right, priority, loopCount, playbackRate)
        if (streamId == 0) return mapOf("voiceId" to null)

        v.streamId = streamId
        v.appliedRate = playbackRate
        voices[v.id] = v
        // A one-shot ends when its sound has played out. One of unknown
        // length counts as playing until it is stopped.
        if (!loop && durationMs > 0) {
            v.soundLeftMs = durationMs
            startEndClock(v)
        }
        return mapOf("voiceId" to v.id)
    }

    private fun playStream(voiceId: String, v: Voice, path: String, loop: Boolean): Map<String, Any?> {
        val mp = MediaPlayer()
        try {
            mp.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                    .build()
            )
            // Flutter assets are stored at flutter_assets/<assetKey> inside the APK.
            context.assets.openFd("flutter_assets/$path").use {
                mp.setDataSource(it.fileDescriptor, it.startOffset, it.length)
            }
            mp.setVolume(v.left, v.right)
            mp.isLooping = loop
            mp.prepare()
            mp.setOnCompletionListener { done ->
                // Played out (a looping one never is): free it, and say so.
                if (!done.isLooping && voices[voiceId]?.player === done) {
                    stop(voiceId)
                    emitVoiceEnded(voiceId)
                }
            }
            v.player = mp
            voices[voiceId] = v
            mp.start()
            applyRate(v)
            return mapOf("voiceId" to voiceId)
        } catch (_: Exception) {
            voices.remove(voiceId)
            mp.release()
            return mapOf("voiceId" to null)
        }
    }

    fun stop(voiceId: String) {
        val v = voices.remove(voiceId) ?: return
        v.endCheck?.let { mainHandler.removeCallbacks(it) }
        v.endCheck = null
        if (v.streamId != 0) soundPool?.stop(v.streamId)
        v.player?.let {
            try { it.stop(); it.release() } catch (_: Exception) {}
        }
        releaseEffects(v)
    }

    fun stopMany(voiceIds: List<String>) {
        for (voiceId in voiceIds) stop(voiceId)
    }

    fun pause(voiceId: String) {
        val v = voices[voiceId] ?: return
        v.paused = true
        // The end clock waits with it.
        holdEndClock(v)
        if (v.streamId != 0) soundPool?.pause(v.streamId)
        v.player?.let { if (it.isPlaying) it.pause() }
    }

    fun resume(voiceId: String) {
        val v = voices[voiceId] ?: return
        v.paused = false
        if (v.streamId != 0) {
            soundPool?.resume(v.streamId)
            startEndClock(v)
        }
        v.player?.let {
            if (!it.isPlaying) it.start()
            // A rate set while it was paused waited for this.
            applyRate(v)
        }
    }

    /** Sets the voice's volume: a fade running on it stops. */
    fun setVolume(voiceId: String, volume: Double) {
        val v = voices[voiceId] ?: return
        v.fadeGeneration++
        v.volume = volume.toFloat().coerceIn(0f, 1f)
        applyMix(v)
    }

    fun setVolumes(voiceIds: List<String>, volumes: DoubleArray) {
        for (i in 0 until minOf(voiceIds.size, volumes.size)) setVolume(voiceIds[i], volumes[i])
    }

    fun setLoop(voiceId: String, loop: Boolean) {
        val v = voices[voiceId] ?: return
        if (v.streamId != 0) {
            soundPool?.setLoop(v.streamId, if (loop) -1 else 0)
            if (loop) {
                // Looping now: there is no end to wait for.
                holdEndClock(v)
                v.soundLeftMs = -1.0
            }
            // A looping sound made one-shot again ends after the pass it is
            // in, but where in its loop it is cannot be known here: it gets
            // no end clock, and counts as playing until it is stopped.
        }
        v.player?.isLooping = loop
    }

    fun setPan(voiceId: String, pan: Double) {
        val v = voices[voiceId] ?: return
        v.pan = pan.toFloat().coerceIn(-1f, 1f)
        applyMix(v)
    }

    fun setPitch(voiceId: String, pitch: Double) {
        val v = voices[voiceId] ?: return
        v.pitch = pitch.toFloat()
        applyRate(v)
    }

    fun setSpeed(voiceId: String, speed: Double) {
        val v = voices[voiceId] ?: return
        v.speed = speed.toFloat()
        applyRate(v)
    }

    /**
     * One frame of mixes worked out in Dart: per voice, 4 values in
     * [values] — gain, pan, pitch and low-pass cutoff. Voices no longer
     * playing are skipped. There is no per-voice filter here, so the cutoff
     * goes unused.
     */
    fun setVoiceMixes(voiceIds: List<String>, values: DoubleArray) {
        for (i in 0 until minOf(voiceIds.size, values.size / 4)) {
            val v = voices[voiceIds[i]] ?: continue
            val at = i * 4
            // The mix sets the volume now: a fade on this voice gives way.
            v.fadeGeneration++
            v.volume = values[at].toFloat().coerceIn(0f, 1f)
            v.pan = values[at + 1].toFloat().coerceIn(-1f, 1f)
            v.pitch = values[at + 2].toFloat()
            applyMix(v)
            applyRate(v)
        }
    }

    /**
     * Whether the voice is still there, playing or paused: until it is
     * stopped, or its end (a streamed voice's completion, a sound effect's
     * end clock) has come.
     */
    fun isVoiceActive(voiceId: String): Boolean = voices.containsKey(voiceId)

    fun setProtected(voiceId: String, protect: Boolean) {
        voices[voiceId]?.isProtected = protect
    }

    fun fadeVolume(voiceId: String, target: Double, durationMs: Int) {
        val v = voices[voiceId] ?: return
        val start = v.volume
        val end = target.toFloat().coerceIn(0f, 1f)
        // About a step a frame, at most 50; the last one lands at durationMs.
        val steps = (durationMs / FADE_STEP_MS).coerceIn(1, 50)
        val interval = durationMs.coerceAtLeast(0).toLong() / steps
        // A fade already running on this voice stops where it is.
        val generation = ++v.fadeGeneration
        // Steps on the main thread, where everything else changes a voice,
        // so fades on several voices run side by side.
        mainHandler.postDelayed(object : Runnable {
            var step = 0
            override fun run() {
                // Stopped, cancelled, or another fade took over.
                if (voices[voiceId] !== v || v.fadeGeneration != generation) return
                step++
                v.volume = start + (end - start) * step / steps
                applyMix(v)
                if (step < steps) mainHandler.postDelayed(this, interval)
            }
        }, interval)
    }

    fun cancelFade(voiceId: String) {
        voices[voiceId]?.let { it.fadeGeneration++ }
    }

    fun setGlobalVolume(volume: Double) {
        globalVolume = volume.toFloat().coerceIn(0f, 1f)
        // Applied once, over each voice's own volume and pan, which stay.
        for (v in voices.values) applyMix(v)
    }

    // ── DSP effects ───────────────────────────────────────────────────────────

    /**
     * Sets the voice's [effects], in order, in place of the ones it had:
     * each a map of `type` and `params`. Only a streamed voice takes any (a
     * MediaPlayer has an audio session; SoundPool has none), and only
     * `reverb` and `eq`; the rest are skipped, as is an effect the device
     * refuses.
     */
    fun setEffects(voiceId: String, effects: List<*>) {
        val v = voices[voiceId] ?: return
        releaseEffects(v)
        val mp = v.player ?: return
        val made = mutableListOf<AudioEffect>()
        for (effect in effects) {
            val spec = effect as? Map<*, *> ?: continue
            val params = spec["params"] as? Map<*, *> ?: emptyMap<Any, Any>()
            fun number(key: String, fallback: Double) = (params[key] as? Number)?.toDouble() ?: fallback
            try {
                when (spec["type"]) {
                    "reverb" -> {
                        // An auxiliary effect: made on the output mix
                        // (session 0), then the player sends to it. The
                        // device may refuse it (some need the app to hold
                        // MODIFY_AUDIO_SETTINGS); then it is skipped.
                        val reverb = EnvironmentalReverb(0, 0)
                        val room = number("roomSize", 0.5).coerceIn(0.0, 1.0)
                        reverb.decayTime = ((0.5 + room * 2.5) * 1000).toInt()
                        reverb.decayHFRatio = ((1.0 - number("damping", 0.5).coerceIn(0.0, 1.0)) * 1900 + 100).toInt().toShort()
                        reverb.reverbLevel = 0
                        reverb.enabled = true
                        mp.attachAuxEffect(reverb.id)
                        mp.setAuxEffectSendLevel(number("wetLevel", 0.33).coerceIn(0.0, 1.0).toFloat())
                        v.auxAttached = true
                        made.add(reverb)
                    }
                    "eq" -> {
                        // The device's equaliser band that holds the
                        // frequency, set to the gain asked for.
                        val eq = Equalizer(0, mp.audioSessionId)
                        val band = eq.getBand((number("frequency", 1000.0) * 1000).toInt())
                        val range = eq.bandLevelRange
                        val level = (number("gain", 0.0) * 100).toInt()
                            .coerceIn(range[0].toInt(), range[1].toInt())
                        if (band >= 0) eq.setBandLevel(band, level.toShort())
                        eq.enabled = true
                        made.add(eq)
                    }
                }
            } catch (_: Exception) {
                // Refused by this device: that effect is skipped.
            }
        }
        v.effects = made
    }

    private fun releaseEffects(v: Voice) {
        if (v.auxAttached) {
            try { v.player?.attachAuxEffect(0) } catch (_: Exception) {}
            v.auxAttached = false
        }
        for (effect in v.effects) {
            try { effect.release() } catch (_: Exception) {}
        }
        v.effects = emptyList()
    }

    private companion object {
        /** SoundPool plays at 0.5..2.0 of the normal rate, no further. */
        const val SOUND_POOL_MIN_RATE = 0.5f
        const val SOUND_POOL_MAX_RATE = 2.0f

        /** MediaPlayer speed and pitch, within AudioTrack's pitch range. */
        const val STREAM_MIN_RATE = 0.25f
        const val STREAM_MAX_RATE = 4.0f

        /** About one fade step a frame. */
        const val FADE_STEP_MS = 16

        /** Past a one-shot's computed end, for SoundPool's start-up. */
        const val END_MARGIN_MS = 30L

        /** A source whose file could not be read: stereo, of no known length. */
        val UNREAD_SOURCE = SourceInfo(2, 0.0)
    }
}
