import AVFoundation
import AudioToolbox

/// Maps between unrolled transport "x" beats (count-in, then song position, then repeating loop passes) and host time.
struct Timeline {
    var h0: Double = 0          // host seconds at x0
    var x0: Double = 0          // first x (negative offset during count-in)
    var spb: Double = 0.5
    var b0: Double = 0          // beat where the music starts
    var looping: Bool = false
    var loopStart: Double = 0
    var loopEnd: Double = 0

    var loopLength: Double { loopEnd - loopStart }

    func x(atHost t: Double) -> Double { x0 + (t - h0) / spb }
    func host(atX x: Double) -> Double { h0 + (x - x0) * spb }

    /// The song beat and loop pass for an unrolled position.
    func fold(_ x: Double) -> (beat: Double, pass: Int) {
        if looping && loopLength > 1e-9 && x >= loopEnd {
            let k = floor((x - loopEnd) / loopLength) + 1
            return (loopStart + (x - loopEnd - (k - 1) * loopLength), Int(k))
        }
        return (x, 0)
    }

    /// Calls `body(foldedStart, foldedEnd, offsetX, endsAtWrap)` for each contiguous piece of [from, to).
    func walk(from: Double, to: Double, _ body: (Double, Double, Double, Bool) -> Void) {
        var cx = from
        var guardCount = 0
        while cx < to - 1e-12 && guardCount < 64 {
            guardCount += 1
            var segEnd = to
            var boundary: Double? = nil
            if looping && loopLength > 1e-9 {
                if cx < loopEnd {
                    boundary = loopEnd
                } else {
                    let k = floor((cx - loopEnd) / loopLength) + 1
                    boundary = loopEnd + k * loopLength
                }
                if let b = boundary, b < to { segEnd = b } else { boundary = nil }
            }
            let f = fold(cx)
            body(f.beat, f.beat + (segEnd - cx), cx - f.beat, boundary != nil)
            cx = segEnd
        }
    }
}

struct PlayRequest {
    var fromBeat: Double
    var cycle: ClosedRange<Double>?
    var countInBeats: Double
    var clickEnabled: Bool
    var clickVolume: Float
    var recordAudioTrack: UUID?
    var recordMIDI: Bool
    var latencySeconds: Double
    /// Chosen by the caller for every play request and echoed in the StopResult,
    /// so a result that arrives after a newer play request can be recognised as stale.
    var generation: Int = 0
    /// The track a recording goes to (audio or instrument). Echoed in the StopResult.
    var recordTrackID: UUID? = nil
    /// Plays one take (or the comp) of one region with its track soloed, without changing the song.
    var audition: Audition? = nil
    /// Stops by itself at this beat (used by auditions, which never loop or record).
    var stopAtBeat: Double? = nil
}

struct StopResult {
    var endBeat: Double
    var startBeat: Double
    var loop: ClosedRange<Double>?
    var countInBeats: Double
    var spb: Double
    var hostStart: Double
    var passes: Int
    var audio: RecordedAudio?
    var audioTrackID: UUID?
    var audioError: String?
    var midiNotes: [AbsNote]
    var pedal: [PedalEvent]
    var recordedMIDI: Bool
    var latencySeconds: Double
    var wasRecordingAudio: Bool
    var generation: Int = 0
    var recordTrackID: UUID? = nil

    /// True when this stop ended a recording whose take must be committed.
    var hasRecording: Bool { wasRecordingAudio || recordedMIDI }
}

private struct SchedEvent {
    var beat: Double
    var order: UInt8      // 0 note off, 1 pedal up, 2 pedal down, 3 note on
    var pitch: UInt8
    var vel: UInt8
    var track: Int
}

private struct SchedTrack {
    var id: UUID
    var sampler: AVAudioUnitSampler?
    var audible: Bool
    var midiBlock: AUScheduleMIDIEventBlock?
}

private struct StructureItem: Equatable {
    var id: UUID
    var kind: TrackKind
    var instrument: InstrumentKind
}

/// A recorded MIDI message: `x` is the unrolled transport position, `beat` the folded song beat.
private struct MIDIRec {
    var x: Double
    var beat: Double
    var pitch: Int
    var vel: Int
    var on: Bool
}

/// Live audio engine: graph, transport, MIDI and audio scheduling, metronome and recording.
final class AudioEngine {
    /// Called on the main thread whenever the transport stops (user, end of song, or error).
    var onStopped: ((StopResult) -> Void)?

    /// `AUEventSampleTimeImmediate` (0xffffffff00000000), spelled out so it does not depend on macro import.
    private static let immediateSampleTime = Int64(bitPattern: UInt64(0xFFFF_FFFF_0000_0000))
    /// Apple allows adding an offset of less than 4096 frames to the immediate sample time.
    private static let maxEventOffset: Double = 4000
    /// Gain after the live master limiter (about -1 dB). Apple's PeakLimiter limits sample peaks at 0 dBFS;
    /// it is not a true-peak limiter, so this only keeps the live mix a little under full scale.
    private static let masterTrim: Float = 0.89

