package com.justunknown.justaudioengine

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result

class JustAudioEnginePlugin : FlutterPlugin, MethodCallHandler {

    private lateinit var methodChannel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private var player: JustAudioEnginePlayer? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel = MethodChannel(
            binding.binaryMessenger,
            "com.justunknown.justaudioengine/methods"
        )
        methodChannel.setMethodCallHandler(this)

        eventChannel = EventChannel(
            binding.binaryMessenger,
            "com.justunknown.justaudioengine/events"
        )

        player = JustAudioEnginePlayer(binding.applicationContext)
        eventChannel.setStreamHandler(player!!.streamHandler)
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        val p = player ?: run { result.error("NOT_INIT", "Player not created", null); return }
        try { onMethodCallSafe(call, result, p) } catch (e: Exception) {
            result.error("AUDIO_ERROR", e.message, null)
        }
    }

    private fun onMethodCallSafe(call: MethodCall, result: Result, p: JustAudioEnginePlayer) {
        when (call.method) {
            "initialize"    -> result.success(p.initialize())
            "dispose"       -> { p.dispose(); result.success(null) }
            "loadSource"    -> p.loadSource(
                call.argument("path")!!,
                call.argument("stream") ?: false
            ) { result.success(it) }
            "disposeSource" -> { p.disposeSource(call.argument("sourceId")!!); result.success(null) }
            "play"          -> result.success(p.play(
                call.argument("sourceId")!!,
                call.argument("volume") ?: 1.0,
                call.argument("loop") ?: false,
                call.argument("pan") ?: 0.0,
                call.argument("pitch") ?: 1.0,
                call.argument("speed") ?: 1.0,
                // `lowPass` is not read: there is no per-voice filter on Android.
                call.argument("spatial") ?: false
            ))
            "stop"          -> { p.stop(call.argument("voiceId")!!); result.success(null) }
            "stopMany"      -> { p.stopMany(ids(call)); result.success(null) }
            "pause"         -> { p.pause(call.argument("voiceId")!!); result.success(null) }
            "resume"        -> { p.resume(call.argument("voiceId")!!); result.success(null) }
            "setVolume"     -> { p.setVolume(call.argument("voiceId")!!, call.argument("volume")!!); result.success(null) }
            "setVolumes"    -> { p.setVolumes(ids(call), doubles(call.argument("values"))); result.success(null) }
            "setVoiceMixes" -> { p.setVoiceMixes(ids(call), doubles(call.argument("values"))); result.success(null) }
            "setLoop"       -> { p.setLoop(call.argument("voiceId")!!, call.argument("loop")!!); result.success(null) }
            "setPan"        -> { p.setPan(call.argument("voiceId")!!, call.argument("pan")!!); result.success(null) }
            "setPitch"      -> { p.setPitch(call.argument("voiceId")!!, call.argument("pitch")!!); result.success(null) }
            "setSpeed"      -> { p.setSpeed(call.argument("voiceId")!!, call.argument("speed")!!); result.success(null) }
            "isVoiceActive" -> result.success(mapOf("active" to p.isVoiceActive(call.argument("voiceId")!!)))
            "setProtected"  -> { p.setProtected(call.argument("voiceId")!!, call.argument("protect")!!); result.success(null) }
            "fadeVolume"    -> { p.fadeVolume(call.argument("voiceId")!!, call.argument("target")!!, call.argument("durationMs")!!); result.success(null) }
            "cancelFade"    -> { p.cancelFade(call.argument("voiceId")!!); result.success(null) }
            "setGlobalVolume" -> { p.setGlobalVolume(call.argument("volume")!!); result.success(null) }
            "setEffect"     -> { p.setEffect(call.argument("voiceId")!!, call.argument("effectType")!!, call.argument("params")!!); result.success(null) }
            "clearEffects"  -> { p.clearEffects(call.argument("voiceId")!!); result.success(null) }
            else            -> result.notImplemented()
        }
    }

    /** The `ids` argument, voice IDs; one that is not a string matches no voice. */
    private fun ids(call: MethodCall): List<String> =
        (call.argument<List<*>>("ids") ?: emptyList<Any>()).map { it as? String ?: "" }

    /**
     * A list of doubles: a Dart Float64List arrives as a DoubleArray, a
     * List<double> as a list of numbers.
     */
    private fun doubles(value: Any?): DoubleArray = when (value) {
        is DoubleArray -> value
        is FloatArray -> DoubleArray(value.size) { value[it].toDouble() }
        is List<*> -> DoubleArray(value.size) { (value[it] as? Number)?.toDouble() ?: 0.0 }
        else -> DoubleArray(0)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel.setMethodCallHandler(null)
        player?.dispose()
        player = null
    }
}
