import AVFoundation
import Flutter

// MARK: - Event stream handler

class JustAudioEventHandler: NSObject, FlutterStreamHandler {
    var sink: FlutterEventSink?

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil
        return nil
    }

    func emitVoiceEnded(_ voiceId: String) {
        DispatchQueue.main.async {
            self.sink?(["type": "voiceEnded", "voiceId": voiceId])
        }
    }
}

// MARK: - Voice

private struct Voice {
    let playerNode: AVAudioPlayerNode
    let pitchNode: AVAudioUnitTimePitch
    let panNode: AVAudioMixerNode
    /// What it plays, to queue again when it is set to loop.
    let buffer: AVAudioPCMBuffer
    var volume: Float
    var isProtected: Bool
    var effectNodes: [AVAudioNode]
    var loop: Bool
    /// Bumped each time [loop] changes: an end scheduled before then is not
    /// the voice's end.
    var endTicket = 0
    /// Bumped by each fade and by cancelFade: an older fade stops.
    var fadeGeneration = 0
}

// MARK: - Player

class JustAudioEnginePlayer: NSObject {

    private var engine = AVAudioEngine()
    private var environmentNode: AVAudioEnvironmentNode?

    /// sourceId → AVAudioPCMBuffer
    private var buffers: [String: AVAudioPCMBuffer] = [:]

    /// voiceId → Voice
    private var voices: [String: Voice] = [:]

    private var globalVolume: Float = 1.0
    private var sourceCounter = 0
    private var voiceCounter = 0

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

        do {
            // Activate audio session on iOS.
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            print("JustAudioEnginePlayer: AVAudioSession error — \(error)")
        }

        // Attach a 3D environment node.
        let env = AVAudioEnvironmentNode()
        engine.attach(env)
        engine.connect(env, to: engine.mainMixerNode, format: nil)
        environmentNode = env