    private let q = DispatchQueue(label: "com.ajthereal.songwriter.audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let graph: AudioGraph
    private let metroPlayer = AVAudioPlayerNode()
    private var clickBuffer: AVAudioPCMBuffer?
    private var accentBuffer: AVAudioPCMBuffer?
    private let recorder = AudioRecorder()
    private let audioDir: URL
    /// Entered for every stop result that is still being delivered (recorded takes are written first).
    private let finishGroup = DispatchGroup()

    // Shared state guarded by `lock`.
    private let lock = NSLock()
    private var shared = Shared()
    private struct Shared {
        var playing = false
        var timeline = Timeline()
        var liveSampler: AVAudioUnitSampler?
        var liveTrackID: UUID?
        var midiRecording = false
        var midiEvents: [MIDIRec] = []
        var pedalEvents: [(beat: Double, down: Bool)] = []
        /// Seconds subtracted from incoming MIDI times so recorded notes line up with what the player heard.
        var midiLatency: Double = 0
    }

    // Queue confined state.
    /// What plays: the song from the session, or a copy of it with the audition's solo and take applied.
    private var song = Song()
    /// The song exactly as the session sent it.
    private var baseSong = Song()
    /// The audition that is playing, if any (set by a play request, cleared when the transport stops).
    private var currentAudition: Audition?
    private var graphBuilt = false
    private var lastStructure: [StructureItem] = []
    private var lastAudioSignature: String = ""
    private var schedTracks: [SchedTrack] = []
    private var events: [SchedEvent] = []
    private var sounding = Set<Int>()
    private var timer: DispatchSourceTimer?
    private var timeline = Timeline()
    private var request: PlayRequest?
    private var midiX: Double = 0
    private var clickX: Double = 0
    private var audioPass: Int = 0
    private var fileCache: [String: AVAudioFile] = [:]
    private var reportedFiles = Set<String>()
    private var inputConnected = false
    private var connectedInputFormat: AVAudioFormat?
    private var inputArmed = false
    private var softwareMonitoring = false
    private var recordingAudioTrack: UUID?
    private var finishing = false
    private var configObserver: NSObjectProtocol?
    private var shutDown = false
    /// Stopped on purpose (the latency test has the microphone): nothing starts the engine until `resume`.
    private var suspended = false
    /// Host time of the latest MIDI event handed to a sampler ahead of time.
    private var queuedUntilHost: Double = 0
    private var midiLookAhead: Double = 0.04
    /// The end of a recording waits a moment for the latency tail; a new take forces it to finish first.
    private var pendingRecordingEnd: (() -> Void)?
    private var pendingRecordingEndID = 0

    init(projectAudioDir: URL) {
        audioDir = projectAudioDir
        graph = AudioGraph(engine: engine)
        graph.soundFontURL = ResourceLocator.soundFontURL
        engine.attach(metroPlayer)
        engine.connect(metroPlayer, to: engine.mainMixerNode, fromBus: 0, toBus: 2, format: graph.mono)
        clickBuffer = makeClick(freq: 1000, amp: 0.5, ms: 30)
        accentBuffer = makeClick(freq: 1600, amp: 0.8, ms: 30)
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.configChanged()
        }
    }

    deinit {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        timer?.cancel()
        if engine.isRunning { engine.stop() }
    }

    /// Stops everything synchronously. Call `finishAll` first so a running take is committed.
    func shutdown() {
        q.sync {
            // A take that is still recording is never dropped: stopTransport delivers it through onStopped.
            if self.isPlaying { self.stopTransport(notify: false) }
            self.runPendingRecordingEnd()
            if self.recorder.tapInstalled { self.recorder.removeTap(from: self.engine.inputNode) }
            self.allNotesOff()
            if self.engine.isRunning { self.engine.stop() }
            self.shutDown = true
        }
    }

    /// Stops the transport (committing a running take) and calls `completion` on the main thread once every
    /// recorded take has been written and delivered. The result of this stop goes to `completion`,
    /// not to `onStopped`; it is nil when nothing was playing. Earlier stops still go to `onStopped`.
    func finishAll(completion: @escaping (StopResult?) -> Void) {
        finish(touchNodes: true, completion: completion)
    }

    /// Like `finishAll`, for after the media services were reset: the old audio objects are not touched,
    /// the take written so far is still delivered, and this engine accepts no more work.
    func abandonAfterMediaReset(completion: @escaping (StopResult?) -> Void) {
        finish(touchNodes: false, completion: completion)
    }

    private func finish(touchNodes: Bool, completion: @escaping (StopResult?) -> Void) {
        q.async {
            var captured: StopResult? = nil
            if !touchNodes {
                self.shutDown = true
                self.timer?.cancel()
                self.timer = nil
            }
            if self.isPlaying {
                self.stopTransport(notify: true, deliver: { r in captured = r }, touchNodes: touchNodes)
            }
            self.runPendingRecordingEnd()
            self.finishGroup.notify(queue: .main) { completion(captured) }
        }
    }

    private func makeClick(freq: Double, amp: Float, ms: Double) -> AVAudioPCMBuffer? {
        let sr = graph.mono.sampleRate
        let n = AVAudioFrameCount(sr * ms / 1000.0)
        guard let b = AVAudioPCMBuffer(pcmFormat: graph.mono, frameCapacity: n), let ch = b.floatChannelData else { return nil }
        b.frameLength = n
        for i in 0..<Int(n) {
            let t = Double(i) / sr
            ch[0][i] = Float(sin(2.0 * Double.pi * freq * t) * exp(-t * 140.0)) * amp
        }
        return b
    }

    // MARK: - Public API (any thread)

    func update(song newSong: Song) {
        let copy = newSong
        q.async { self.applySong(copy) }
    }

    func setLiveTarget(trackID: UUID?) {
        q.async {
            let s = trackID.flatMap { self.graph.sampler(for: $0) }
            self.lock.sync {
                self.shared.liveSampler = s
                self.shared.liveTrackID = trackID
            }
        }
    }

    func setSoftwareMonitoring(_ on: Bool) {
        q.async {
            self.softwareMonitoring = on
            self.graph.monitorMixer.outputVolume = on ? 1 : 0
        }
    }

    func setMetronomeVolume(_ v: Float) {
        q.async { self.metroPlayer.volume = max(0, min(1, v)) }
    }

    /// Which input channel (0-based) is recorded and metered. Clamped to the channels the input has.
    func setInputChannel(_ channel: Int) {
        recorder.inputChannel = channel
    }

