import AVFoundation
import FlutterMacOS

// macOS shares the entire JustAudioEnginePlayer implementation with iOS,
// minus AVAudioSession (unavailable on macOS).

// MARK: - Event stream handler

class JustAudioEventHandler: NSObject, FlutterStreamHandler {
    var sink: FlutterEventSink?

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events; return nil
    }
    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil; return nil
    }
    func emitVoiceEnded(_ voiceId: String) {
        DispatchQueue.main.async { self.sink?(["type": "voiceEnded", "voiceId": voiceId]) }
    }
}

// MARK: - Voice

private struct Voice {
    let playerNode: AVAudioPlayerNode
    let pitchNode:  AVAudioUnitTimePitch
    let panNode:    AVAudioMixerNode
    let buffer:     AVAudioPCMBuffer   // to queue again when set to loop
    var volume:     Float
    var isProtected: Bool
    var effectNodes: [AVAudioNode]
    var loop:       Bool
    var endTicket = 0        // bumped when loop changes: an older end is not the voice's
    var fadeGeneration = 0   // bumped by each fade and by cancelFade: an older fade stops
}

// MARK: - Player

class JustAudioEnginePlayer: NSObject {

    private var engine = AVAudioEngine()
    private var environmentNode: AVAudioEnvironmentNode?
    private var buffers:  [String: AVAudioPCMBuffer] = [:]
    private var voices:   [String: Voice] = [:]
    private var globalVolume: Float = 1.0
    private var sourceCounter = 0
    private var voiceCounter  = 0

    let streamHandler = JustAudioEventHandler()

    // MARK: Lifecycle

    func initialize() -> Bool {
        // A hot restart initializes again without having disposed. Start
        // clean, or the last session's voices play on and a second
        // environment node is attached beside the first.
        if let old = environmentNode {
            dispose()
            engine.detach(old)
            environmentNode = nil
        }

        let env = AVAudioEnvironmentNode()
        engine.attach(env)
        engine.connect(env, to: engine.mainMixerNode, format: nil)
        environmentNode = env

        do { try engine.start() }
        catch { print("JustAudioEnginePlayer (macOS): engine start — \(error)"); return false }
        return true
    }

    func dispose() {
        for (_, v) in voices { detachVoice(v) }
        voices.removeAll(); buffers.removeAll(); engine.stop()
    }

    // MARK: Source management

