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

/// A voice's chain: playerNode → pitchNode → [lowPassNode] → [effect] →
/// panNode → mainMixer. Its volume is panNode's output volume and its pan
/// is panNode's pan into the main mixer — each set in that one place only.
private struct Voice {
    let playerNode: AVAudioPlayerNode
    let pitchNode: AVAudioUnitTimePitch
    /// Spatial voices only: the low-pass that muffles them with distance.
    let lowPassNode: AVAudioUnitEQ?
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
    /// Bumped by each fade, by cancelFade and by setVoiceMixes: an older
    /// fade stops.
    var fadeGeneration = 0

    /// The last node of the voice's own chain: effects go in after it,
    /// ahead of panNode.
    var preEffects: AVAudioNode {
        if let lowPass = lowPassNode { return lowPass }
        return pitchNode
    }
}

// MARK: - Player

class JustAudioEnginePlayer: NSObject {

    private var engine = AVAudioEngine()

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
        // clean, or the last session's voices play on.
        if engine.isRunning || !voices.isEmpty || !buffers.isEmpty {
            dispose()
        }

        do {
            // Activate audio session on iOS.
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            print("JustAudioEnginePlayer: AVAudioSession error — \(error)")
        }

        // The global volume is applied once, here at the main mixer — never
        // in a voice.
        engine.mainMixerNode.outputVolume = globalVolume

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
            detachVoice(voice)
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
        speed: Double,
        spatial: Bool,
        lowPass: Double
    ) -> [String: Any?] {
        guard let buffer = buffers[sourceId] else { return ["voiceId": nil] }

        voiceCounter += 1
        let voiceId = "v_\(voiceCounter)"

        // Build signal chain:
        // playerNode → pitchNode → [lowPassNode] → panNode → mainMixer
        let playerNode = AVAudioPlayerNode()
        let pitchNode  = AVAudioUnitTimePitch()
        let panNode    = AVAudioMixerNode()
        // A spatial voice gets its low-pass now, open or not, so that
        // setVoiceMixes can close it later; any other voice never has one.
        let lowPassNode: AVAudioUnitEQ? = spatial ? AVAudioUnitEQ(numberOfBands: 1) : nil

        pitchNode.pitch = cents(forPitch: pitch)
        pitchNode.rate  = rate(forSpeed: speed)

        engine.attach(playerNode)
        engine.attach(pitchNode)
        engine.attach(panNode)

        engine.connect(playerNode, to: pitchNode, format: buffer.format)
        if let lp = lowPassNode {
            lp.bands[0].filterType = .lowPass
            setLowPass(lp, cutoff: lowPass, sampleRate: buffer.format.sampleRate)
            engine.attach(lp)
            engine.connect(pitchNode, to: lp,      format: buffer.format)
            engine.connect(lp,        to: panNode, format: buffer.format)
        } else {
            engine.connect(pitchNode, to: panNode, format: buffer.format)
        }
        // Wired once, here: a spatial voice reaches the main mixer in mono,
        // so a stereo source is folded and then panned as a point.
        engine.connect(panNode, to: engine.mainMixerNode,
                       format: mixFormat(of: buffer.format, spatial: spatial))

        let vol = Float(volume.clamped(to: 0...1))
        panNode.pan          = Float(pan).clamped(to: -1...1)
        panNode.outputVolume = vol

        let voice = Voice(
            playerNode:  playerNode,
            pitchNode:   pitchNode,
            lowPassNode: lowPassNode,
            panNode:     panNode,
            buffer:      buffer,
            volume:      vol,
            isProtected: false,
            effectNodes: [],
            loop:        loop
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

        playerNode.play()

        return ["voiceId": voiceId]
    }

    func stop(voiceId: String) {
        guard let voice = voices.removeValue(forKey: voiceId) else { return }
        voice.playerNode.stop()
        detachVoice(voice)
    }

    func stopMany(ids: [String]) {
        for id in ids { stop(voiceId: id) }
    }

    func pause(voiceId: String) {
        voices[voiceId]?.playerNode.pause()
    }

    func resume(voiceId: String) {
        voices[voiceId]?.playerNode.play()
    }

    func setVolume(voiceId: String, volume: Double) {
        guard var voice = voices[voiceId] else { return }
        voice.volume = Float(volume.clamped(to: 0...1))
        voices[voiceId] = voice
        voice.panNode.outputVolume = voice.volume
    }

    func setVolumes(ids: [String], values: [Double]) {
        for (i, id) in ids.enumerated() where i < values.count {
            setVolume(voiceId: id, volume: values[i])
        }
    }

    /// Places voices, a frame's worth at once: [values] holds gain, pan,
    /// pitch and low-pass cutoff for each of [ids], in order. Voices that
    /// have gone are skipped.
    func setVoiceMixes(ids: [String], values: [Double]) {
        for (i, id) in ids.enumerated() {
            let at = i * 4
            guard at + 3 < values.count else { break }
            guard var voice = voices[id] else { continue }
            // The mix sets the volume from now on: a fade running stops.
            voice.fadeGeneration += 1
            voice.volume = Float(values[at].clamped(to: 0...1))
            voices[id] = voice
            voice.panNode.outputVolume = voice.volume
            voice.panNode.pan          = Float(values[at + 1]).clamped(to: -1...1)
            voice.pitchNode.pitch      = cents(forPitch: values[at + 2])
            if let lowPass = voice.lowPassNode {
                setLowPass(lowPass, cutoff: values[at + 3], sampleRate: voice.buffer.format.sampleRate)
            }
        }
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

    // Pitch and speed are the time-pitch unit's two separate controls:
    // setting one leaves the other be.

    func setPitch(voiceId: String, pitch: Double) {
        voices[voiceId]?.pitchNode.pitch = cents(forPitch: pitch)
    }

    func setSpeed(voiceId: String, speed: Double) {
        voices[voiceId]?.pitchNode.rate = rate(forSpeed: speed)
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
        engine.mainMixerNode.outputVolume = globalVolume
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

        // Rewire: [pitchNode or lowPassNode] → effectNode → panNode. panNode
        // keeps its own link to the main mixer — and with it the voice's
        // pan, volume and (spatial) mono fold; a spatial voice's low-pass
        // stays ahead of the effect.
        let pre = voice.preEffects
        engine.disconnectNodeOutput(pre)
        engine.connect(pre,  to: node,          format: voice.buffer.format)
        engine.connect(node, to: voice.panNode, format: voice.buffer.format)

        voice.effectNodes = [node]
        voices[voiceId] = voice
    }

    func clearEffects(voiceId: String) {
        guard var voice = voices[voiceId], !voice.effectNodes.isEmpty else { return }
        for node in voice.effectNodes {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
        // Reconnect [pitchNode or lowPassNode] → panNode
        engine.connect(voice.preEffects, to: voice.panNode, format: voice.buffer.format)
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
        if let lowPass = voice.lowPassNode { engine.detach(lowPass) }
        for node in voice.effectNodes { engine.detach(node) }
    }

    /// A pitch ratio (1 = as recorded, 2 = an octave up) in the time-pitch
    /// unit's cents, within its range.
    private func cents(forPitch ratio: Double) -> Float {
        guard ratio > 0, ratio.isFinite else { return 0 }
        return Float(1200 * log2(ratio)).clamped(to: -2400...2400)
    }

    /// A speed (1 = as recorded) as the time-pitch unit's rate.
    private func rate(forSpeed speed: Double) -> Float {
        return Float(speed).clamped(to: 0.25...4.0)
    }

    /// The format a voice reaches the main mixer in: its own, or mono for a
    /// spatial voice, so the main mixer pans it as a point.
    private func mixFormat(of format: AVAudioFormat, spatial: Bool) -> AVAudioFormat {
        guard spatial, format.channelCount != 1 else { return format }
        return AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1) ?? format
    }

    /// Sets a spatial voice's low-pass to [cutoff] Hz; 0, or past what the
    /// sound can hold (20 kHz, or half its sample rate), leaves it open.
    private func setLowPass(_ eq: AVAudioUnitEQ, cutoff: Double, sampleRate: Double) {
        let band = eq.bands[0]
        let open = cutoff <= 0 || cutoff >= min(20000, sampleRate / 2)
        if !open { band.frequency = Float(max(cutoff, 20)) }
        band.bypass = open
    }
}

// MARK: - Comparable clamp helper

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
