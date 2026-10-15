import Flutter
import UIKit

public class JustAudioEnginePlugin: NSObject, FlutterPlugin {

    private var methodChannel: FlutterMethodChannel?
    private var eventChannel: FlutterEventChannel?
    private var player: JustAudioEnginePlayer?

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = JustAudioEnginePlugin()
        instance.setup(registrar: registrar, messenger: registrar.messenger())
    }

    private func setup(registrar: FlutterPluginRegistrar, messenger: FlutterBinaryMessenger) {
        player = JustAudioEnginePlayer()

        methodChannel = FlutterMethodChannel(
            name: "com.justunknown.justaudioengine/methods",
            binaryMessenger: messenger
        )
        methodChannel?.setMethodCallHandler(handle)

        eventChannel = FlutterEventChannel(
            name: "com.justunknown.justaudioengine/events",
            binaryMessenger: messenger
        )
        eventChannel?.setStreamHandler(player?.streamHandler)
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let p = player else {
            result(FlutterError(code: "NOT_INIT", message: "Player not ready", details: nil))
            return
        }
        let args = call.arguments as? [String: Any] ?? [:]

        switch call.method {
        case "initialize":
            result(p.initialize())
        case "dispose":
            p.dispose(); result(nil)
        case "loadSource":
            result(p.loadSource(path: args["path"] as! String, stream: args["stream"] as? Bool ?? false))
        case "disposeSource":
            p.disposeSource(sourceId: args["sourceId"] as! String); result(nil)
        case "play":
            result(p.play(
                sourceId: args["sourceId"] as! String,
                volume:   args["volume"]   as? Double ?? 1.0,
                loop:     args["loop"]     as? Bool   ?? false,
                pan:      args["pan"]      as? Double ?? 0.0,
                pitch:    args["pitch"]    as? Double ?? 1.0,
                speed:    args["speed"]    as? Double ?? 1.0,
                spatial:  args["spatial"]  as? Bool   ?? false,
                lowPass:  args["lowPass"]  as? Double ?? 0.0
            ))
        case "stop":            p.stop(voiceId: args["voiceId"] as! String);                   result(nil)
        case "stopMany":        p.stopMany(ids: args["ids"] as? [String] ?? []);               result(nil)
        case "pause":           p.pause(voiceId: args["voiceId"] as! String);                  result(nil)
        case "resume":          p.resume(voiceId: args["voiceId"] as! String);                 result(nil)
        case "setVolume":       p.setVolume(voiceId: args["voiceId"] as! String, volume: args["volume"] as! Double);  result(nil)
        case "setVolumes":      p.setVolumes(ids: args["ids"] as? [String] ?? [], values: channelDoubles(args["values"]));    result(nil)
        case "setVoiceMixes":   p.setVoiceMixes(ids: args["ids"] as? [String] ?? [], values: channelDoubles(args["values"])); result(nil)
        case "setLoop":         p.setLoop(voiceId: args["voiceId"] as! String, loop: args["loop"] as! Bool);          result(nil)
        case "setPan":          p.setPan(voiceId: args["voiceId"] as! String, pan: args["pan"] as! Double);           result(nil)
        case "setPitch":        p.setPitch(voiceId: args["voiceId"] as! String, pitch: args["pitch"] as! Double);     result(nil)
        case "setSpeed":        p.setSpeed(voiceId: args["voiceId"] as! String, speed: args["speed"] as! Double);     result(nil)
        case "isVoiceActive":   result(["active": p.isVoiceActive(voiceId: args["voiceId"] as! String)])
        case "setProtected":    p.setProtected(voiceId: args["voiceId"] as! String, protect: args["protect"] as! Bool); result(nil)
        case "fadeVolume":      p.fadeVolume(voiceId: args["voiceId"] as! String, target: args["target"] as! Double, durationMs: args["durationMs"] as! Int); result(nil)
        case "cancelFade":      p.cancelFade(voiceId: args["voiceId"] as! String); result(nil)
        case "setGlobalVolume": p.setGlobalVolume(volume: args["volume"] as! Double); result(nil)
        case "setEffect":       p.setEffect(voiceId: args["voiceId"] as! String, effectType: args["effectType"] as! String, params: args["params"] as? [String: Double] ?? [:]); result(nil)
        case "clearEffects":    p.clearEffects(voiceId: args["voiceId"] as! String); result(nil)
        default:                result(FlutterMethodNotImplemented)
        }
    }
}

/// A list of doubles from the channel: a Float64List arrives as typed data,
/// a plain list as numbers.
private func channelDoubles(_ value: Any?) -> [Double] {
    if let typed = value as? FlutterStandardTypedData {
        guard typed.type == .float64 else { return [] }
        var values = [Double](repeating: 0, count: typed.data.count / MemoryLayout<Double>.size)
        // Copied, not read in place: the bytes need not be 8-byte aligned.
        _ = values.withUnsafeMutableBytes { typed.data.copyBytes(to: $0) }
        return values
    }
    return (value as? [NSNumber])?.map { $0.doubleValue } ?? []
}