    /// Changes the cycle while playing. Ignored while recording (the loop of a take stays fixed)
    /// and when stopped (the next play request carries the cycle).
    func setLoop(_ cycle: ClosedRange<Double>?) {
        q.async {
            guard !self.shutDown, self.isPlaying, !self.isRecordingAnything, var req = self.request else { return }
            var wanted = cycle
            if let c = wanted, c.upperBound - c.lowerBound <= 0.01 { wanted = nil }
            if req.cycle == wanted { return }
            req.cycle = wanted
            self.restartFromCurrentPosition(req)
        }
    }

    /// Re-attaches the input after an audio route change so the armed track's meter keeps working.
    func audioRouteChanged() {
        q.async {
            guard !self.shutDown, !self.suspended, self.inputArmed, self.recordingAudioTrack == nil, self.pendingRecordingEnd == nil else { return }
            if self.recorder.tapInstalled { self.recorder.removeTap(from: self.engine.inputNode) }
            self.restoreInputIfArmed()
        }
    }

    /// Stops the transport, removes the input tap, disconnects the input and stops the engine so another engine
    /// (the latency test) has the microphone and the output to itself. Nothing starts this engine again until
    /// `resume`; an armed input is remembered and reconnected then. Calling it twice does nothing more.
    /// `completion` runs on the main thread once the engine has stopped.
    func suspend(completion: (() -> Void)? = nil) {
        q.async {
            if !self.shutDown && !self.suspended {
                self.suspended = true
                // Callers stop first and never suspend while recording; a take is still never dropped.
                if self.isPlaying { self.stopTransport() }
                self.runPendingRecordingEnd()
                if self.recorder.tapInstalled { self.recorder.removeTap(from: self.engine.inputNode) }
                self.allNotesOff()
                if self.engine.isRunning { self.engine.stop() }
                if self.inputConnected {
                    // Reconnected with the input's format at resume (the test may leave another sample rate).
                    self.engine.disconnectNodeOutput(self.engine.inputNode)
                    self.inputConnected = false
                    self.connectedInputFormat = nil
                }
            }
            completion.map { c in DispatchQueue.main.async { c() } }
        }
    }

    /// Undoes `suspend`: starts the engine and reconnects the armed input and its meter. Does nothing when the
    /// engine is not suspended.
    func resume() {
        q.async {
            guard !self.shutDown, self.suspended else { return }
            self.suspended = false
            do {
                try self.startEngineIfNeeded()
            } catch {
                ErrorCenter.report(error, while: "restart audio after the latency test")
                return
            }
            if self.inputArmed && self.recordingAudioTrack == nil {
                if self.recorder.tapInstalled { self.recorder.removeTap(from: self.engine.inputNode) }
                self.restoreInputIfArmed()
            }
        }
    }

    /// Restarts the engine after an interruption (phone call, another app) has ended.
    func resumeAfterInterruption() {
        q.async {
            guard !self.shutDown, !self.suspended else { return }
            do {
                try self.startEngineIfNeeded()
            } catch {
                ErrorCenter.report(error, while: "restart audio after the interruption")
                return
            }
            if self.inputArmed && self.recordingAudioTrack == nil {
                if self.recorder.tapInstalled { self.recorder.removeTap(from: self.engine.inputNode) }
                self.restoreInputIfArmed()
            }
        }
    }

    var isPlaying: Bool { lock.sync { shared.playing } }

    /// Current song position in beats, or nil when stopped. Negative values mean count-in.
    func currentBeat() -> Double? {
        let t: Timeline? = lock.sync { shared.playing ? shared.timeline : nil }
        guard let tl = t else { return nil }
        let x = max(tl.x0, tl.x(atHost: hostNowSeconds()))
        return tl.fold(x).beat
    }

    var inputLevel: Float { recorder.level }

    func play(_ req: PlayRequest) {
        q.async { self.startTransport(req) }
    }

    func stop() {
        q.async { self.stopTransport() }
    }

    func panic() {
        q.async { self.allNotesOff() }
    }

    // MARK: Live notes

    /// - Parameter hostTime: when the key was played, in host seconds (0 = now).
    func liveNoteOn(_ pitch: Int, velocity: Int, hostTime: Double = 0) {
        let s = lock.sync { shared.liveSampler }
        s?.startNote(UInt8(max(0, min(127, pitch))), withVelocity: UInt8(max(1, min(127, velocity))), onChannel: 0)
        recordLive(pitch: pitch, vel: velocity, on: true, hostTime: hostTime)
    }

    func liveNoteOff(_ pitch: Int, hostTime: Double = 0) {
        let s = lock.sync { shared.liveSampler }
        s?.stopNote(UInt8(max(0, min(127, pitch))), onChannel: 0)
        recordLive(pitch: pitch, vel: 0, on: false, hostTime: hostTime)
    }

    func liveSustain(_ down: Bool, hostTime: Double = 0) {
        let s = lock.sync { shared.liveSampler }
        s?.sendController(64, withValue: down ? 127 : 0, onChannel: 0)
        lock.sync { () -> Void in
            guard shared.playing, shared.midiRecording else { return }
            let tl = shared.timeline
            let x = stampX(tl, hostTime: hostTime, latency: shared.midiLatency)
            shared.pedalEvents.append((tl.fold(x).beat, down))
        }
    }

    /// Unrolled transport position for an incoming event. Call with `lock` held.
    private func stampX(_ tl: Timeline, hostTime: Double, latency: Double) -> Double {
        let now = hostNowSeconds()
        var t = now
        // Use the event's own time stamp when it is plausible (CoreMIDI stamps are 0 when unknown).
        if hostTime > 0 && hostTime <= now + 0.05 && now - hostTime < 1.0 { t = hostTime }
        return max(tl.x0, tl.x(atHost: t - latency))
    }

    private func recordLive(pitch: Int, vel: Int, on: Bool, hostTime: Double) {
        lock.sync { () -> Void in
            guard shared.playing, shared.midiRecording else { return }
            let tl = shared.timeline
            let x = stampX(tl, hostTime: hostTime, latency: shared.midiLatency)
            shared.midiEvents.append(MIDIRec(x: x, beat: tl.fold(x).beat, pitch: pitch, vel: vel, on: on))
        }
    }

