package com.justunknown.justaudioengine

import android.content.Context
import android.content.res.AssetFileDescriptor
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.SoundPool
import android.media.audiofx.EnvironmentalReverb
import android.media.audiofx.Equalizer
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * High-performance Android audio player.
 *
 * - SFX (short clips ≤ 1 MB) use SoundPool for hardware-accelerated low-latency playback.
 * - Music / streaming (large files) use MediaPlayer for client-side decoding.
 * - DSP effects applied via android.media.audiofx APIs.
 */
class JustAudioEnginePlayer(private val context: Context) {

    // ── SoundPool (SFX) ───────────────────────────────────────────────────────

    private var soundPool: SoundPool? = null

    /** sourceId → SoundPool sound ID */
    private val spSounds = ConcurrentHashMap<String, Int>()

    /** voiceId → SoundPool stream ID */
    private val spStreams = ConcurrentHashMap<String, Int>()

    /** voiceId → effective volume (for recalculation after global volume changes) */
    private val voiceVolumes = ConcurrentHashMap<String, Float>()

    /** voiceId → protected flag (resist eviction) */
    private val voiceProtected = ConcurrentHashMap<String, Boolean>()

    /** voiceId → bumped by each fade and by cancelFade: an older fade stops. */
    private val fadeGenerations = ConcurrentHashMap<String, Int>()

    /** SoundPool sample ID → what a load waiting on it answers (loaded or not). */
    private val pendingLoads = ConcurrentHashMap<Int, (Boolean) -> Unit>()

    // ── MediaPlayer (music/streaming) ─────────────────────────────────────────

    /** sourceId → asset path for streaming sources */
    private val streamPaths = ConcurrentHashMap<String, String>()

    /** voiceId → MediaPlayer instance */
    private val mediaPlayers = ConcurrentHashMap<String, MediaPlayer>()

    // ── Global state ──────────────────────────────────────────────────────────

