import AVFoundation

/// Renders a comp into one new mono file (32-bit float CAF) in the project's audio folder.
/// Plain file reading and writing, no audio engine; call it off the main thread.
enum CompFlattener {
    /// Length of the short fade on each side of a join between two takes, so a join does not click.
    static let joinFade = 0.003
    /// Longest comp that is flattened in memory.
    static let maxSeconds: Double = 30 * 60

    /// Writes the comp described by `plan` to `dir/outputName` and returns the new file's length in seconds.
    static func render(plan: [FlattenPiece], totalSeconds: Double, dir: URL, outputName: String) throws -> Double {
        guard totalSeconds > 0, !plan.isEmpty else {
            throw AppMessage("The comp is empty, so there is nothing to flatten.")
        }
        guard totalSeconds <= maxSeconds else {
            throw AppMessage("The region is longer than 30 minutes, which is too long to flatten.")
        }

        // Open every take once and check that they can be mixed into one file.
        var sampleRate: Double = 0
        var files: [String: AVAudioFile] = [:]
        for p in plan where files[p.fileName] == nil {
            let file: AVAudioFile
            do {
                file = try AVAudioFile(forReading: dir.appendingPathComponent(p.fileName))
            } catch {
                throw AppMessage("The take \(p.fileName) could not be read. \(ErrorCenter.describe(error))")
            }
            let fmt = file.processingFormat
            guard fmt.channelCount == 1 else {
                throw AppMessage("The take \(p.fileName) is not a mono recording, so the comp cannot be flattened.")
            }
            if sampleRate == 0 {
                sampleRate = fmt.sampleRate
            } else if abs(fmt.sampleRate - sampleRate) > 0.5 {
                throw AppMessage("The takes were recorded at different sample rates, so the comp cannot be flattened.")
            }
            files[p.fileName] = file
        }
        guard sampleRate > 0 else { throw AppMessage("The takes have no usable audio.") }

        let totalFrames = Int((totalSeconds * sampleRate).rounded())
        guard totalFrames > 0 else { throw AppMessage("The comp is too short to flatten.") }
        var out = [Float](repeating: 0, count: totalFrames)
        let fadeFrames = max(1, Int(joinFade * sampleRate))
        let chunk = 16384

        for (i, p) in plan.enumerated() {
            guard let file = files[p.fileName] else { continue }
            let pieceStart = max(0, Int((p.outStart * sampleRate).rounded()))
            var pieceEnd = Int(((p.outStart + p.duration) * sampleRate).rounded())
            if i + 1 < plan.count { pieceEnd = Int((plan[i + 1].outStart * sampleRate).rounded()) }
            pieceEnd = min(totalFrames, pieceEnd)
            if pieceEnd <= pieceStart { continue }

            var dst = pieceStart
            var src = Int((p.fileStart * sampleRate).rounded())
            if src < 0 {
                // The take starts later than the region: leave silence until it does.
                dst -= src
                src = 0
            }
            let count = min(pieceEnd - dst, Int(file.length) - src)
            if count > 0 {
                guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk)) else {
                    throw AppMessage("Could not allocate memory to flatten the comp.")
                }
                file.framePosition = AVAudioFramePosition(src)
                var done = 0
                while done < count {
                    let want = min(chunk, count - done)
                    try file.read(into: buf, frameCount: AVAudioFrameCount(want))
                    let got = Int(buf.frameLength)
                    if got == 0 { break }
                    guard let ch = buf.floatChannelData else { throw AppMessage("The take \(p.fileName) returned no audio.") }
                    let n = min(got, count - done)
                    for k in 0..<n { out[dst + done + k] = ch[0][k] }
                    done += n
                }
            }

            // Short fades at the joins (not at the region edges).
            let fade = min(fadeFrames, (pieceEnd - pieceStart) / 2)
            if fade > 0 {
                if i > 0 {
                    for k in 0..<fade { out[pieceStart + k] *= Float(k) / Float(fade) }
                }
                if i + 1 < plan.count {
                    for k in 0..<fade { out[pieceEnd - 1 - k] *= Float(k) / Float(fade) }
                }
            }
        }

        let url = dir.appendingPathComponent(outputName)
        do {
            try write(out, sampleRate: sampleRate, to: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw AppMessage("The flattened take could not be saved. \(ErrorCenter.describe(error))")
        }
        return Double(totalFrames) / sampleRate
    }

    /// Writes mono samples to a new file. The file is closed when this function returns.
    private static func write(_ samples: [Float], sampleRate: Double, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunk = 16384
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk)),
              let ch = buf.floatChannelData else {
            throw AppMessage("Could not allocate memory to write the flattened take.")
        }
        var pos = 0
        while pos < samples.count {
            let n = min(chunk, samples.count - pos)
            for k in 0..<n { ch[0][k] = samples[pos + k] }
            buf.frameLength = AVAudioFrameCount(n)
            try file.write(from: buf)
            pos += n
        }
    }
}
