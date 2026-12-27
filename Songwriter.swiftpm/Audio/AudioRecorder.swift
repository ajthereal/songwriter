import AVFoundation

extension NSLocking {
    func sync<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

func hostNowSeconds() -> Double {
    AVAudioTime.seconds(forHostTime: mach_absolute_time())
}

struct RecordedAudio {
    var fileName: String
    var url: URL
    /// Host time (seconds) of the first sample in the file.
    var firstSampleHost: Double
    var frames: Int64
    var sampleRate: Double
    var durationSeconds: Double { sampleRate > 0 ? Double(frames) / sampleRate : 0 }
}

/// Taps the input node, tracks the input level and writes 48 kHz mono float32 CAF files off the audio thread.
final class AudioRecorder {
    static let fileSampleRate: Double = 48000

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "com.ajthereal.songwriter.writer", qos: .userInitiated)
    private var writing = false
    private var levelValue: Float = 0
    private var levelTime: Double = 0
    private var channelIndex = 0
    private(set) var tapInstalled = false

    // Write-queue confined.
    private var file: AVAudioFile?
    private var fileURL: URL?
    private var firstHost: Double?
    private var framesWritten: Int64 = 0
    private var writeFailure: String?
    private var converters: [Double: AVAudioConverter] = [:]
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioRecorder.fileSampleRate,
                                          channels: 1, interleaved: false)

    /// Current input peak (0...1) with a gentle decay, safe to read from any thread.
    var level: Float {
        lock.sync {
            let age = Float(max(0, hostNowSeconds() - levelTime))
            return max(0, levelValue - age * 1.5)
        }
    }

    /// The input channel (0-based) that is recorded and metered. Clamped to the channels the input has,
    /// so 0 is always safe. Safe to set from any thread.
    var inputChannel: Int {
        get { lock.sync { channelIndex } }
        set {
            let v = max(0, newValue)
            lock.sync { channelIndex = v }
        }
    }

    func installTap(on input: AVAudioInputNode) {
        if tapInstalled { input.removeTap(onBus: 0) }
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, when in
            self?.handle(buffer, when)
        }
        tapInstalled = true
    }

    func markTapRemoved() {
        tapInstalled = false
    }

    func removeTap(from input: AVAudioInputNode) {
        if tapInstalled { input.removeTap(onBus: 0) }
        tapInstalled = false
        lock.sync { levelValue = 0 }
    }

    private func handle(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime) {
        guard let data = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        if n == 0 || channels == 0 { return }
        // Record one channel of a multi-input interface (summing would mix unrelated inputs).
        let wanted: Int = lock.sync { channelIndex }
        let ch = min(max(0, wanted), channels - 1)
        var mono = [Float](repeating: 0, count: n)
        var peak: Float = 0
        let src = data[ch]
        for i in 0..<n {
            let v = src[i]
            mono[i] = v
            peak = max(peak, abs(v))
        }
        let now = hostNowSeconds()
        let isWriting: Bool = lock.sync {
            if peak >= levelValue - Float(max(0, now - levelTime)) * 1.5 {
                levelValue = peak
                levelTime = now
            }
            return writing
        }
        guard isWriting else { return }
        let host = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : now
        let rate = buffer.format.sampleRate
        writeQueue.async { [weak self] in
            self?.write(mono, rate: rate, host: host)
        }
    }

    // MARK: Writing (write queue)

    private func write(_ samples: [Float], rate: Double, host: Double) {
        guard let file = file, let outFormat = outFormat else { return }
        if firstHost == nil { firstHost = host }
        do {
            if abs(rate - AudioRecorder.fileSampleRate) < 0.5 {
                guard let buf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(samples.count)),
                      let ch = buf.floatChannelData else { return }
                for i in 0..<samples.count { ch[0][i] = samples[i] }
                buf.frameLength = AVAudioFrameCount(samples.count)
                try file.write(from: buf)
                framesWritten += Int64(samples.count)
            } else {
                guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { return }
                if converters[rate] == nil, let made = AVAudioConverter(from: inFormat, to: outFormat) {
                    // Normal priming: the output is time-aligned with the input (no added delay);
                    // the converter's last few frames come out when it is flushed in endWriting.
                    made.primeMethod = .normal
                    converters[rate] = made
                }
                guard let converter = converters[rate],
                      let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)),
                      let inCh = inBuf.floatChannelData else { return }
                for i in 0..<samples.count { inCh[0][i] = samples[i] }
                inBuf.frameLength = AVAudioFrameCount(samples.count)
                let capacity = AVAudioFrameCount(Double(samples.count) * AudioRecorder.fileSampleRate / rate) + 64
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
                var supplied = false
                var convError: NSError?
                let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
                    if supplied {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    outStatus.pointee = .haveData
                    return inBuf
                }
                if status == .error {
                    writeFailure = convError?.localizedDescription ?? "sample rate conversion failed"
                    return
                }
                if outBuf.frameLength > 0 {
                    try file.write(from: outBuf)
                    framesWritten += Int64(outBuf.frameLength)
                }
            }
        } catch {
            writeFailure = ErrorCenter.describe(error)
        }
    }

    func beginWriting(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioRecorder.fileSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        writeQueue.sync {
            self.file = f
            self.fileURL = url
            self.firstHost = nil
            self.framesWritten = 0
            self.writeFailure = nil
        }
        lock.sync { writing = true }
    }

    /// Writes what is still inside the sample rate converter (write queue). Resets it for the next take.
    private func flushConverters(into file: AVAudioFile) {
        guard let outFormat = outFormat else { return }
        for (_, converter) in converters {
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 4096) else { continue }
            var rounds = 0
            while rounds < 16 {
                rounds += 1
                out.frameLength = 0
                var convError: NSError?
                let status = converter.convert(to: out, error: &convError) { _, outStatus in
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if out.frameLength > 0 {
                    do {
                        try file.write(from: out)
                        framesWritten += Int64(out.frameLength)
                    } catch {
                        writeFailure = ErrorCenter.describe(error)
                        break
                    }
                }
                if status != .haveData { break }
            }
            converter.reset()
        }
        converters.removeAll()
    }

    /// Stops writing, closes the file and returns what was recorded (on the main thread).
    /// The completion is always called, so a take is never lost silently.
    func endWriting(completion: @escaping (RecordedAudio?, String?) -> Void) {
        lock.sync { writing = false }
        writeQueue.async {
            if let f = self.file { self.flushConverters(into: f) } else { self.converters.removeAll() }
            let url = self.fileURL
            let first = self.firstHost
            let frames = self.framesWritten
            let failure = self.writeFailure
            self.file = nil          // closes the file
            self.fileURL = nil
            var result: RecordedAudio? = nil
            if let url = url, let first = first, frames > 0 {
                result = RecordedAudio(fileName: url.lastPathComponent, url: url, firstSampleHost: first,
                                       frames: frames, sampleRate: AudioRecorder.fileSampleRate)
            }
            DispatchQueue.main.async { completion(result, failure) }
        }
    }
}
