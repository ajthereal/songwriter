import AVFoundation
import Combine

/*
 Round-trip latency test.

 What the number must be
 -----------------------
 ProjectSession.commitAudio places a take with
     offset in file = (hostStart - firstSampleHost) + countIn * spb + latencySeconds
 where hostStart is the transport's host time for beat x0 (AudioEngine schedules clicks and audio regions
 on AVAudioPlayerNodes with AVAudioTime(hostTime:) at Timeline.host(atX:)), and firstSampleHost is the
 host time stamp of the first input tap buffer written (AudioRecorder; later samples are counted, so
 sample i of the file stands for firstSampleHost + i / rate).
 So for a beat scheduled at host time H, the file position used is (H - firstSampleHost) + latencySeconds,
 which is right exactly when
     latencySeconds = (input time stamp of the sound made in time with that beat) - H.
 The player hears beat H when it leaves the speaker and plays along; that sound reaches the mic at the same
 moment the speaker's own sound would. So latencySeconds is the full round trip measured on these two clocks:
 "host time a sound is scheduled at on a player node" to "input-tap time stamp at which it comes back".
 It includes whatever part of the hardware latency the AVAudioTime stamps do or do not already account for,
 so nothing has to be guessed about iOS's time stamp conventions. It replaces the whole of the reported
 inputLatency + outputLatency + ioBufferDuration (which is only iOS's estimate of the same round trip).

 How it is measured with the same conventions
 --------------------------------------------
 - 8 clicks are scheduled on an AVAudioPlayerNode -> main mixer -> output, with AVAudioTime(hostTime:),
   exactly like AudioEngine schedules the metronome and audio regions.
 - A tap on the input node collects samples; like AudioRecorder, only the first buffer's host time is kept
   and later samples are counted (sample i = firstHost + i / rate). Buffers whose stamps do not follow on
   (a dropout) make the test fail rather than give a wrong number.
 - Each click's scheduled host time is turned into a sample index on that input clock:
   clickFrame = (H - firstHost) * rate. The delay to the detected onset, in samples / rate, is
   (onset input time stamp) - H: the same quantity as latencySeconds.
 The test uses the same audio session category and mode as the app (AudioSessionManager.activate), because
 the mode and route change the latency.
*/

/// Which kind of loop the test hears; changes only the guidance and how strict the result check is.
enum LatencyTestMode: String, CaseIterable, Identifiable {
    case speakerToMic
    case interfaceLoop

    var id: String { rawValue }

    var title: String {
        switch self {
        case .speakerToMic: return "Speaker to mic"
        case .interfaceLoop: return "Interface loop"
        }
    }

    var subtitle: String {
        switch self {
        case .speakerToMic: return "Hold the mic near the iPad speaker"
        case .interfaceLoop: return "Cable from the output to input 1, most exact"
        }
    }

    var guidance: String {
        switch self {
        case .speakerToMic:
            return "Hold the mic close to the speaker that will play the clicks. With headphones on this setup, press an earcup against the mic. Turn the volume up and keep the room quiet."
        case .interfaceLoop:
            return "Connect a cable from your interface's output to input 1 and turn the output and input gain up. Turn off direct monitoring first, or the loop will feed back."
        }
    }

    var options: LatencyAnalysis.Options {
        switch self {
        case .speakerToMic: return .speakerToMic
        case .interfaceLoop: return .interfaceLoop
        }
    }
}

/// A finished test: the analysis plus what the setup was.
struct LatencyMeasurement {
    var result: LatencyAnalysis.Result
    var mode: LatencyTestMode
    /// What iOS reported for this setup at the time of the test (ms).
    var reportedMs: Double
    var routeSignature: String
    var routeName: String
}

/// Runs the round-trip test on its own AVAudioEngine. Published state changes on the main thread.
final class LatencyTest: ObservableObject {
    enum Phase {
        case idle
        case preparing
        case running
        case finished(LatencyMeasurement)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// 0...1 while running.
    @Published private(set) var progress: Double = 0
    /// Recent input peak (0...1) while running, so the user can see the mic hears something.
    @Published private(set) var level: Float = 0

    /// Called on the main thread when a test ends (finished, failed or cancelled), after the audio session
    /// has been set back up the way the app expects. Use it to get the app's own engine going again.
    var onEnded: (() -> Void)?

    static let clickCount = 8
    /// Seconds between clicks: long enough for echoes to die down and for a slow Bluetooth route.
    static let clickSpacing = 1.0
    /// Seconds of input recorded before the first click (the noise floor is measured there).
    static let leadIn = 0.6
    /// Seconds recorded after the last click.
    static let tail = 0.7

    private let queue = DispatchQueue(label: "com.ajthereal.songwriter.latencytest", qos: .userInitiated)
    private let flagLock = NSLock()
    private var cancelFlag = false

