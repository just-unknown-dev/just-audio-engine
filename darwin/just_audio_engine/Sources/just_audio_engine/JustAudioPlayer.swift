import AVFoundation
#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif

// The AVAudioEngine player of iOS and macOS: one source for both. Every
// method runs on the main (platform) thread; work done elsewhere (decoding,
// AVAudioPlayerNode completions) comes back to it before touching state.

// MARK: - Event stream handler

final class JustAudioEventHandler: NSObject, FlutterStreamHandler {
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

// MARK: - Sources and voices

/// A loaded sound: decoded into [buffer], or (streamed) the file at [url],
/// read by each voice as it plays.
private final class Source {
    let format: AVAudioFormat
    let buffer: AVAudioPCMBuffer?
    let url: URL?

    init(format: AVAudioFormat, buffer: AVAudioPCMBuffer?, url: URL?) {
        self.format = format
        self.buffer = buffer
        self.url = url
    }
}

/// A voice's chain: playerNode → pitchNode → [lowPassNode] → [effects] →
/// panNode → mainMixer. Its volume is panNode's output volume and its pan
/// is panNode's pan into the main mixer, each set in that one place only.
private final class Voice {
    let playerNode = AVAudioPlayerNode()
    let pitchNode = AVAudioUnitTimePitch()
    /// Spatial voices only: the low-pass that muffles them with distance.
    let lowPassNode: AVAudioUnitEQ?
    let panNode = AVAudioMixerNode()
    /// What it plays: the voice holds it, so disposing of the source while
    /// it plays frees nothing the engine still reads.
    let source: Source
    var volume: Float
    var effectNodes: [AVAudioNode] = []
    var loop: Bool
    var paused = false
    /// Bumped each time [loop] changes: an end scheduled before then is not
    /// the voice's end.
    var endTicket = 0
    /// Bumped by each fade, by cancelFade and by any volume set: an older
    /// fade stops.
    var fadeGeneration = 0
    /// A streamed voice's passes of its file scheduled and not yet played.
    var pendingPasses = 0

    init(source: Source, volume: Float, loop: Bool, spatial: Bool) {
        self.source = source
        self.volume = volume
        self.loop = loop
        lowPassNode = spatial ? AVAudioUnitEQ(numberOfBands: 1) : nil
    }

    var format: AVAudioFormat { source.format }

    /// The last node of the voice's own chain: effects go in after it,
    /// ahead of panNode.
    var preEffects: AVAudioNode { lowPassNode ?? pitchNode }
}

// MARK: - Player

final class JustAudioEnginePlayer: NSObject {

    private var engine = AVAudioEngine()
    private var sources: [String: Source] = [:]
    private var voices: [String: Voice] = [:]
    private var globalVolume: Float = 1.0
    private var sourceCounter = 0
    private var voiceCounter = 0
    /// Bumped by each initialize and dispose: a load finishing for an
    /// older session is let go.
    private var session = 0
    private var observers: [NSObjectProtocol] = []
    private let loadQueue = DispatchQueue(label: "com.justunknown.justaudioengine.load", qos: .userInitiated)

    let streamHandler = JustAudioEventHandler()

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: Lifecycle

    func initialize() -> Bool {
        // A hot restart initializes again without having disposed. Start
        // clean, or the last session's voices play on.
        if engine.isRunning || !voices.isEmpty || !sources.isEmpty {
            dispose()
        }
        session += 1
        configureSession()
        observe()
        // The global volume is applied once, here at the main mixer, never
        // in a voice.
        engine.mainMixerNode.outputVolume = globalVolume
        do {
            try engine.start()
        } catch {
            print("JustAudioEnginePlayer: engine start error: \(error)")
            return false
        }
        return true
    }

    func dispose() {
        session += 1
        for (_, voice) in voices {
            voice.playerNode.stop()
            detachVoice(voice)
        }
        voices.removeAll()
        sources.removeAll()
        engine.stop()
    }