    /// Plays a few notes on a track's instrument for a moment (chord pad, key audition).
    func audition(trackID: UUID, pitches: [Int], velocity: Int = 84, duration: Double = 0.9) {
        q.async {
            guard !self.shutDown, !self.suspended, let sampler = self.graph.sampler(for: trackID) else { return }
            do { try self.startEngineIfNeeded() } catch {
                ErrorCenter.report(error, while: "start the audio engine")
                return
            }
            for p in pitches {
                sampler.startNote(UInt8(max(0, min(127, p))), withVelocity: UInt8(max(1, min(127, velocity))), onChannel: 0)
            }
            self.q.asyncAfter(deadline: .now() + duration) {
                for p in pitches { sampler.stopNote(UInt8(max(0, min(127, p))), onChannel: 0) }
            }
        }
    }

    // MARK: - Song updates (queue)

    private var isRecordingAnything: Bool {
        if recordingAudioTrack != nil { return true }
        return lock.sync { shared.midiRecording }
    }

    private func structure(of s: Song) -> [StructureItem] {
        s.tracks.map { StructureItem(id: $0.id, kind: $0.kind, instrument: $0.instrument) }
    }

    private func audioSignature(of s: Song) -> String {
        var parts: [String] = ["\(s.tempo)"]
        for t in s.tracks where t.kind == .audio {
            parts.append("\(t.id)|\(AudioGraph.isAudible(t, in: s))")
            for r in t.regions {
                parts.append("\(r.id)|\(r.startBeat)|\(r.lengthBeats)|\(r.audioOffset)|\(r.activeTake)|\(r.takes.map { $0.id.uuidString + String($0.offset) }.joined())")
                if !r.comp.isEmpty {
                    parts.append(r.comp.map { "\($0.start)-\($0.end)-\($0.takeID.uuidString)" }.joined(separator: ","))
                }
            }
        }
        return parts.joined(separator: ";")
    }

    private func applySong(_ new: Song) {
        baseSong = new
        applyEffectiveSong()
    }

    /// Starts or ends an audition: the song that plays is re-derived from the session's song.
    private func setAudition(_ a: Audition?) {
        guard a != currentAudition else { return }
        currentAudition = a
        applyEffectiveSong()
    }

    private func applyEffectiveSong() {
        let new = currentAudition.map { baseSong.auditionCopy($0) } ?? baseSong
        song = new
        if shutDown { return }
        let structureNow = structure(of: new)
        if !graphBuilt || structureNow != lastStructure {
            if isPlaying {
                if isRecordingAnything {
                    ErrorCenter.post("Recording stopped because a track was added, removed or changed. Anything recorded so far was kept.", warning: true)
                }
                stopTransport()
            }
            rebuildGraph()
            lastStructure = structureNow
        } else {
            // Volume, pan, mute and solo apply live through the mixers, also while recording.
            graph.applyMix(song: new)
            refreshSchedTracks()
        }
        rebuildEvents()
        // `song`, not `new`: stopping above ends an audition, which switches back to the session's song.
        let sig = audioSignature(of: song)
        if sig != lastAudioSignature {
            lastAudioSignature = sig
            // While recording the transport is never restarted (that would end the take);
            // moved or re-timed audio is picked up at the next play.
            if isPlaying && !isRecordingAnything, let req = request {
                restartFromCurrentPosition(req)
            }
        }
    }

    /// Restarts playback from where it is now with `req`'s settings (no count-in, no recording, no stop result).
    private func restartFromCurrentPosition(_ req: PlayRequest) {
        let tl = timeline
        let x = max(tl.x0, tl.x(atHost: hostNowSeconds()))
        var from = tl.fold(x).beat
        if x < tl.b0 { from = tl.b0 }
        var again = req
        again.fromBeat = max(0, from)
        again.countInBeats = 0
        again.recordAudioTrack = nil
        again.recordMIDI = false
        again.recordTrackID = nil
        startTransport(again, internalRestart: true)
    }