    var isRunning: Bool {
        switch phase {
        case .preparing, .running: return true
        default: return false
        }
    }

    /// Starts a test. Call on the main thread, with microphone permission already granted and the app's
    /// playback and recording stopped.
    func start(mode: LatencyTestMode) {
        guard !isRunning else { return }
        flagLock.sync { cancelFlag = false }
        progress = 0
        level = 0
        phase = .preparing
        var setupProblem: String? = nil
        do {
            try AudioSessionManager.shared.activate()
        } catch {
            setupProblem = "The audio could not be set up for the test: \(ErrorCenter.describe(error)) Test again."
        }
        if let p = setupProblem {
            phase = .failed(p)
            onEnded?()
            return
        }
        let route = AudioSessionManager.shared.routeSignature
        let routeName = AudioSessionManager.shared.routeDescription
        let reportedMs = AudioSessionManager.shared.reportedLatency * 1000
        // Captured strongly on purpose: the run always finishes and restores the session, even if the
        // sheet that started it has gone.
        queue.async {
            let outcome = self.run(mode: mode, route: route, routeName: routeName, reportedMs: reportedMs)
            DispatchQueue.main.async {
                do {
                    try AudioSessionManager.shared.activate()
                } catch {
                    ErrorCenter.report(error, while: "set the audio back up after the latency test")
                }
                switch outcome {
                case .done(let m): self.phase = .finished(m)
                case .failed(let message): self.phase = .failed(message)
                case .cancelled: self.phase = .idle
                }
                self.progress = 0
                self.level = 0
                self.onEnded?()
            }
        }
    }

    /// Stops a running test as soon as possible. Safe from any thread.
    func cancel() {
        flagLock.sync { cancelFlag = true }
    }

    private var isCancelled: Bool { flagLock.sync { cancelFlag } }

    // MARK: - The test (test queue)

    private enum Outcome {
        case done(LatencyMeasurement)
        case failed(String)
        case cancelled
    }

    private func run(mode: LatencyTestMode, route: String, routeName: String, reportedMs: Double) -> Outcome {
        let captured: CaptureResult
        switch record() {
        case .success(let c): captured = c
        case .failure(let stop): return stop.outcome
        }
        if AudioSessionManager.shared.routeSignature != route {
            return .failed("The audio device changed during the test. Test again with the setup you record with.")
        }
        if captured.gap {
            return .failed("The input skipped some audio during the test (an audio glitch), so the timing can't be trusted. Close other audio apps and test again.")
        }
        let frames = captured.clickHosts.map { Int((($0 - captured.firstHost) * captured.sampleRate).rounded()) }
        let analysis = LatencyAnalysis.measure(samples: captured.samples, sampleRate: captured.sampleRate,
                                               clickFrames: frames, options: mode.options)
        return .done(LatencyMeasurement(result: analysis, mode: mode, reportedMs: reportedMs,
                                        routeSignature: route, routeName: routeName))
    }

    private struct CaptureResult {
        var samples: [Float]
        var sampleRate: Double
        var firstHost: Double
        var clickHosts: [Double]
        var gap: Bool
    }

    private struct Stop: Error {
        var outcome: Outcome
        static func fail(_ message: String) -> Stop { Stop(outcome: .failed(message)) }
        static var cancelled: Stop { Stop(outcome: .cancelled) }
    }

    /// Plays the clicks and records the input. The engine is always torn down before this returns.
    private func record() -> Swift.Result<CaptureResult, Stop> {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            return .failure(.fail("No audio input is available. Connect a microphone or audio interface, make sure microphone access is allowed, then test again."))
        }
        let outRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: outRate > 0 ? outRate : 48000, channels: 1),
              let click = LatencyTest.makeClick(format: mono) else {
            return .failure(.fail("The test click could not be prepared. Test again."))
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: mono)
        engine.mainMixerNode.outputVolume = 1

