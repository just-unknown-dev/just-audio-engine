#if os(iOS)
import Flutter
import UIKit
#elseif os(macOS)
import FlutterMacOS
import AppKit
#endif

/// The iOS and macOS plugin: the method channel's calls go to one
/// [JustAudioEnginePlayer], and its voice-ended events come back on the
/// event channel.
public class JustAudioEnginePlugin: NSObject, FlutterPlugin {

    private var methodChannel: FlutterMethodChannel?
    private var eventChannel: FlutterEventChannel?
    private var player: JustAudioEnginePlayer?

    public static func register(with registrar: FlutterPluginRegistrar) {
        // The registrar's messenger is a method on iOS, a property on macOS.
        #if os(iOS)
        let messenger = registrar.messenger()
        #else
        let messenger = registrar.messenger
        #endif
        let instance = JustAudioEnginePlugin()
        instance.setup(messenger: messenger)
    }

    private func setup(messenger: FlutterBinaryMessenger) {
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

    // Public, as FlutterPlugin asks: Swift will not build it otherwise.
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let p = player else {
            result(FlutterError(code: "NOT_INIT", message: "Player not ready", details: nil))
            return
        }
        let args = call.arguments as? [String: Any] ?? [:]
        func string(_ key: String) -> String { args[key] as? String ?? "" }
        func double(_ key: String, _ fallback: Double) -> Double {
            (args[key] as? NSNumber)?.doubleValue ?? fallback
        }
        func bool(_ key: String) -> Bool { args[key] as? Bool ?? false }
        let voiceId = string("voiceId")

        switch call.method {
        case "initialize":
            result(p.initialize())
        case "dispose":
            p.dispose(); result(nil)
        case "loadSource":
            // Answered once it has loaded, off the main thread.
            p.loadSource(path: string("path"), stream: bool("stream")) { result($0) }
        case "disposeSource":
            p.disposeSource(sourceId: string("sourceId")); result(nil)
        case "play":
            result(p.play(
                sourceId: string("sourceId"),
                volume:   double("volume", 1.0),
                loop:     bool("loop"),
                pan:      double("pan", 0.0),
                pitch:    double("pitch", 1.0),
                speed:    double("speed", 1.0),
                spatial:  bool("spatial"),
                lowPass:  double("lowPass", 0.0)
            ))
        case "stop":            p.stop(voiceId: voiceId); result(nil)
        case "stopMany":        p.stopMany(ids: args["ids"] as? [String] ?? []); result(nil)
        case "pause":           p.pause(voiceId: voiceId); result(nil)
        case "resume":          p.resume(voiceId: voiceId); result(nil)
        case "setVolume":       p.setVolume(voiceId: voiceId, volume: double("volume", 1.0)); result(nil)
        case "setVolumes":      p.setVolumes(ids: args["ids"] as? [String] ?? [], values: channelDoubles(args["values"])); result(nil)
        case "setVoiceMixes":   p.setVoiceMixes(ids: args["ids"] as? [String] ?? [], values: channelDoubles(args["values"])); result(nil)
        case "setLoop":         p.setLoop(voiceId: voiceId, loop: bool("loop")); result(nil)
        case "setPan":          p.setPan(voiceId: voiceId, pan: double("pan", 0.0)); result(nil)
        case "setPitch":        p.setPitch(voiceId: voiceId, pitch: double("pitch", 1.0)); result(nil)
        case "setSpeed":        p.setSpeed(voiceId: voiceId, speed: double("speed", 1.0)); result(nil)
        case "isVoiceActive":   result(["active": p.isVoiceActive(voiceId: voiceId)])
        case "setProtected":    p.setProtected(voiceId: voiceId, protect: bool("protect")); result(nil)
        case "fadeVolume":
            p.fadeVolume(voiceId: voiceId, target: double("target", 0.0),
                         durationMs: (args["durationMs"] as? NSNumber)?.intValue ?? 1000)
            result(nil)
        case "cancelFade":      p.cancelFade(voiceId: voiceId); result(nil)
        case "setGlobalVolume": p.setGlobalVolume(volume: double("volume", 1.0)); result(nil)
        case "setEffects":
            p.setEffects(voiceId: voiceId, effects: args["effects"] as? [[String: Any]] ?? [])
            result(nil)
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