    private var globalVolume = 1.0f
    private val sourceCounter = AtomicInteger(0)
    private val voiceCounter = AtomicInteger(0)
    private val executor = Executors.newSingleThreadExecutor()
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
        if (soundPool != null || mediaPlayers.isNotEmpty()) dispose()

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
        soundPool?.release()
        soundPool = null
        for ((_, mp) in mediaPlayers) {
            try { mp.stop(); mp.release() } catch (_: Exception) {}
        }
        mediaPlayers.clear()
        spSounds.clear()
        spStreams.clear()
        streamPaths.clear()
        voiceVolumes.clear()
        voiceProtected.clear()
        // Every fade still stepping finds its number gone, and stops.
        fadeGenerations.clear()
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
            // Streaming: just store the path — MediaPlayer opens it on play.
            streamPaths[sourceId] = path
            done(mapOf("sourceId" to sourceId))
            return
        }
        // SFX: load into SoundPool.
        val sp = soundPool ?: run { done(mapOf("sourceId" to null)); return }
        try {
            // Flutter assets are stored at flutter_assets/<assetKey> inside the APK.
            val afd: AssetFileDescriptor = context.assets.openFd("flutter_assets/$path")
            val soundId = sp.load(afd, 1)
            afd.close()
            spSounds[sourceId] = soundId
            // The listener runs on this (the main) thread, so not before this.
            pendingLoads[soundId] = { loaded ->
                if (!loaded) spSounds.remove(sourceId)
                done(mapOf("sourceId" to if (loaded) sourceId else null))
            }
        } catch (e: Exception) {
            done(mapOf("sourceId" to null))
        }
    }

    fun disposeSource(sourceId: String) {
        spSounds.remove(sourceId)?.let { soundPool?.unload(it) }
        streamPaths.remove(sourceId)
    }

    // ── Voice control ─────────────────────────────────────────────────────────

    fun play(
        sourceId: String,
        volume: Double,
        loop: Boolean,
        pan: Double,
        pitch: Double,
        speed: Double
    ): Map<String, Any?> {
        val voiceId = "v_${voiceCounter.incrementAndGet()}"
        val vol = (volume * globalVolume).coerceIn(0.0, 1.0).toFloat()

        return when {
            spSounds.containsKey(sourceId) -> {
                val sp = soundPool ?: return mapOf("voiceId" to null)
                val soundId = spSounds[sourceId]!!
                val leftVol = vol * (1f - ((pan.toFloat() + 1f) / 2f)).coerceIn(0f, 1f)
                val rightVol = vol * ((pan.toFloat() + 1f) / 2f).coerceIn(0f, 1f)
                val priority = 1
                val loopCount = if (loop) -1 else 0
                val playbackRate = (speed.toFloat() * pitch.toFloat()).coerceIn(0.5f, 2.0f)

                val streamId = sp.play(soundId, leftVol, rightVol, priority, loopCount, playbackRate)
                if (streamId == 0) return mapOf("voiceId" to null)

                spStreams[voiceId] = streamId
                voiceVolumes[voiceId] = vol
                mapOf("voiceId" to voiceId)
            }

            streamPaths.containsKey(sourceId) -> {
                val path = streamPaths[sourceId]!!
                try {
                    // Flutter assets are stored at flutter_assets/<assetKey> inside the APK.
                    val afd = context.assets.openFd("flutter_assets/$path")
                    val mp = MediaPlayer().apply {
                        setAudioAttributes(
                            AudioAttributes.Builder()
                                .setUsage(AudioAttributes.USAGE_MEDIA)
                                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                                .build()
                        )
                        setDataSource(afd.fileDescriptor, afd.startOffset, afd.length)
                        afd.close()
                        setVolume(vol, vol)
                        isLooping = loop
                        prepare()
                        setOnCompletionListener { _ ->
                            if (!isLooping) {
                                mediaPlayers.remove(voiceId)
                                emitVoiceEnded(voiceId)
                            }
                        }
                        start()
                    }
                    mediaPlayers[voiceId] = mp
                    voiceVolumes[voiceId] = vol
                    mapOf("voiceId" to voiceId)
                } catch (e: Exception) {
                    mapOf("voiceId" to null)
                }
            }

            else -> mapOf("voiceId" to null)
        }
    }

    fun stop(voiceId: String) {
        spStreams.remove(voiceId)?.let { soundPool?.stop(it) }
        mediaPlayers.remove(voiceId)?.let {
            try { it.stop(); it.release() } catch (_: Exception) {}
        }
        voiceVolumes.remove(voiceId)
    }

    fun pause(voiceId: String) {
        spStreams[voiceId]?.let { soundPool?.pause(it) }
        mediaPlayers[voiceId]?.let { if (it.isPlaying) it.pause() }
    }

    fun resume(voiceId: String) {
        spStreams[voiceId]?.let { soundPool?.resume(it) }
        mediaPlayers[voiceId]?.let { if (!it.isPlaying) it.start() }
    }

    fun setVolume(voiceId: String, volume: Double) {
        val vol = (volume * globalVolume).coerceIn(0.0, 1.0).toFloat()
        voiceVolumes[voiceId] = vol
        spStreams[voiceId]?.let { soundPool?.setVolume(it, vol, vol) }
        mediaPlayers[voiceId]?.setVolume(vol, vol)
    }

    fun setLoop(voiceId: String, loop: Boolean) {
        spStreams[voiceId]?.let { soundPool?.setLoop(it, if (loop) -1 else 0) }
        mediaPlayers[voiceId]?.isLooping = loop
    }

    fun setPan(voiceId: String, pan: Double) {
        val vol = voiceVolumes[voiceId] ?: return
        val left  = vol * (1f - ((pan.toFloat() + 1f) / 2f)).coerceIn(0f, 1f)
        val right = vol * ((pan.toFloat() + 1f) / 2f).coerceIn(0f, 1f)
        spStreams[voiceId]?.let { soundPool?.setVolume(it, left, right) }
        mediaPlayers[voiceId]?.setVolume(left, right)
    }

    fun setPitch(voiceId: String, pitch: Double) {
        spStreams[voiceId]?.let { soundPool?.setRate(it, pitch.toFloat().coerceIn(0.5f, 2.0f)) }
        // MediaPlayer pitch requires PlaybackParams (API 23+)
        mediaPlayers[voiceId]?.let { mp ->
            val params = mp.playbackParams
            params.pitch = pitch.toFloat().coerceIn(0.5f, 2.0f)
            mp.playbackParams = params
        }
    }

    fun setSpeed(voiceId: String, speed: Double) {
        spStreams[voiceId]?.let { soundPool?.setRate(it, speed.toFloat().coerceIn(0.5f, 2.0f)) }
        mediaPlayers[voiceId]?.let { mp ->
            val params = mp.playbackParams
            params.speed = speed.toFloat().coerceIn(0.5f, 2.0f)
            mp.playbackParams = params
        }
    }

    fun isVoiceActive(voiceId: String): Boolean =
        spStreams.containsKey(voiceId) || (mediaPlayers[voiceId]?.isPlaying == true)

    fun setProtected(voiceId: String, protect: Boolean) {
        voiceProtected[voiceId] = protect
    }

    fun fadeVolume(voiceId: String, target: Double, durationMs: Int) {
        val steps = 50
        val interval = (durationMs / steps).toLong().coerceAtLeast(16L)
        val start = voiceVolumes[voiceId] ?: return
        val delta = (target.toFloat() - start) / steps
        // A fade already running on this voice stops where it is.
        val generation = fadeGenerations.merge(voiceId, 1) { a, b -> a + b }!!
        executor.submit {
            for (i in 1..steps) {
                // Cancelled, or another fade took over.
                if (fadeGenerations[voiceId] != generation) return@submit
                val v = (start + delta * i).coerceIn(0f, 1f)
                mainHandler.post {
                    if (fadeGenerations[voiceId] == generation) setVolume(voiceId, v.toDouble())
                }
                Thread.sleep(interval)
            }
        }
    }

    fun cancelFade(voiceId: String) {
        fadeGenerations.merge(voiceId, 1) { a, b -> a + b }
    }

    fun setGlobalVolume(volume: Double) {
        globalVolume = volume.toFloat().coerceIn(0f, 1f)
        for ((voiceId, _) in voiceVolumes) {
            val base = voiceVolumes[voiceId] ?: continue
            val v = (base * globalVolume).coerceIn(0f, 1f)
            spStreams[voiceId]?.let { soundPool?.setVolume(it, v, v) }
            mediaPlayers[voiceId]?.setVolume(v, v)
        }
    }

    // ── 3D audio (basic — Android doesn't have HRTF natively) ────────────────

    fun set3DPosition(voiceId: String, x: Double, y: Double, z: Double) {
        // Use left/right panning as a simple horizontal-plane approximation.
        val pan = (x / 10.0).coerceIn(-1.0, 1.0)
        setPan(voiceId, pan)
    }

    fun setListener3D(px: Double, py: Double, pz: Double, fx: Double, fy: Double, fz: Double) {
        // Full HRTF not available via Android's Java API.
    }

    // ── DSP effects ───────────────────────────────────────────────────────────

    private val voiceEffects = ConcurrentHashMap<String, List<Int>>()

    fun setEffect(voiceId: String, effectType: String, params: Map<String, Any>) {
        clearEffects(voiceId)

        val mp = mediaPlayers[voiceId] ?: return
        val audioSessionId = mp.audioSessionId

        val ids = mutableListOf<Int>()
        when (effectType) {
            "reverb" -> {
                val reverb = EnvironmentalReverb(0, audioSessionId)
                reverb.enabled = true
                val roomSize = (params["roomSize"] as? Double ?: 0.5) * 1000
                reverb.roomLevel = roomSize.toInt().toShort()
                ids.add(reverb.id)
            }
            "lowpass", "highpass", "bandpass", "eq" -> {
                val eq = Equalizer(0, audioSessionId)
                eq.enabled = true
                // Apply a simple boost/cut to the nearest band.
                val freqHz = (params["frequency"] as? Double ?: 1000.0) * 1000 // mHz
                val gainDb = (params["gain"] as? Double ?: 0.0).toInt()
                for (band in 0 until eq.numberOfBands) {
                    val center = eq.getCenterFreq(band.toShort()) // mHz
                    if (center >= freqHz.toLong()) {
                        val current = eq.getBandLevel(band.toShort())
                        eq.setBandLevel(band.toShort(), (current + gainDb * 100).toShort())
                        break
                    }
                }
                ids.add(eq.id)
            }
        }
        if (ids.isNotEmpty()) voiceEffects[voiceId] = ids
    }

    fun clearEffects(voiceId: String) {
        voiceEffects.remove(voiceId)
    }
}