        let capture = InputCapture()
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, when in
            capture.append(buffer, when)
        }
        let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                              object: engine, queue: nil) { _ in
            capture.markBroken()
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            player.stop()
            input.removeTap(onBus: 0)
            engine.stop()
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            return .failure(.fail("The test could not start the audio: \(ErrorCenter.describe(error)) Test again."))
        }
        player.play()

        // Wait for the first input buffer: its time stamp anchors the input clock.
        let inputDeadline = hostNowSeconds() + 2.0
        var anchor: Double? = nil
        while anchor == nil {
            if isCancelled { return .failure(.cancelled) }
            anchor = capture.firstHost
            if anchor == nil {
                if hostNowSeconds() > inputDeadline {
                    return .failure(.fail("No sound came in from the input. Check that the microphone is allowed and connected, then test again."))
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        guard let firstHost = anchor else { return .failure(.cancelled) }

        // Schedule the clicks on host time, the way AudioEngine schedules the metronome and audio regions.
        let scheduledAt = hostNowSeconds()
        let firstClick = max(scheduledAt + 0.25, firstHost + LatencyTest.leadIn)
        var clickHosts: [Double] = []
        for k in 0..<LatencyTest.clickCount {
            let h = firstClick + Double(k) * LatencyTest.clickSpacing
            clickHosts.append(h)
            let when = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: h))
            player.scheduleBuffer(click, at: when, options: [], completionHandler: nil)
        }
        DispatchQueue.main.async { self.phase = .running }

        let end = (clickHosts.last ?? firstClick) + LatencyTest.tail
        while hostNowSeconds() < end {
            if isCancelled { return .failure(.cancelled) }
            if capture.broken {
                return .failure(.fail("The audio device changed during the test. Test again with the setup you record with."))
            }
            let now = hostNowSeconds()
            let p = min(1, max(0, (now - scheduledAt) / max(0.1, end - scheduledAt)))
            let lv = capture.takePeak()
            DispatchQueue.main.async {
                self.progress = p
                self.level = max(lv, self.level * 0.6)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        // Input buffers arrive a little after the sound: wait until the recording covers the end.
        let coverDeadline = hostNowSeconds() + 1.0
        while capture.coveredUntil < end - 0.1 && hostNowSeconds() < coverDeadline {
            if isCancelled { return .failure(.cancelled) }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if capture.broken {
            return .failure(.fail("The audio device changed during the test. Test again with the setup you record with."))
        }
        let snap = capture.snapshot()
        return .success(CaptureResult(samples: snap.samples, sampleRate: snap.rate, firstHost: firstHost,
                                      clickHosts: clickHosts, gap: snap.gap))
    }

    /// A 3 ms 2 kHz burst that starts at full level (a sharp edge to detect) and decays quickly.
    static func makeClick(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let rate = format.sampleRate
        let n = max(16, Int(rate * 0.003))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let data = buffer.floatChannelData else { return nil }
        let channels = Int(format.channelCount)
        for i in 0..<n {
            let t = Double(i) / rate
            let env = exp(-Double(i) / Double(n) * 4)
            let v = Float(0.9 * env * cos(2 * Double.pi * 2000 * t))
            for c in 0..<channels { data[c][i] = v }
        }
        buffer.frameLength = AVAudioFrameCount(n)
        return buffer
    }
}

/// Collects the input on the tap thread. All access goes through the lock.
private final class InputCapture {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var first: Double?
    private var rate: Double = 0
    private var gapFound = false
    private var brokenFlag = false
    private var peak: Float = 0
    /// About 20 seconds at 48 kHz; the test needs about 9.
    private let maxSamples = 1_000_000

    var firstHost: Double? { lock.sync { first } }
    var broken: Bool { lock.sync { brokenFlag } }

    /// Host time up to which input has been collected.
    var coveredUntil: Double {
        lock.sync {
            guard let f = first, rate > 0 else { return 0 }
            return f + Double(samples.count) / rate
        }
    }

    func markBroken() {
        lock.sync { brokenFlag = true }
    }

    /// The loudest sample since the last call.
    func takePeak() -> Float {
        lock.sync {
            let p = peak
            peak = 0
            return p
        }
    }

    func snapshot() -> (samples: [Float], rate: Double, gap: Bool) {
        lock.sync { (samples: samples, rate: rate, gap: gapFound) }
    }

    func append(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime) {
        guard let data = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        if n == 0 || channels == 0 { return }
        // The loudest channel at each sample: with an interface the loop may be on any input, and every
        // channel of one device has the same latency.
        var mono = [Float](repeating: 0, count: n)
        var bufferPeak: Float = 0
        for i in 0..<n {
            var best: Float = 0
            for c in 0..<channels {
                let v = data[c][i]
                if abs(v) > abs(best) { best = v }
            }
            mono[i] = best
            bufferPeak = max(bufferPeak, abs(best))
        }
        let stampValid = when.isHostTimeValid
        let host = stampValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : hostNowSeconds()
        let bufferRate = buffer.format.sampleRate
        lock.sync {
            peak = max(peak, bufferPeak)
            if let f = first {
                // Like AudioRecorder, samples are counted from the first stamp; a buffer that does not follow
                // on from the previous one (dropout, clock jump) makes the timing untrustworthy.
                let expected = f + Double(samples.count) / rate
                if !stampValid || abs(host - expected) > 0.003 || abs(bufferRate - rate) > 0.5 { gapFound = true }
            } else {
                if !stampValid { gapFound = true }
                first = host
                rate = bufferRate
            }
            if samples.count + n <= maxSamples { samples.append(contentsOf: mono) }
        }
    }
}