    /// A game's sound: mixed with other apps' audio, and quiet when the
    /// ring/silent switch is set to silent.
    private func configureSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.ambient, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            print("JustAudioEnginePlayer: AVAudioSession error: \(error)")
        }
        #endif
    }

    /// The engine stops itself when the output changes (headphones, a
    /// Bluetooth device, a new sample rate) and, on iOS, when an
    /// interruption (a call, Siri, an alarm) begins. It is started again
    /// when they are over, or else by the next sound asked for.
    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let self = self, (note.object as AnyObject?) === self.engine else { return }
            self.restart()
        })
        #if os(iOS)
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self?.restart()
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.rebuild()
        })
        #endif
    }

    /// Starts the stopped engine again, and the voices that were playing.
    private func restart() {
        guard !engine.isRunning else { return }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        do {
            try engine.start()
        } catch {
            print("JustAudioEnginePlayer: engine restart error: \(error)")
            return
        }
        for voice in voices.values where !voice.paused && !voice.playerNode.isPlaying {
            voice.playerNode.play()
        }
    }

    /// Whether the engine runs, after starting it again if it had stopped:
    /// a player node played on a stopped engine raises an exception.
    private func ensureRunning() -> Bool {
        if !engine.isRunning { restart() }
        return engine.isRunning
    }

    /// The media services were reset: the engine and its nodes are gone. A
    /// new engine takes over; the voices that were playing have ended.
    private func rebuild() {
        let ended = Array(voices.keys)
        voices.removeAll()
        engine = AVAudioEngine()
        engine.mainMixerNode.outputVolume = globalVolume
        configureSession()
        do {
            try engine.start()
        } catch {
            print("JustAudioEnginePlayer: engine rebuild error: \(error)")
        }
        for id in ended { streamHandler.emitVoiceEnded(id) }
    }

    // MARK: Source management

    /// Loads [path], an asset key, off the main thread: decoded into memory,
    /// or (streamed) just opened. Answers [done] on the main thread.
    func loadSource(path: String, stream: Bool, done: @escaping ([String: Any?]) -> Void) {
        // [path] is the asset's key (`assets/…`, `packages/<name>/…`), and
        // Flutter keeps assets in App.framework's flutter_assets.
        let url = Bundle.main.bundleURL.appendingPathComponent(
            FlutterDartProject.lookupKey(forAsset: path))
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("JustAudioEnginePlayer: asset not found: \(path)")
            done(["sourceId": nil])
            return
        }
        let loading = session
        loadQueue.async { [weak self] in
            var source: Source?
            do {
                let file = try AVAudioFile(forReading: url)
                let format = file.processingFormat
                if stream {
                    source = Source(format: format, buffer: nil, url: url)
                } else if let buffer = AVAudioPCMBuffer(
                    pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) {
                    try file.read(into: buffer)
                    source = Source(format: format, buffer: buffer, url: nil)
                }
            } catch {
                print("JustAudioEnginePlayer: loadSource error: \(error)")
            }
            let loaded = source
            DispatchQueue.main.async {
                guard let self = self, let source = loaded, self.session == loading else {
                    done(["sourceId": nil])
                    return
                }
                self.sourceCounter += 1
                let sourceId = "src_\(self.sourceCounter)"
                self.sources[sourceId] = source
                done(["sourceId": sourceId])
            }
        }
    }

    func disposeSource(sourceId: String) {
        // A voice playing it holds it, and plays on.
        sources.removeValue(forKey: sourceId)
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
        guard let source = sources[sourceId], ensureRunning() else { return ["voiceId": nil] }

        voiceCounter += 1
        let voiceId = "v_\(voiceCounter)"
        let voice = Voice(source: source, volume: Float(volume.clamped(to: 0...1)), loop: loop, spatial: spatial)
        let format = source.format

        voice.pitchNode.pitch = cents(forPitch: pitch)
        voice.pitchNode.rate  = rate(forSpeed: speed)

        engine.attach(voice.playerNode)
        engine.attach(voice.pitchNode)
        engine.attach(voice.panNode)
        engine.connect(voice.playerNode, to: voice.pitchNode, format: format)
        if let lowPassNode = voice.lowPassNode {
            // A spatial voice gets its low-pass now, open or not, so that
            // setVoiceMixes can close it later.
            lowPassNode.bands[0].filterType = .lowPass
            setLowPass(lowPassNode, cutoff: lowPass, sampleRate: format.sampleRate)
            engine.attach(lowPassNode)
            engine.connect(voice.pitchNode, to: lowPassNode, format: format)
            engine.connect(lowPassNode, to: voice.panNode, format: format)
        } else {
            engine.connect(voice.pitchNode, to: voice.panNode, format: format)
        }
        // Wired once, here: a spatial voice reaches the main mixer in mono,
        // so a stereo source is folded and then panned as a point.
        engine.connect(voice.panNode, to: engine.mainMixerNode,
                       format: mixFormat(of: format, spatial: spatial))

        voice.panNode.pan          = Float(pan).clamped(to: -1...1)
        voice.panNode.outputVolume = voice.volume
        voices[voiceId] = voice

        if source.url != nil {
            // Read from its file as it plays; a looping one keeps a pass
            // queued behind the one playing.
            schedulePass(voice, voiceId: voiceId)
            if loop { schedulePass(voice, voiceId: voiceId) }
        } else if let buffer = source.buffer {
            if loop {
                voice.playerNode.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            } else {
                voice.playerNode.scheduleBuffer(
                    buffer, at: nil, options: .interrupts, completionCallbackType: .dataPlayedBack
                ) { [weak self] _ in
                    self?.finish(voiceId, ticket: 0)
                }
            }
        }
        voice.playerNode.play()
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
        guard let voice = voices[voiceId] else { return }
        voice.paused = true
        voice.playerNode.pause()
    }

    func resume(voiceId: String) {
        guard let voice = voices[voiceId], ensureRunning() else { return }
        voice.paused = false
        voice.playerNode.play()
    }

    /// Sets the voice's volume: a fade running on it stops.
    func setVolume(voiceId: String, volume: Double) {
        guard let voice = voices[voiceId] else { return }
        voice.fadeGeneration += 1
        applyVolume(voice, volume)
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
            guard let voice = voices[id] else { continue }
            // The mix sets the volume from now on: a fade running stops.
            voice.fadeGeneration += 1
            applyVolume(voice, values[at])
            voice.panNode.pan     = Float(values[at + 1]).clamped(to: -1...1)
            voice.pitchNode.pitch = cents(forPitch: values[at + 2])
            if let lowPassNode = voice.lowPassNode {
                setLowPass(lowPassNode, cutoff: values[at + 3], sampleRate: voice.format.sampleRate)
            }
        }
    }

    func setLoop(voiceId: String, loop: Bool) {
        guard let voice = voices[voiceId], voice.loop != loop else { return }
        voice.loop = loop
        voice.endTicket += 1
        if voice.source.url != nil {
            // A streamed voice: a pass ending goes round again, or (with a
            // pass already queued behind it, which plays out) ends.
            if loop && voice.pendingPasses < 2 { schedulePass(voice, voiceId: voiceId) }
            return
        }
        guard let buffer = voice.source.buffer else { return }
        let ticket = voice.endTicket
        if loop {
            // A buffer being played cannot be made to loop: queue the sound
            // again, looping, behind the pass that is playing.
            voice.playerNode.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            return
        }
        // Finish the pass that is playing, then end: a frame of silence takes
        // over at the end of the loop.
        guard let tail = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: 1) else { return }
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

    /// Whether the voice is still there: playing or paused.
    func isVoiceActive(voiceId: String) -> Bool {
        return voices[voiceId] != nil
    }

    func setProtected(voiceId: String, protect: Bool) {
        // Voices are kept or let go in Dart (its voice pool): nothing here.
    }

    func fadeVolume(voiceId: String, target: Double, durationMs: Int) {
        guard let voice = voices[voiceId] else { return }
        // A fade already running on this voice stops where it is.
        voice.fadeGeneration += 1
        let generation = voice.fadeGeneration
        guard durationMs > 0 else {
            applyVolume(voice, target)
            return
        }
        let steps = 50
        let interval = Double(durationMs) / 1000.0 / Double(steps)
        let start = Double(voice.volume)
        let delta = (target - start) / Double(steps)
        for i in 1...steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * interval) { [weak self] in
                // Stopped, cancelled, set, or another fade took over.
                guard let self = self, let voice = self.voices[voiceId],
                      voice.fadeGeneration == generation else { return }
                self.applyVolume(voice, start + delta * Double(i))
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

    // MARK: Effects

    /// The voice's effects, in order, in place of the ones it had.
    func setEffects(voiceId: String, effects: [[String: Any]]) {
        guard let voice = voices[voiceId] else { return }
        clearEffects(voice)
        let nodes = effects.compactMap(makeEffect)
        guard !nodes.isEmpty else { return }
        // [pitchNode or lowPassNode] → effects → panNode. panNode keeps its
        // own link to the main mixer, and with it the voice's pan, volume
        // and (spatial) mono fold; a spatial voice's low-pass stays ahead.
        for node in nodes { engine.attach(node) }
        engine.disconnectNodeOutput(voice.preEffects)
        var last = voice.preEffects
        for node in nodes {
            engine.connect(last, to: node, format: voice.format)
            last = node
        }
        engine.connect(last, to: voice.panNode, format: voice.format)
        voice.effectNodes = nodes
    }

    private func clearEffects(_ voice: Voice) {
        guard !voice.effectNodes.isEmpty else { return }
        for node in voice.effectNodes {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
        voice.effectNodes = []
        engine.connect(voice.preEffects, to: voice.panNode, format: voice.format)
    }

    /// One effect's node: reverb, lowpass, highpass or eq; nil for any other.
    private func makeEffect(_ effect: [String: Any]) -> AVAudioNode? {
        let params = (effect["params"] as? [String: Any]) ?? [:]
        func number(_ key: String, _ fallback: Double) -> Double {
            (params[key] as? NSNumber)?.doubleValue ?? fallback
        }
        switch effect["type"] as? String {
        case "reverb":
            let reverb = AVAudioUnitReverb()
            let room = number("roomSize", 0.5)
            reverb.loadFactoryPreset(room < 0.34 ? .smallRoom : room < 0.67 ? .mediumRoom : .largeHall)
            reverb.wetDryMix = Float(number("wetLevel", 0.33).clamped(to: 0...1) * 100)
            return reverb
        case "lowpass", "highpass":
            let eq = AVAudioUnitEQ(numberOfBands: 1)
            let band = eq.bands[0]
            band.filterType = effect["type"] as? String == "lowpass" ? .lowPass : .highPass
            band.frequency  = Float(number("frequency", 1000))
            band.bypass     = false
            return eq
        case "eq":
            let eq = AVAudioUnitEQ(numberOfBands: 1)
            let band = eq.bands[0]
            band.filterType = .parametric
            band.frequency  = Float(number("frequency", 1000))
            band.gain       = Float(number("gain", 0))
            band.bandwidth  = octaves(forQ: number("q", 1))
            band.bypass     = false
            return eq
        default:
            return nil
        }
    }

    // MARK: Private helpers

    private func applyVolume(_ voice: Voice, _ volume: Double) {
        voice.volume = Float(volume.clamped(to: 0...1))
        voice.panNode.outputVolume = voice.volume
    }

    /// Queues one more pass of a streamed voice's file.
    private func schedulePass(_ voice: Voice, voiceId: String) {
        guard let url = voice.source.url, let file = try? AVAudioFile(forReading: url) else { return }
        voice.pendingPasses += 1
        voice.playerNode.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async { self?.passPlayed(voiceId, voice) }
        }
    }

    /// A pass of a streamed voice's file has played (or the voice stopped):
    /// it goes round again, or the voice ends with its last pass.
    private func passPlayed(_ voiceId: String, _ voice: Voice) {
        guard voices[voiceId] === voice else { return }
        voice.pendingPasses -= 1
        if voice.loop {
            schedulePass(voice, voiceId: voiceId)
        } else if voice.pendingPasses <= 0 {
            end(voiceId)
        }
    }

    /// A voice's last pass is over: let it go and say so, unless it was set
    /// to loop, or back, since that pass was scheduled ([ticket] is old), or
    /// was stopped.
    private func finish(_ voiceId: String, ticket: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  let voice = self.voices[voiceId],
                  voice.endTicket == ticket, !voice.loop else { return }
            self.end(voiceId)
        }
    }

    private func end(_ voiceId: String) {
        guard let voice = voices.removeValue(forKey: voiceId) else { return }
        detachVoice(voice)
        streamHandler.emitVoiceEnded(voiceId)
    }

    private func detachVoice(_ voice: Voice) {
        engine.detach(voice.playerNode)
        engine.detach(voice.pitchNode)
        engine.detach(voice.panNode)
        if let lowPassNode = voice.lowPassNode { engine.detach(lowPassNode) }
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

    /// A filter's Q as the bandwidth, in octaves, that AVAudioUnitEQ takes.
    private func octaves(forQ q: Double) -> Float {
        let safe = q > 0 ? q : 1
        let width = 2 / log(2.0) * asinh(1 / (2 * safe))
        return Float(width).clamped(to: 0.05...5.0)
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