    func loadSource(path: String, stream: Bool) -> [String: Any?] {
        sourceCounter += 1
        let sourceId = "src_\(sourceCounter)"
        // [path] is the asset's key (`assets/…`, `packages/<name>/…`), and
        // Flutter keeps assets in App.framework's flutter_assets.
        let url = Bundle.main.bundleURL.appendingPathComponent(FlutterDartProject.lookupKey(forAsset: path))
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("JustAudioEnginePlayer (macOS): asset not found — \(path)")
            return ["sourceId": nil]
        }
        do {
            let file = try AVAudioFile(forReading: url)
            let frames = AVAudioFrameCount(file.length)
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
                return ["sourceId": nil]
            }
            try file.read(into: buf)
            buffers[sourceId] = buf
            return ["sourceId": sourceId]
        } catch {
            return ["sourceId": nil]
        }
    }

    func disposeSource(sourceId: String) { buffers.removeValue(forKey: sourceId) }

    // MARK: Voice control

    func play(sourceId: String, volume: Double, loop: Bool, pan: Double, pitch: Double, speed: Double) -> [String: Any?] {
        guard let buffer = buffers[sourceId] else { return ["voiceId": nil] }
        voiceCounter += 1
        let voiceId = "v_\(voiceCounter)"

        let playerNode = AVAudioPlayerNode()
        let pitchNode  = AVAudioUnitTimePitch()
        let panNode    = AVAudioMixerNode()

        pitchNode.pitch       = Float((pitch - 1.0) * 1200)
        pitchNode.rate        = Float(speed)
        panNode.pan           = Float(pan).clamped(to: -1...1)
        let vol               = Float((volume * Double(globalVolume)).clamped(to: 0...1))
        panNode.outputVolume  = vol

        engine.attach(playerNode); engine.attach(pitchNode); engine.attach(panNode)
        engine.connect(playerNode, to: pitchNode,          format: buffer.format)
        engine.connect(pitchNode,  to: panNode,            format: buffer.format)
        engine.connect(panNode,    to: engine.mainMixerNode, format: nil)

        voices[voiceId] = Voice(playerNode: playerNode, pitchNode: pitchNode, panNode: panNode, buffer: buffer,
                                volume: Float(volume), isProtected: false, effectNodes: [], loop: loop)

        if loop {
            playerNode.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
        } else {
            playerNode.scheduleBuffer(buffer, at: nil, options: .interrupts, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.finish(voiceId, ticket: 0)
            }
        }
        playerNode.volume = vol
        playerNode.play()
        return ["voiceId": voiceId]
    }

    func stop(voiceId: String)   { guard let v = voices.removeValue(forKey: voiceId) else { return }; v.playerNode.stop(); detachVoice(v) }
    func pause(voiceId: String)  { voices[voiceId]?.playerNode.pause() }
    func resume(voiceId: String) { voices[voiceId]?.playerNode.play() }

    func setVolume(voiceId: String, volume: Double) {
        guard var v = voices[voiceId] else { return }
        v.volume = Float(volume); voices[voiceId] = v
        v.playerNode.volume = Float((volume * Double(globalVolume)).clamped(to: 0...1))
    }
    func setLoop(voiceId: String, loop: Bool) {
        guard var v = voices[voiceId], v.loop != loop else { return }
        v.loop = loop; v.endTicket += 1; voices[voiceId] = v
        let ticket = v.endTicket
        if loop {
            // A buffer being played cannot be made to loop: queue the sound
            // again, looping, behind the pass that is playing.
            v.playerNode.scheduleBuffer(v.buffer, at: nil, options: .loops, completionHandler: nil)
            return
        }
        // Finish the pass that is playing, then end: a frame of silence takes
        // over at the end of the loop.
        guard let tail = AVAudioPCMBuffer(pcmFormat: v.buffer.format, frameCapacity: 1) else { return }
        tail.frameLength = 1
        if let channels = tail.floatChannelData {
            for c in 0..<Int(tail.format.channelCount) { channels[c][0] = 0 }
        }
        v.playerNode.scheduleBuffer(tail, at: nil, options: .interruptsAtLoop, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.finish(voiceId, ticket: ticket)
        }
    }
    func setPan(voiceId: String, pan: Double)     { voices[voiceId]?.panNode.pan = Float(pan).clamped(to: -1...1) }
    func setPitch(voiceId: String, pitch: Double) { voices[voiceId]?.pitchNode.pitch = Float((pitch - 1.0) * 1200) }
    func setSpeed(voiceId: String, speed: Double) { voices[voiceId]?.pitchNode.rate  = Float(speed).clamped(to: 0.25...4.0) }
    func isVoiceActive(voiceId: String) -> Bool   { voices[voiceId]?.playerNode.isPlaying ?? false }
    func setProtected(voiceId: String, protect: Bool) { voices[voiceId]?.isProtected = protect }

    func fadeVolume(voiceId: String, target: Double, durationMs: Int) {
        guard var v = voices[voiceId] else { return }
        // A fade already running on this voice stops where it is.
        v.fadeGeneration += 1; voices[voiceId] = v
        let generation = v.fadeGeneration
        let steps = 50; let interval = Double(durationMs) / 1000.0 / Double(steps)
        let start = Double(v.volume); let delta = (target - start) / Double(steps)
        for i in 1...steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * interval) { [weak self] in
                // Cancelled, or another fade took over.
                guard let self = self, self.voices[voiceId]?.fadeGeneration == generation else { return }
                self.setVolume(voiceId: voiceId, volume: (start + delta * Double(i)).clamped(to: 0...1))
            }
        }
    }

    func cancelFade(voiceId: String) { voices[voiceId]?.fadeGeneration += 1 }

    func setGlobalVolume(volume: Double) {
        globalVolume = Float(volume.clamped(to: 0...1))
        for (_, v) in voices { v.playerNode.volume = Float((Double(v.volume) * Double(globalVolume)).clamped(to: 0...1)) }
    }

    func set3DPosition(voiceId: String, x: Double, y: Double, z: Double) {
        guard let v = voices[voiceId], let env = environmentNode else { return }
        engine.connect(v.panNode, to: env, format: v.panNode.outputFormat(forBus: 0))
        v.playerNode.position = AVAudio3DPoint(x: Float(x), y: Float(y), z: Float(z))
    }

    func setListener3D(px: Double, py: Double, pz: Double, fx: Double, fy: Double, fz: Double, ux: Double, uy: Double, uz: Double) {
        environmentNode?.listenerPosition = AVAudio3DPoint(x: Float(px), y: Float(py), z: Float(pz))
    }

    func setEffect(voiceId: String, effectType: String, params: [String: Double]) {
        clearEffects(voiceId: voiceId)
        guard var v = voices[voiceId] else { return }
        var node: AVAudioNode?
        switch effectType {
        case "reverb":
            let r = AVAudioUnitReverb(); r.loadFactoryPreset(.mediumRoom)
            r.wetDryMix = Float((params["wetLevel"] ?? 0.33) * 100); node = r
        case "lowpass", "highpass", "eq":
            let eq = AVAudioUnitEQ(numberOfBands: 1)
            eq.bands[0].filterType = effectType == "highpass" ? .highPass : (effectType == "eq" ? .parametric : .lowPass)
            eq.bands[0].frequency  = Float(params["frequency"] ?? 800)
            eq.bands[0].gain       = Float(params["gain"] ?? 0)
            eq.bands[0].bypass     = false; node = eq
        default: break
        }
        guard let n = node else { return }
        engine.attach(n)
        engine.disconnectNodeOutput(v.panNode)
        engine.connect(v.panNode, to: n, format: v.panNode.outputFormat(forBus: 0))
        engine.connect(n, to: engine.mainMixerNode, format: nil)
        v.effectNodes = [n]; voices[voiceId] = v
    }

    func clearEffects(voiceId: String) {
        guard var v = voices[voiceId] else { return }
        for n in v.effectNodes { engine.disconnectNodeOutput(n); engine.detach(n) }
        engine.connect(v.panNode, to: engine.mainMixerNode, format: nil)
        v.effectNodes = []; voices[voiceId] = v
    }

    /// A voice's last pass is over: let it go and say so — unless it was set
    /// to loop, or back, since that pass was scheduled ([ticket] is old), or
    /// was stopped.
    private func finish(_ voiceId: String, ticket: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let v = self.voices[voiceId], v.endTicket == ticket, !v.loop else { return }
            self.voices.removeValue(forKey: voiceId)
            self.detachVoice(v)
            self.streamHandler.emitVoiceEnded(voiceId)
        }
    }

    private func detachVoice(_ v: Voice) {
        engine.detach(v.playerNode); engine.detach(v.pitchNode); engine.detach(v.panNode)
        for n in v.effectNodes { engine.detach(n) }
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
