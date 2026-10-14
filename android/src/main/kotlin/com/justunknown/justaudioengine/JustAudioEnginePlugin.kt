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
                call.argument("speed") ?: 1.0
            ))
            "stop"          -> { p.stop(call.argument("voiceId")!!); result.success(null) }
            "pause"         -> { p.pause(call.argument("voiceId")!!); result.success(null) }
            "resume"        -> { p.resume(call.argument("voiceId")!!); result.success(null) }
            "setVolume"     -> { p.setVolume(call.argument("voiceId")!!, call.argument("volume")!!); result.success(null) }
            "setLoop"       -> { p.setLoop(call.argument("voiceId")!!, call.argument("loop")!!); result.success(null) }
            "setPan"        -> { p.setPan(call.argument("voiceId")!!, call.argument("pan")!!); result.success(null) }
            "setPitch"      -> { p.setPitch(call.argument("voiceId")!!, call.argument("pitch")!!); result.success(null) }
            "setSpeed"      -> { p.setSpeed(call.argument("voiceId")!!, call.argument("speed")!!); result.success(null) }
            "isVoiceActive" -> result.success(mapOf("active" to p.isVoiceActive(call.argument("voiceId")!!)))
            "setProtected"  -> { p.setProtected(call.argument("voiceId")!!, call.argument("protect")!!); result.success(null) }
            "fadeVolume"    -> { p.fadeVolume(call.argument("voiceId")!!, call.argument("target")!!, call.argument("durationMs")!!); result.success(null) }
            "cancelFade"    -> { p.cancelFade(call.argument("voiceId")!!); result.success(null) }
            "setGlobalVolume" -> { p.setGlobalVolume(call.argument("volume")!!); result.success(null) }
            "set3DPosition" -> { p.set3DPosition(call.argument("voiceId")!!, call.argument("x")!!, call.argument("y")!!, call.argument("z")!!); result.success(null) }
            "setListener3D" -> { p.setListener3D(call.argument("px")!!, call.argument("py")!!, call.argument("pz")!!, call.argument("fx")!!, call.argument("fy")!!, call.argument("fz")!!); result.success(null) }
            "setEffect"     -> { p.setEffect(call.argument("voiceId")!!, call.argument("effectType")!!, call.argument("params")!!); result.success(null) }
            "clearEffects"  -> { p.clearEffects(call.argument("voiceId")!!); result.success(null) }
            else            -> result.notImplemented()
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel.setMethodCallHandler(null)
        player?.dispose()
        player = null
    }
}