        do {
            try engine.start()
        } catch {
            print("JustAudioEnginePlayer: engine start error — \(error)")
            return false
        }
        return true
    }

    func dispose() {
        for (_, voice) in voices {
            voice.playerNode.stop()
            engine.detach(voice.playerNode)
            engine.detach(voice.pitchNode)
            engine.detach(voice.panNode)
            for node in voice.effectNodes { engine.detach(node) }
        }
        voices.removeAll()
        buffers.removeAll()
        engine.stop()
    }

    // MARK: Source management

    func loadSource(path: String, stream: Bool) -> [String: Any?] {
        sourceCounter += 1
        let sourceId = "src_\(sourceCounter)"

        // [path] is the asset's key (`assets/…`, `packages/<name>/…`), and
        // Flutter keeps assets in App.framework's flutter_assets.
        let url = Bundle.main.bundleURL.appendingPathComponent(
            FlutterDartProject.lookupKey(forAsset: path))
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("JustAudioEnginePlayer: asset not found — \(path)")
            return ["sourceId": nil]
        }
        return loadFromURL(url, sourceId: sourceId)
    }

    private func loadFromURL(_ url: URL, sourceId: String) -> [String: Any?] {
        do {
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            let frameCount = AVAudioFrameCount(file.length)
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                return ["sourceId": nil]
            }
            try file.read(into: buf)
            buffers[sourceId] = buf
            return ["sourceId": sourceId]
        } catch {
            print("JustAudioEnginePlayer: loadSource error — \(error)")
            return ["sourceId": nil]
        }
    }

    func disposeSource(sourceId: String) {
        buffers.removeValue(forKey: sourceId)
    }

    // MARK: Voice control

    func play(
        sourceId: String,
        volume: Double,
        loop: Bool,
        pan: Double,
        pitch: Double,
        speed: Double
    ) -> [String: Any?] {
        guard let buffer = buffers[sourceId] else { return ["voiceId": nil] }

        voiceCounter += 1
        let voiceId = "v_\(voiceCounter)"

        // Build signal chain:
        // playerNode → pitchNode → panNode → mainMixer
        let playerNode = AVAudioPlayerNode()
        let pitchNode  = AVAudioUnitTimePitch()
        let panNode    = AVAudioMixerNode()

        pitchNode.pitch  = Float(pitch)  * 1200 - 1200  // cents: pitch=1→0¢,  2→+1200¢
        pitchNode.rate   = Float(speed)
        panNode.pan      = Float(pan).clamped(to: -1...1)
        panNode.outputVolume = Float((volume * Double(globalVolume)).clamped(to: 0...1))

        engine.attach(playerNode)
        engine.attach(pitchNode)
        engine.attach(panNode)

        engine.connect(playerNode, to: pitchNode,  format: buffer.format)
        engine.connect(pitchNode,  to: panNode,    format: buffer.format)
        engine.connect(panNode,    to: engine.mainMixerNode, format: nil)

        let voice = Voice(
            playerNode: playerNode,
            pitchNode:  pitchNode,
            panNode:    panNode,
            buffer:     buffer,
            volume:     Float(volume),
            isProtected: false,
            effectNodes: [],
            loop:       loop
        )
        voices[voiceId] = voice

        if loop {
            playerNode.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
        } else {
            playerNode.scheduleBuffer(
                buffer, at: nil, options: .interrupts, completionCallbackType: .dataPlayedBack
            ) { [weak self] _ in
                self?.finish(voiceId, ticket: 0)
            }
        }

        playerNode.volume = Float((volume * Double(globalVolume)).clamped(to: 0...1))
        playerNode.play()

        return ["voiceId": voiceId]
    }

    func stop(voiceId: String) {
        guard let voice = voices.removeValue(forKey: voiceId) else { return }
        voice.playerNode.stop()
        detachVoice(voice)
    }

    func pause(voiceId: String) {
        voices[voiceId]?.playerNode.pause()
    }

    func resume(voiceId: String) {
        voices[voiceId]?.playerNode.play()
    }

    func setVolume(voiceId: String, volume: Double) {
        guard var voice = voices[voiceId] else { return }
        voice.volume = Float(volume)
        voices[voiceId] = voice
        voice.playerNode.volume = Float((volume * Double(globalVolume)).clamped(to: 0...1))
    }

    func setLoop(voiceId: String, loop: Bool) {
        guard var voice = voices[voiceId], voice.loop != loop else { return }
        voice.loop = loop
        voice.endTicket += 1
        let ticket = voice.endTicket
        voices[voiceId] = voice
        if loop {
            // A buffer being played cannot be made to loop: queue the sound
            // again, looping, behind the pass that is playing.
            voice.playerNode.scheduleBuffer(voice.buffer, at: nil, options: .loops, completionHandler: nil)
            return
        }
        // Finish the pass that is playing, then end: a frame of silence takes
        // over at the end of the loop.
        guard let tail = AVAudioPCMBuffer(pcmFormat: voice.buffer.format, frameCapacity: 1) else { return }
        tail.frameLength = 1
        if let channels = tail.floatChannelData {
            for c in 0..<Int(tail.format.channelCount) { channels[c][0] = 0 }
        }
        voice.playerNode.scheduleBuffer(
            tail, at: nil, options: .interruptsAtLoop, completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            self?.finish(voiceId, ticket: ticket)
        }
    }

    func setPan(voiceId: String, pan: Double) {
        voices[voiceId]?.panNode.pan = Float(pan).clamped(to: -1...1)
    }

    func setPitch(voiceId: String, pitch: Double) {
        // AVAudioUnitTimePitch.pitch is in cents. 0 = original.
        let cents = Float((pitch - 1.0) * 1200)
        voices[voiceId]?.pitchNode.pitch = cents
    }

    func setSpeed(voiceId: String, speed: Double) {
        voices[voiceId]?.pitchNode.rate = Float(speed).clamped(to: 0.25...4.0)
    }

    func isVoiceActive(voiceId: String) -> Bool {
        return voices[voiceId]?.playerNode.isPlaying ?? false
    }

    func setProtected(voiceId: String, protect: Bool) {
        voices[voiceId]?.isProtected = protect
    }

    func fadeVolume(voiceId: String, target: Double, durationMs: Int) {
        guard var voice = voices[voiceId] else { return }
        // A fade already running on this voice stops where it is.
        voice.fadeGeneration += 1
        let generation = voice.fadeGeneration
        voices[voiceId] = voice
        let steps = 50
        let interval = Double(durationMs) / 1000.0 / Double(steps)
        let startVol = Double(voice.volume)
        let delta = (target - startVol) / Double(steps)

        for i in 1...steps {
            let delay = Double(i) * interval
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                // Cancelled, or another fade took over.
                guard let self = self, self.voices[voiceId]?.fadeGeneration == generation else { return }
                let v = (startVol + delta * Double(i)).clamped(to: 0...1)
                self.setVolume(voiceId: voiceId, volume: v)
            }
        }
    }

    func cancelFade(voiceId: String) {
        voices[voiceId]?.fadeGeneration += 1
    }

    func setGlobalVolume(volume: Double) {
        globalVolume = Float(volume.clamped(to: 0...1))
        for (_, voice) in voices {
            let v = Float((Double(voice.volume) * Double(globalVolume)).clamped(to: 0...1))
            voice.playerNode.volume = v
        }
    }

    // MARK: 3D audio

    func set3DPosition(voiceId: String, x: Double, y: Double, z: Double) {
        guard let voice = voices[voiceId],
              let env = environmentNode else { return }

        // Re-route through environment node for HRTF.
        let format = voice.playerNode.outputFormat(forBus: 0)
        engine.connect(voice.panNode, to: env, format: format)
        voice.playerNode.position = AVAudio3DPoint(x: Float(x), y: Float(y), z: Float(z))
    }

    func setListener3D(px: Double, py: Double, pz: Double,
                       fx: Double, fy: Double, fz: Double,
                       ux: Double, uy: Double, uz: Double) {
        environmentNode?.listenerPosition  = AVAudio3DPoint(x: Float(px), y: Float(py), z: Float(pz))
        environmentNode?.listenerAngularOrientation = AVAudio3DAngularOrientation(
            yaw: Float(atan2(fx, fz) * 180 / Double.pi),
            pitch: Float(asin(fy) * 180 / Double.pi),
            roll: 0
        )
    }

    // MARK: DSP effects

    func setEffect(voiceId: String, effectType: String, params: [String: Double]) {
        clearEffects(voiceId: voiceId)
        guard var voice = voices[voiceId] else { return }

        var effectNode: AVAudioNode?

        switch effectType {
        case "reverb":
            let reverb = AVAudioUnitReverb()
            reverb.loadFactoryPreset(.mediumRoom)
            reverb.wetDryMix = Float((params["wetLevel"] ?? 0.33) * 100)
            effectNode = reverb

        case "lowpass":
            let eq = AVAudioUnitEQ(numberOfBands: 1)
            eq.bands[0].filterType  = .lowPass
            eq.bands[0].frequency   = Float(params["frequency"] ?? 800)
            eq.bands[0].bandwidth   = Float(params["q"] ?? 1.0)
            eq.bands[0].bypass      = false
            effectNode = eq

        case "highpass":
            let eq = AVAudioUnitEQ(numberOfBands: 1)
            eq.bands[0].filterType  = .highPass
            eq.bands[0].frequency   = Float(params["frequency"] ?? 200)
            eq.bands[0].bypass      = false
            effectNode = eq

        case "eq":
            let eq = AVAudioUnitEQ(numberOfBands: 1)
            eq.bands[0].filterType  = .parametric
            eq.bands[0].frequency   = Float(params["frequency"] ?? 1000)
            eq.bands[0].gain        = Float(params["gain"] ?? 0)
            eq.bands[0].bandwidth   = Float(params["q"] ?? 1.0)
            eq.bands[0].bypass      = false
            effectNode = eq

        case "distortion":
            let dist = AVAudioUnitDistortion()
            dist.loadFactoryPreset(.drumsBitBrush)
            dist.wetDryMix = Float((params["drive"] ?? 0.5) * 100)
            effectNode = dist

        default: break
        }

        guard let node = effectNode else { return }

        engine.attach(node)

        // Rewire: panNode → effectNode → mainMixer
        let format = voice.panNode.outputFormat(forBus: 0)
        engine.disconnectNodeOutput(voice.panNode)
        engine.connect(voice.panNode,  to: node,                   format: format)
        engine.connect(node,           to: engine.mainMixerNode,   format: nil)

        voice.effectNodes = [node]
        voices[voiceId] = voice
    }

    func clearEffects(voiceId: String) {
        guard var voice = voices[voiceId] else { return }
        for node in voice.effectNodes {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
        // Reattach panNode → mainMixer
        engine.connect(voice.panNode, to: engine.mainMixerNode, format: nil)
        voice.effectNodes = []
        voices[voiceId] = voice
    }

    // MARK: Private helpers

    /// A voice's last pass is over: let it go and say so — unless it was set
    /// to loop, or back, since that pass was scheduled ([ticket] is old), or
    /// was stopped.
    private func finish(_ voiceId: String, ticket: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  let voice = self.voices[voiceId],
                  voice.endTicket == ticket, !voice.loop else { return }
            self.voices.removeValue(forKey: voiceId)
            self.detachVoice(voice)
            self.streamHandler.emitVoiceEnded(voiceId)
        }
    }

    private func detachVoice(_ voice: Voice) {
        engine.detach(voice.playerNode)
        engine.detach(voice.pitchNode)
        engine.detach(voice.panNode)
        for node in voice.effectNodes { engine.detach(node) }
    }
}

// MARK: - Comparable clamp helper

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