    private func rebuildGraph() {
        let wasRunning = engine.isRunning
        if wasRunning { engine.pause() }
        graph.soundFontURL = ResourceLocator.soundFontURL
        graph.configure(song: song)
        graph.monitorMixer.outputVolume = softwareMonitoring ? 1 : 0
        engine.mainMixerNode.outputVolume = AudioEngine.masterTrim
        graphBuilt = true
        refreshSchedTracks()
        for issue in graph.takeIssues() { ErrorCenter.post(issue, warning: true) }
        let liveID = lock.sync { shared.liveTrackID }
        let s = liveID.flatMap { graph.sampler(for: $0) }
        lock.sync { shared.liveSampler = s }
        if suspended { return }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            ErrorCenter.report(error, while: "start the audio engine")
        }
    }

    private func refreshSchedTracks() {
        schedTracks = song.tracks.map { (t: Track) -> SchedTrack in
            let s = graph.sampler(for: t.id)
            return SchedTrack(id: t.id, sampler: s, audible: AudioGraph.isAudible(t, in: song),
                              midiBlock: graph.midiBlock(for: t.id))
        }
    }

    private func rebuildEvents() {
        var out: [SchedEvent] = []
        for (i, t) in song.tracks.enumerated() where t.kind == .instrument {
            for n in song.playbackNotes(for: t) {
                let p = UInt8(max(0, min(127, n.pitch)))
                let v = UInt8(max(1, min(127, n.velocity)))
                out.append(SchedEvent(beat: n.start, order: 3, pitch: p, vel: v, track: i))
                out.append(SchedEvent(beat: n.start + n.length, order: 0, pitch: p, vel: 0, track: i))
            }
            for pe in song.playbackPedal(for: t) {
                out.append(SchedEvent(beat: pe.beat, order: pe.down ? 2 : 1, pitch: 0, vel: 0, track: i))
            }
        }
        out.sort { a, b in
            if a.beat != b.beat { return a.beat < b.beat }
            return a.order < b.order
        }
        events = out
    }

    private func configChanged() {
        q.async {
            if self.shutDown { return }
            if self.isPlaying {
                let wasRecording = self.isRecordingAnything
                self.stopTransport()
                ErrorCenter.post(wasRecording
                                 ? "The audio device changed, so recording stopped. Anything recorded so far was kept."
                                 : "The audio device changed, so playback was stopped. Press play to continue.", warning: true)
            }
            if self.recorder.tapInstalled { self.recorder.removeTap(from: self.engine.inputNode) }
            if self.inputConnected {
                // The old connection carries the old input format and could stop the engine from starting.
                self.engine.disconnectNodeOutput(self.engine.inputNode)
            }
            self.inputConnected = false
            self.connectedInputFormat = nil
            if self.engine.isRunning { self.engine.stop() }
            self.rebuildGraph()
            self.restoreInputIfArmed()
        }
    }

    // MARK: - Engine / input

    private func startEngineIfNeeded() throws {
        if suspended {
            throw AppMessage("Audio is paused while the latency test runs. Close the test, then try again.")
        }
        if engine.isRunning { return }
        if !graphBuilt { rebuildGraph() }
        engine.prepare()
        try engine.start()
    }

    /// Connects the input node (needs microphone permission) and installs the metering tap.
    func armInput(_ on: Bool, completion: ((String?) -> Void)? = nil) {
        q.async {
            if self.shutDown {
                completion.map { c in DispatchQueue.main.async { c(nil) } }
                return
            }
            if on && self.suspended {
                // Connected when the engine resumes.
                self.inputArmed = true
                completion.map { c in DispatchQueue.main.async { c(nil) } }
            } else if on {
                do {
                    try self.ensureInputPath()
                    self.recorder.installTap(on: self.engine.inputNode)
                    self.inputArmed = true
                    completion.map { c in DispatchQueue.main.async { c(nil) } }
                } catch {
                    self.inputArmed = false
                    let msg = ErrorCenter.describe(error)
                    completion.map { c in DispatchQueue.main.async { c(msg) } }
                }
            } else {
                self.inputArmed = false
                if self.recordingAudioTrack == nil && self.pendingRecordingEnd == nil {
                    if self.recorder.tapInstalled { self.recorder.removeTap(from: self.engine.inputNode) }
                }
                completion.map { c in DispatchQueue.main.async { c(nil) } }
            }
        }
    }

    /// Re-installs the input path and tap with the current input format when a track is armed.
    private func restoreInputIfArmed() {
        guard inputArmed, !suspended else { return }
        do {
            try ensureInputPath()
            recorder.installTap(on: engine.inputNode)
        } catch {
            ErrorCenter.post("The audio input changed and could not be reconnected. \(ErrorCenter.describe(error)) Disarm and arm the track again to retry.")
        }
    }

    private func ensureInputPath() throws {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            throw AppMessage("No audio input is available. Connect a microphone or audio interface, and make sure microphone access is allowed in Settings.")
        }
        var formatChanged = true
        if let old = connectedInputFormat {
            formatChanged = old.sampleRate != fmt.sampleRate || old.channelCount != fmt.channelCount
        }
        if !inputConnected || formatChanged {
            let wasRunning = engine.isRunning
            if wasRunning { engine.pause() }
            if inputConnected { engine.disconnectNodeOutput(input) }
            engine.connect(input, to: graph.monitorMixer, format: fmt)
            inputConnected = true
            connectedInputFormat = fmt
            engine.prepare()
            try engine.start()
        } else if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    // MARK: - Transport (queue)

    private func startTransport(_ req: PlayRequest, internalRestart: Bool = false) {
        if shutDown { return }
        if isPlaying {
            // A running take is ended and delivered (never dropped); callers tell it apart by its generation.
            stopTransport(notify: isRecordingAnything)
        }
        finishing = false
        do {
            try startEngineIfNeeded()
        } catch {
            ErrorCenter.report(error, while: "start the audio engine")
            DispatchQueue.main.async { self.onStopped?(self.emptyResult(req)) }
            return
        }
        // An audition never records; a request that records always plays the real mix.
        setAudition(req.recordAudioTrack == nil && !req.recordMIDI ? req.audition : nil)

        var b0 = req.fromBeat
        var tl = Timeline()
        tl.spb = song.secondsPerBeat
        if let c = req.cycle, c.upperBound - c.lowerBound > 0.01 {
            tl.looping = true
            tl.loopStart = c.lowerBound
            tl.loopEnd = c.upperBound
            // A live cycle change keeps playing up to the cycle when the playhead is still before it.
            let beforeLoop = b0 < c.lowerBound - 1e-9
            if b0 >= c.upperBound - 1e-9 || (beforeLoop && !internalRestart) { b0 = c.lowerBound }
        }
        tl.b0 = b0
        tl.x0 = b0 - max(0, req.countInBeats)
        tl.h0 = hostNowSeconds() + (internalRestart ? 0.04 : 0.10)

        // Recording set-up happens before the transport clock starts.
        recordingAudioTrack = nil
        if let trackID = req.recordAudioTrack {
            // A previous take may still be waiting for its latency tail: close it before the new file opens.
            runPendingRecordingEnd()
            do {
                try ensureInputPath()
                if !recorder.tapInstalled { recorder.installTap(on: engine.inputNode) }
                let name = "take-\(UUID().uuidString.prefix(8)).caf"
                try recorder.beginWriting(to: audioDir.appendingPathComponent(name))
                recordingAudioTrack = trackID
            } catch {
                ErrorCenter.report(error, while: "start recording")
                DispatchQueue.main.async { self.onStopped?(self.emptyResult(req)) }
                return
            }
        }

        timeline = tl
        request = req
        midiX = tl.x0
        clickX = tl.x0
        audioPass = 0
        sounding.removeAll()
        queuedUntilHost = 0
        let io = AudioSessionManager.shared.ioBufferDuration
        midiLookAhead = min(0.08, max(0.04, io * 2 + 0.02))
        rebuildEvents()
        refreshSchedTracks()

        metroPlayer.volume = max(0, min(1, req.clickVolume))
        metroPlayer.stop()
        metroPlayer.play()
        for t in song.tracks where t.kind == .audio {
            if let p = graph.player(for: t.id) {
                p.stop()
                p.play()
            }
        }
        scheduleAudio(from: b0, to: tl.looping ? tl.loopEnd : max(song.lengthBeats, b0) + 1, offsetX: 0, tl: tl)

        // MIDI is compensated for what the player hears: the full latency minus the input (capture) part.
        let midiLatency = req.recordMIDI ? max(0, req.latencySeconds - AudioSessionManager.shared.inputLatency) : 0
        lock.sync {
            shared.timeline = tl
            shared.playing = true
            shared.midiRecording = req.recordMIDI
            shared.midiEvents.removeAll()
            shared.pedalEvents.removeAll()
            shared.midiLatency = midiLatency
        }

        let t = DispatchSource.makeTimerSource(flags: .strict, queue: q)
        t.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.tick() }
        timer?.cancel()
        timer = t
        t.resume()
    }

    private func emptyResult(_ req: PlayRequest) -> StopResult {
        StopResult(endBeat: req.fromBeat, startBeat: req.fromBeat, loop: req.cycle, countInBeats: req.countInBeats,
                   spb: song.secondsPerBeat, hostStart: 0, passes: 0, audio: nil, audioTrackID: nil, audioError: nil,
                   midiNotes: [], pedal: [], recordedMIDI: false, latencySeconds: req.latencySeconds, wasRecordingAudio: false,
                   generation: req.generation, recordTrackID: nil)
    }

    private func tick() {
        guard isPlaying else { return }
        let tl = timeline
        let now = hostNowSeconds()

        // MIDI: events inside the look-ahead window are queued on the samplers with sample offsets.
        let xMIDI = tl.x(atHost: now + midiLookAhead)
        if xMIDI > midiX {
            let ref = nextRenderHost(now: now)
            processMIDI(to: xMIDI, tl: tl, ref: ref)
            midiX = xMIDI
        }

        // Clicks and audio passes are scheduled further ahead with host time stamps.
        let xAhead = tl.x(atHost: now + 0.25)
        if xAhead > clickX {
            scheduleClicks(to: xAhead, tl: tl, now: now)
            clickX = xAhead
        }
        if tl.looping {
            let current = tl.fold(max(tl.x0, tl.x(atHost: now))).pass
            while audioPass < current + 2 {
                audioPass += 1
                scheduleAudio(from: tl.loopStart, to: tl.loopEnd, offsetX: Double(audioPass) * tl.loopLength, tl: tl)
            }
        }

        // Stop at the end of the song unless looping or recording.
        if !tl.looping && recordingAudioTrack == nil && !(request?.recordMIDI ?? false) {
            let xNow = tl.x(atHost: now)
            if xNow >= max(song.lengthBeats, tl.b0) + 1.0 {
                stopTransport()
            } else if let stopAt = request?.stopAtBeat, xNow >= stopAt {
                stopTransport()
            }
        }
    }

    // MARK: MIDI scheduling

    /// Host time at which the next render cycle starts (the reference for "immediate + offset" events).
    private func nextRenderHost(now: Double) -> Double {
        let buf = max(0.001, AudioSessionManager.shared.ioBufferDuration)
        guard let last = engine.outputNode.lastRenderTime, last.isHostTimeValid else { return now }
        var h = AVAudioTime.seconds(forHostTime: last.hostTime) + buf
        if h < now - 0.1 || h > now + 0.5 { return now }      // stale or odd time stamp
        var steps = 0
        while h < now && steps < 64 {
            h += buf
            steps += 1
        }
        return h
    }

    private func offsetFrames(host: Double, ref: Double) -> Int64 {
        let frames = (host - ref) * graph.stereo.sampleRate
        if !(frames > 0) { return 0 }
        return Int64(min(AudioEngine.maxEventOffset, frames.rounded()))
    }

    private func processMIDI(to xEnd: Double, tl: Timeline, ref: Double) {
        tl.walk(from: midiX, to: xEnd) { fb0, fb1, offset, endsAtWrap in
            if fb1 > fb0 && !events.isEmpty {
                var lo = 0
                var hi = events.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if events[mid].beat < fb0 - 1e-9 { lo = mid + 1 } else { hi = mid }
                }
                var i = lo
                while i < events.count && events[i].beat < fb1 - 1e-9 {
                    let e = events[i]
                    send(e, host: tl.host(atX: e.beat + offset), ref: ref)
                    i += 1
                }
            }
            if endsAtWrap {
                let wrapHost = tl.host(atX: fb1 + offset)
                releaseSounding(frames: offsetFrames(host: wrapHost, ref: ref))
                queuedUntilHost = max(queuedUntilHost, wrapHost)
            }
        }
    }

    /// Sends one MIDI message to a track's sampler `frames` after the start of the next render cycle.
    private func sendMIDI(_ t: SchedTrack, _ status: UInt8, _ data1: UInt8, _ data2: UInt8, frames: Int64) {
        if let block = t.midiBlock {
            let bytes: [UInt8] = [status, data1, data2]
            let when = AudioEngine.immediateSampleTime + max(0, frames)
            bytes.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { block(when, 0, 3, base) }
            }
        } else if let s = t.sampler {
            switch status & 0xF0 {
            case 0x90: s.startNote(data1, withVelocity: data2, onChannel: 0)
            case 0x80: s.stopNote(data1, onChannel: 0)
            case 0xB0: s.sendController(data1, withValue: data2, onChannel: 0)
            default: break
            }
        }
    }

    private func send(_ e: SchedEvent, host: Double, ref: Double) {
        guard e.track >= 0, e.track < schedTracks.count else { return }
        let t = schedTracks[e.track]
        guard t.sampler != nil else { return }
        let key = e.track * 256 + Int(e.pitch)
        let frames = offsetFrames(host: host, ref: ref)
        switch e.order {
        case 3:
            guard t.audible else { return }
            if sounding.contains(key) { sendMIDI(t, 0x80, e.pitch, 0, frames: frames) }
            sendMIDI(t, 0x90, e.pitch, e.vel, frames: frames)
            sounding.insert(key)
        case 0:
            if sounding.remove(key) != nil { sendMIDI(t, 0x80, e.pitch, 0, frames: frames) }
        case 2:
            if t.audible { sendMIDI(t, 0xB0, 64, 127, frames: frames) }
        case 1:
            sendMIDI(t, 0xB0, 64, 0, frames: frames)
        default:
            break
        }
        queuedUntilHost = max(queuedUntilHost, host)
    }

    private func releaseSounding(frames: Int64) {
        for key in sounding {
            let track = key / 256
            let pitch = UInt8(key % 256)
            if track < schedTracks.count { sendMIDI(schedTracks[track], 0x80, pitch, 0, frames: frames) }
        }
        sounding.removeAll()
        for t in schedTracks { sendMIDI(t, 0xB0, 64, 0, frames: frames) }
    }

    /// Silences every sampler now (all notes off, all sound off, pedal up), and again just after the
    /// latest event that was queued ahead, so nothing queued before a stop or seek keeps sounding.
    private func allNotesOff() {
        releaseSounding(frames: 0)
        let now = hostNowSeconds()
        var late: Int64 = 0
        if queuedUntilHost > now {
            late = offsetFrames(host: queuedUntilHost + 0.001, ref: nextRenderHost(now: now))
        }
        for t in schedTracks {
            sendMIDI(t, 0xB0, 123, 0, frames: 0)
            sendMIDI(t, 0xB0, 120, 0, frames: 0)
            sendMIDI(t, 0xB0, 64, 0, frames: 0)
            if late > 0 && t.midiBlock != nil {
                sendMIDI(t, 0xB0, 123, 0, frames: late)
                sendMIDI(t, 0xB0, 120, 0, frames: late)
                sendMIDI(t, 0xB0, 64, 0, frames: late)
            }
        }
        queuedUntilHost = 0
    }

    private func scheduleClicks(to xEnd: Double, tl: Timeline, now: Double) {
        guard let req = request, let click = clickBuffer, let accent = accentBuffer else { return }
        let interval = song.timeSignature.clickInterval
        let bpb = song.beatsPerBar
        tl.walk(from: clickX, to: xEnd) { fb0, fb1, offset, _ in
            var n = Int(ceil(fb0 / interval - 1e-9))
            while Double(n) * interval < fb1 - 1e-9 {
                let beat = Double(n) * interval
                let x = beat + offset
                let isCountIn = x < tl.b0 - 1e-9
                if isCountIn || req.clickEnabled {
                    let host = tl.host(atX: x)
                    if host > now {
                        let barPos = beat / bpb
                        let isAccent = abs(barPos - barPos.rounded()) < 1e-6
                        let when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: host))
                        metroPlayer.scheduleBuffer(isAccent ? accent : click, at: when, options: [], completionHandler: nil)
                    }
                }
                n += 1
            }
        }
    }
    // MARK: Audio region scheduling

    private func openFile(_ name: String) -> AVAudioFile? {
        if let f = fileCache[name] { return f }
        let url = audioDir.appendingPathComponent(name)
        do {
            let f = try AVAudioFile(forReading: url)
            fileCache[name] = f
            return f
        } catch {
            if reportedFiles.insert(name).inserted {
                ErrorCenter.post("An audio take could not be opened (\(name)). It may have been deleted. \(ErrorCenter.describe(error))")
            }
            return nil
        }
    }

    /// Schedules the audio regions overlapping [a, b) (song beats), shifted by offsetX in unrolled beats.
    private func scheduleAudio(from a: Double, to b: Double, offsetX: Double, tl: Timeline) {
        let now = hostNowSeconds()
        let spb = tl.spb
        for t in song.tracks where t.kind == .audio {
            guard AudioGraph.isAudible(t, in: song), let player = graph.player(for: t.id) else { continue }
            for r in t.regions where r.kind == .audio {
                guard r.startBeat < b - 1e-9, r.endBeat > a + 1e-9 else { continue }
                // Each part of the comp plays from its own take (one part covering the region when there is no comp).
                for piece in r.playbackPieces() {
                    let take = piece.take
                    let s = max(a, r.startBeat + piece.start)
                    let e = min(b, r.startBeat + piece.end)
                    if e - s < 1e-6 { continue }
                    guard let file = openFile(take.fileName) else { continue }
                    let fmt = file.processingFormat
                    if fmt.channelCount != 1 || abs(fmt.sampleRate - graph.mono.sampleRate) > 0.5 {
                        if reportedFiles.insert(take.fileName).inserted {
                            ErrorCenter.post("The take \(take.fileName) has an unsupported audio format and was skipped.")
                        }
                        continue
                    }
                    let fileSeconds = r.fileSeconds(take: take, atRegionBeat: s - r.startBeat, secondsPerBeat: spb)
                    var startFrame = AVAudioFramePosition((fileSeconds * fmt.sampleRate).rounded())
                    var frames = AVAudioFramePosition(((e - s) * spb * fmt.sampleRate).rounded())
                    var host = tl.host(atX: s + offsetX)
                    if startFrame < 0 {
                        // The take starts later than the region: delay the start.
                        host += Double(-startFrame) / fmt.sampleRate
                        frames += startFrame
                        startFrame = 0
                    }
                    if host < now + 0.005 {
                        let skip = AVAudioFramePosition((now + 0.005 - host) * fmt.sampleRate)
                        startFrame += skip
                        frames -= skip
                        host = now + 0.005
                    }
                    if startFrame >= file.length { continue }
                    frames = min(frames, file.length - startFrame)
                    if frames <= 0 { continue }
                    let when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: host))
                    player.scheduleSegment(file, startingFrame: startFrame, frameCount: AVAudioFrameCount(frames), at: when, completionHandler: nil)
                }
            }
        }
    }


    // MARK: Stop

    /// Stops the transport. A stop that ends a recording always delivers its result (the take is never
    /// dropped), even with `notify: false`. `deliver` replaces `onStopped` for this one result.
    /// `touchNodes: false` skips the audio nodes (after a media services reset they are no longer valid).
    private func stopTransport(notify: Bool = true, deliver: ((StopResult) -> Void)? = nil, touchNodes: Bool = true) {
        guard isPlaying else { return }
        let tl = timeline
        let now = hostNowSeconds()
        let xNow = max(tl.x0, tl.x(atHost: now))
        let folded = tl.fold(xNow)
        timer?.cancel()
        timer = nil
        if touchNodes {
            metroPlayer.stop()
            for t in song.tracks where t.kind == .audio { graph.player(for: t.id)?.stop() }
            allNotesOff()
        } else {
            sounding.removeAll()
            queuedUntilHost = 0
        }

        var midiNotes: [AbsNote] = []
        var pedal: [PedalEvent] = []
        var recordedMIDI = false
        let endBeat = xNow < tl.b0 ? tl.b0 : folded.beat
        let (events, pedals, wasMIDI): ([MIDIRec], [(beat: Double, down: Bool)], Bool) = lock.sync {
            let r = (shared.midiEvents, shared.pedalEvents, shared.midiRecording)
            shared.playing = false
            shared.midiRecording = false
            shared.midiEvents.removeAll()
            shared.pedalEvents.removeAll()
            return r
        }
        // An audition ends with its transport: the real mix (solo, mute, takes) comes back.
        if touchNodes && currentAudition != nil { setAudition(nil) }
        if wasMIDI {
            recordedMIDI = true
            // Durations come from unrolled positions, so a note held across the cycle wrap keeps its length.
            func closeNote(_ o: MIDIRec, endX: Double) {
                var start = o.beat
                var len = endX - o.x
                if tl.looping && o.beat < tl.loopEnd - 1e-9 {
                    let room = tl.loopEnd - o.beat
                    if len > room {
                        if room < 0.125 && o.beat >= tl.loopStart {
                            // Played a hair before the wrap: it belongs to the downbeat of the next pass.
                            start = tl.loopStart
                            len = min(len - room, tl.loopLength)
                        } else {
                            len = room      // end it at the loop end instead of wrapping into a blip
                        }
                    }
                }
                midiNotes.append(AbsNote(start: start, length: max(0.05, len), pitch: o.pitch, velocity: o.vel))
            }
            let ordered = events.enumerated().sorted { a, b in
                if a.element.x != b.element.x { return a.element.x < b.element.x }
                return a.offset < b.offset
            }.map { $0.element }
            var open: [Int: MIDIRec] = [:]
            for e in ordered {
                if e.on {
                    if let prev = open[e.pitch] { closeNote(prev, endX: e.x) }
                    open[e.pitch] = e
                } else if let o = open[e.pitch] {
                    closeNote(o, endX: e.x)
                    open[e.pitch] = nil
                }
            }
            for (_, o) in open { closeNote(o, endX: xNow) }
            midiNotes.sort { $0.start < $1.start }
            pedal = pedals.map { PedalEvent(beat: $0.beat, down: $0.down) }
        }

        let req = request
        let recTrack = recordingAudioTrack
        recordingAudioTrack = nil
        let loop: ClosedRange<Double>? = tl.looping ? tl.loopStart...tl.loopEnd : nil
        var result = StopResult(endBeat: endBeat, startBeat: tl.b0, loop: loop, countInBeats: tl.b0 - tl.x0, spb: tl.spb,
                                hostStart: tl.h0, passes: folded.pass + 1, audio: nil, audioTrackID: recTrack, audioError: nil,
                                midiNotes: midiNotes, pedal: pedal, recordedMIDI: recordedMIDI,
                                latencySeconds: req?.latencySeconds ?? 0, wasRecordingAudio: recTrack != nil,
                                generation: req?.generation ?? 0, recordTrackID: req?.recordTrackID ?? recTrack)
        // Never drop a take silently.
        guard notify || recTrack != nil || wasMIDI else { return }

        let deliverResult: (StopResult) -> Void = { r in
            if let d = deliver { d(r) } else { self.onStopped?(r) }
        }
        finishGroup.enter()
        if recTrack != nil {
            // Keep capturing for the latency amount so the very end of the take is not cut off.
            let tail = min(0.4, max(0.02, req?.latencySeconds ?? 0.05))
            pendingRecordingEndID += 1
            let endID = pendingRecordingEndID
            pendingRecordingEnd = {
                self.recorder.endWriting { audio, failure in
                    result.audio = audio
                    result.audioError = failure
                    deliverResult(result)
                    self.finishGroup.leave()
                }
            }
            q.asyncAfter(deadline: .now() + tail) {
                if self.pendingRecordingEndID == endID { self.runPendingRecordingEnd() }
            }
        } else {
            DispatchQueue.main.async {
                deliverResult(result)
                self.finishGroup.leave()
            }
        }
    }

    /// Finishes a take that is waiting for its latency tail (queue).
    private func runPendingRecordingEnd() {
        guard let end = pendingRecordingEnd else { return }
        pendingRecordingEnd = nil
        end()
    }
}
