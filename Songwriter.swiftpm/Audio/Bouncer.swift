import AVFoundation
import AudioToolbox

struct BounceReport {
    var lufsBefore: Double
    var lufsAfter: Double
    var truePeakDB: Double
    var gainDB: Double
    var seconds: Double
    /// True when the mix was so quiet that the normalisation gain reached its limit, so it ends up below the target.
    var gainCapped: Bool = false

    /// One or two plain English sentences for the bounce sheet.
    var summary: String {
        var text = String(format: "Loudness %.1f LUFS (was %.1f before normalising), true peak %.1f dB, length %.0f s.",
                          lufsAfter, lufsBefore, truePeakDB, seconds)
        if gainCapped {
            text += String(format: " The mix is very quiet, so it was raised by the maximum of %.0f dB and is quieter than %.0f LUFS. Turn up the tracks if you want it louder.",
                           Bouncer.maxGainDB, Bouncer.targetLUFS)
        }
        return text
    }
}

/// Offline rendering (manual rendering mode on a separate engine), loudness normalisation and file writing.
///
/// Memory: nothing here holds the whole song. The mix is rendered in blocks to a temporary 32-bit float CAF file
/// while a streaming BS.1770 meter measures it (pass 1). Pass 2 reads the temporary file in chunks, applies the
/// normalisation gain, runs a streaming true-peak limiter and writes the WAV and/or M4A chunk by chunk.
///
/// Order of processing for the mix: render (master limiter of the live graph bypassed) -> measure loudness ->
/// gain (capped at +12 dB) -> true-peak limiter (-1 dBTP for WAV, -1.5 dBTP for M4A because AAC can overshoot).
///
/// Stems: each stem is rendered with the same graph but only its own track, with the master limiter bypassed and no
/// normalisation. The track's own reverb send stays in its stem (audio tracks with the vocal chain feed the shared
/// reverb), so the stems added together come out close to the mix before normalisation. Stems are written as 32-bit
/// float WAV so that a loud track can go above 0 dBFS without clipping.
enum Bouncer {
    static let sampleRate: Double = 48000
    static let targetLUFS: Double = -14.0
    /// True-peak ceiling for the WAV mix.
    static let ceilingDB: Double = -1.0
    /// True-peak ceiling for the M4A mix: AAC encoding can overshoot, so leave half a dB more headroom.
    static let m4aCeilingDB: Double = -1.5
    /// Largest normalisation boost, so a quiet sparse demo is not slammed into the limiter.
    static let maxGainDB: Double = 12.0
    static let minGainDB: Double = -40.0

    private static let renderBlock = 4096
    private static let ioChunk = 8192

    private struct OfflineEvent {
        var frame: Int
        var order: UInt8
        var pitch: UInt8
        var vel: UInt8
        var sampler: AVAudioUnitSampler?
    }

    private struct RenderStats {
        var totalFrames: Int
        var songFrames: Int
        /// Last frame with audible output, or -1.
        var lastSoundFrame: Int
    }

    // MARK: Public API

    /// Renders, normalises and writes the song mix. Pass nil for a format that is not wanted.
    static func bounceMix(song: Song, audioDir: URL, wavURL: URL?, m4aURL: URL?,
                          progress: (String, Double) -> Void, isCancelled: () -> Bool) throws -> BounceReport {
        guard wavURL != nil || m4aURL != nil else {
            throw AppMessage("Choose WAV or M4A to bounce the mix.")
        }
        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("Songwriter bounce \(UUID().uuidString).caf")
        defer { try? fm.removeItem(at: tempURL) }
        do {
            // Pass 1: render to the temporary file and measure loudness.
            var meter: LoudnessMeter? = LoudnessMeter(channelCount: 2, sampleRate: sampleRate)
            let stats = try renderToFile(song: song, audioDir: audioDir, only: nil, url: tempURL,
                                         settings: floatSettings(), what: "the temporary mix file",
                                         meter: &meter,
                                         progress: { p in progress("Rendering the mix", p * 0.75) },
                                         isCancelled: isCancelled)
            guard let before = meter?.integratedLUFS else {
                throw AppMessage("The mix is silent or too short to measure loudness. Add some notes or a recording and try again.")
            }
            let rawGain = targetLUFS - before
            let gainDB = max(minGainDB, min(maxGainDB, rawGain))
            let capped = rawGain > maxGainDB + 0.05

            // Trim trailing silence, but never cut the song itself.
            let keep = min(stats.totalFrames, max(stats.songFrames, stats.lastSoundFrame + Int(0.25 * sampleRate)))

            // Pass 2: gain, limiter, final files.
            progress("Writing the mix", 0.76)
            let result = try writeNormalised(from: tempURL, frames: keep, gain: Float(Loudness.linear(fromDB: gainDB)),
                                             wavURL: wavURL, m4aURL: m4aURL,
                                             progress: { p in progress("Writing the mix", 0.76 + p * 0.24) },
                                             isCancelled: isCancelled)
            if let u = wavURL { try verifyReadable(u, what: "WAV file") }
            if let u = m4aURL { try verifyReadable(u, what: "M4A file") }
            progress("Writing the mix", 1.0)
            return BounceReport(lufsBefore: before, lufsAfter: result.lufs ?? (before + gainDB),
                                truePeakDB: result.truePeakDB, gainDB: gainDB,
                                seconds: Double(keep) / sampleRate, gainCapped: capped)
        } catch {
            if let u = wavURL { try? fm.removeItem(at: u) }
            if let u = m4aURL { try? fm.removeItem(at: u) }
            throw error
        }
    }

    /// Renders one track as a stem (32-bit float WAV, full length from bar 1, no normalising, master limiter bypassed).
    static func bounceStem(song: Song, audioDir: URL, trackID: UUID, to url: URL,
                           progress: (Double) -> Void, isCancelled: () -> Bool) throws {
        var meter: LoudnessMeter? = nil
        do {
            _ = try renderToFile(song: song, audioDir: audioDir, only: trackID, url: url,
                                 settings: floatSettings(), what: "the stem file",
                                 meter: &meter, progress: progress, isCancelled: isCancelled)
            try verifyReadable(url, what: "stem file")
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    // MARK: Pass 1

    /// Renders into a new file at `url` and feeds `meter` (when not nil). The writer is closed when this returns.
    private static func renderToFile(song: Song, audioDir: URL, only trackID: UUID?, url: URL,
                                     settings: [String: Any], what: String,
                                     meter: inout LoudnessMeter?,
                                     progress: (Double) -> Void, isCancelled: () -> Bool) throws -> RenderStats {
        let writer = try makeWriter(url: url, settings: settings, what: what)
        guard let staging = AVAudioPCMBuffer(pcmFormat: writer.processingFormat,
                                             frameCapacity: AVAudioFrameCount(renderBlock)) else {
            throw AppMessage("Could not allocate the file writer.")
        }
        var localMeter = meter
        let stats = try renderOffline(song: song, audioDir: audioDir, only: trackID, progress: progress,
                                      isCancelled: isCancelled) { buf in
            Bouncer.copy(buf, into: staging)
            do {
                try writer.write(from: staging)
            } catch {
                throw AppMessage("Could not write \(what). There may not be enough free space on this device. \(ErrorCenter.describe(error))")
            }
            if localMeter != nil, let ptrs = Bouncer.readPointers(staging) {
                localMeter?.process(ptrs, frameCount: Int(staging.frameLength))
            }
        }
        meter = localMeter
        return stats
    }

    /// Renders the song (or a single track for stems) block by block and hands each block to `sink`.
    private static func renderOffline(song songIn: Song, audioDir: URL, only trackID: UUID?,
                                      progress: (Double) -> Void, isCancelled: () -> Bool,
                                      sink: (AVAudioPCMBuffer) throws -> Void) throws -> RenderStats {
        var song = songIn
        if trackID != nil {
            song.tracks = song.tracks.map { t in
                var c = t
                c.muted = false
                c.solo = false
                return c
            }
        }
        let sr = sampleRate
        let spb = song.secondsPerBeat
        let songSeconds = song.lengthBeats * spb
        let hasReverb = song.tracks.contains { $0.kind == .audio && $0.vocalChain && $0.reverbAmount > 0 }
        let tail = hasReverb ? 3.5 : 1.5
        let totalFrames = Int((songSeconds + tail) * sr)
        guard totalFrames > 0 else { throw AppMessage("The song is empty, so there is nothing to render.") }

        let engine = AVAudioEngine()
        let graph = AudioGraph(engine: engine, sampleRate: sr)
        graph.soundFontURL = ResourceLocator.soundFontURL
        let renderFormat = graph.stereo
        try engine.enableManualRenderingMode(.offline, format: renderFormat,
                                             maximumFrameCount: AVAudioFrameCount(renderBlock))
        graph.configure(song: song, only: trackID)
        for issue in graph.takeIssues() { ErrorCenter.post(issue, warning: true) }
        // The live graph's master peak limiter would act before normalisation; our own limiter runs afterwards.
        // This engine is private to the bounce, so nothing needs restoring.
        graph.limiter.bypass = true

        // Audio tracks: schedule each region straight from its file (no full-length buffers).
        var players: [AVAudioPlayerNode] = []
        // A comp reads the same take files many times: open each file once.
        var files: [String: AVAudioFile] = [:]
        var failed = Set<String>()
        for t in song.tracks where t.kind == .audio && (trackID == nil || t.id == trackID) {
            guard AudioGraph.isAudible(t, in: song), let player = graph.player(for: t.id) else { continue }
            let regions = t.regions
                .filter { $0.kind == .audio && $0.activeTakeValue != nil }
                .sorted { $0.startBeat < $1.startBeat }
            var scheduled = false
            for (ri, r) in regions.enumerated() {
                // Where regions overlap on one track, the later region takes over (a player plays one thing at a time).
                var regionEnd = Int(((r.startBeat + r.lengthBeats) * spb * sr).rounded())
                if ri + 1 < regions.count {
                    regionEnd = min(regionEnd, Int((regions[ri + 1].startBeat * spb * sr).rounded()))
                }
                regionEnd = min(regionEnd, totalFrames)
                // Each part of the comp is read from its own take (one part covering the region when there is no comp).
                for piece in r.playbackPieces() {
                    let take = piece.take
                    let file: AVAudioFile
                    if let cached = files[take.fileName] {
                        file = cached
                    } else {
                        let url = audioDir.appendingPathComponent(take.fileName)
                        do {
                            file = try AVAudioFile(forReading: url)
                        } catch {
                            if failed.insert(take.fileName).inserted {
                                ErrorCenter.post("The take \(take.fileName) could not be read, so it is missing from the bounce. \(ErrorCenter.describe(error))")
                            }
                            continue
                        }
                        files[take.fileName] = file
                    }
                    let fmt = file.processingFormat
                    if fmt.channelCount != 1 || abs(fmt.sampleRate - sr) > 0.5 {
                        if failed.insert(take.fileName).inserted {
                            ErrorCenter.post("The take \(take.fileName) has an unsupported audio format and is missing from the bounce.")
                        }
                        continue
                    }
                    var placeAt = Int(((r.startBeat + piece.start) * spb * sr).rounded())
                    let endAt = min(regionEnd, Int(((r.startBeat + piece.end) * spb * sr).rounded()))
                    var readStart = Int((r.fileSeconds(take: take, atRegionBeat: piece.start, secondsPerBeat: spb) * fmt.sampleRate).rounded())
                    if readStart < 0 {
                        // The take starts later than the region: delay the start.
                        placeAt -= readStart
                        readStart = 0
                    }
                    if placeAt < 0 {
                        readStart -= placeAt
                        placeAt = 0
                    }
                    let count = min(endAt - placeAt, Int(file.length) - readStart)
                    if count <= 0 { continue }
                    player.scheduleSegment(file, startingFrame: AVAudioFramePosition(readStart),
                                           frameCount: AVAudioFrameCount(count),
                                           at: AVAudioTime(sampleTime: AVAudioFramePosition(placeAt), atRate: sr),
                                           completionHandler: nil)
                    scheduled = true
                }
            }
            if scheduled { players.append(player) }
        }

        // MIDI events.
        var events: [OfflineEvent] = []
        for t in song.tracks where t.kind == .instrument && (trackID == nil || t.id == trackID) {
            guard AudioGraph.isAudible(t, in: song), let sampler = graph.sampler(for: t.id) else { continue }
            for n in song.playbackNotes(for: t) {
                let on = Int((n.start * spb * sr).rounded())
                let off = max(on + 1, Int(((n.start + n.length) * spb * sr).rounded()))
                let p = UInt8(max(0, min(127, n.pitch)))
                let v = UInt8(max(1, min(127, n.velocity)))
                events.append(OfflineEvent(frame: on, order: 3, pitch: p, vel: v, sampler: sampler))
                events.append(OfflineEvent(frame: off, order: 0, pitch: p, vel: 0, sampler: sampler))
            }
            for pe in song.playbackPedal(for: t) {
                let f = Int((pe.beat * spb * sr).rounded())
                events.append(OfflineEvent(frame: f, order: pe.down ? 2 : 1, pitch: 0, vel: 0, sampler: sampler))
            }
        }
        events.sort { a, b in
            if a.frame != b.frame { return a.frame < b.frame }
            return a.order < b.order
        }

        engine.prepare()
        try engine.start()
        defer { engine.stop() }
        for player in players { player.play() }

        guard let outBuf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                            frameCapacity: AVAudioFrameCount(renderBlock)) else {
            throw AppMessage("Could not allocate the render buffer.")
        }
        var frame = 0
        var idx = 0
        var stalls = 0
        var lastReport = 0
        var lastSound = -1
        while frame < totalFrames {
            if isCancelled() { throw AppMessage("The bounce was cancelled.") }
            // Events are sent right before the render call that starts exactly on their frame, so they sound
            // sample-accurately: each render call is split at the next event's frame.
            while idx < events.count && events[idx].frame <= frame {
                let e = events[idx]
                switch e.order {
                case 3: e.sampler?.startNote(e.pitch, withVelocity: e.vel, onChannel: 0)
                case 0: e.sampler?.stopNote(e.pitch, onChannel: 0)
                case 2: e.sampler?.sendController(64, withValue: 127, onChannel: 0)
                default: e.sampler?.sendController(64, withValue: 0, onChannel: 0)
                }
                idx += 1
            }
            var n = min(renderBlock, totalFrames - frame)
            if idx < events.count { n = min(n, events[idx].frame - frame) }
            n = max(1, n)
            let status = try engine.renderOffline(AVAudioFrameCount(n), to: outBuf)
            switch status {
            case .success:
                let got = Int(outBuf.frameLength)
                if got == 0 {
                    stalls += 1
                    if stalls > 2000 { throw AppMessage("The renderer stalled. Try bouncing again.") }
                    continue
                }
                stalls = 0
                guard let ch = outBuf.floatChannelData else { throw AppMessage("The renderer returned no audio.") }
                let chans = Int(outBuf.format.channelCount)
                for c in 0..<chans {
                    let p = ch[c]
                    var i = got - 1
                    while i >= 0 && frame + i > lastSound {
                        if abs(p[i]) >= 1e-4 {
                            lastSound = frame + i
                            break
                        }
                        i -= 1
                    }
                }
                try sink(outBuf)
                frame += got
            case .cannotDoInCurrentContext, .insufficientDataFromInputNode:
                stalls += 1
                if stalls > 2000 { throw AppMessage("The renderer stalled. Try bouncing again.") }
                Thread.sleep(forTimeInterval: 0.001)
            case .error:
                throw AppMessage("The audio renderer reported an error.")
            @unknown default:
                throw AppMessage("The audio renderer returned an unexpected result.")
            }
            if frame - lastReport > Int(sr) {
                lastReport = frame
                progress(Double(frame) / Double(totalFrames))
            }
        }
        progress(1.0)
        return RenderStats(totalFrames: totalFrames, songFrames: Int(songSeconds * sr), lastSoundFrame: lastSound)
    }

    // MARK: Pass 2

    /// Reads the temporary render in chunks, applies gain and the true-peak limiter, writes the final files.
    /// Returns the loudness and true peak of the WAV output (or the M4A output when there is no WAV).
    private static func writeNormalised(from tempURL: URL, frames keep: Int, gain: Float,
                                        wavURL: URL?, m4aURL: URL?,
                                        progress: (Double) -> Void,
                                        isCancelled: () -> Bool) throws -> (lufs: Double?, truePeakDB: Double) {
        let reader: AVAudioFile
        do {
            reader = try AVAudioFile(forReading: tempURL)
        } catch {
            throw AppMessage("Could not read back the rendered mix. \(ErrorCenter.describe(error))")
        }
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(ioChunk)) else {
            throw AppMessage("Could not allocate the file reader.")
        }

        struct Output {
            let file: AVAudioFile
            let buffer: AVAudioPCMBuffer
            let limiter: StreamingLimiter
            let name: String
        }
        var outputs: [Output] = []
        func addOutput(_ url: URL?, settings: [String: Any], ceiling: Double, name: String) throws {
            guard let url = url else { return }
            let file = try Bouncer.makeWriter(url: url, settings: settings, what: "the \(name)")
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(Bouncer.ioChunk)) else {
                throw AppMessage("Could not allocate the file writer.")
            }
            let lim = StreamingLimiter(channelCount: Int(file.processingFormat.channelCount), sampleRate: Bouncer.sampleRate,
                                       ceilingDB: ceiling, preGain: gain)
            outputs.append(Output(file: file, buffer: buf, limiter: lim, name: name))
        }
        try addOutput(wavURL, settings: wav24Settings(), ceiling: ceilingDB, name: "WAV file")
        try addOutput(m4aURL, settings: m4aSettings(), ceiling: m4aCeilingDB, name: "M4A file")
        guard !outputs.isEmpty else { throw AppMessage("Choose WAV or M4A to bounce the mix.") }

        var meter = LoudnessMeter(channelCount: 2, sampleRate: sampleRate)
        let peakMeter = TruePeakMeter(channelCount: 2)

        func emit(_ o: Output, index: Int, frames: Int) throws {
            guard frames > 0 else { return }
            o.buffer.frameLength = AVAudioFrameCount(frames)
            do {
                try o.file.write(from: o.buffer)
            } catch {
                throw AppMessage("Could not write the \(o.name). There may not be enough free space on this device. \(ErrorCenter.describe(error))")
            }
            if index == 0, let ptrs = Bouncer.readPointers(o.buffer) {
                meter.process(ptrs, frameCount: frames)
                peakMeter.process(ptrs, frameCount: frames)
            }
        }

        var pos = 0
        var lastReport = 0
        while pos < keep {
            if isCancelled() { throw AppMessage("The bounce was cancelled.") }
            let want = min(ioChunk, keep - pos)
            do {
                try reader.read(into: inBuf, frameCount: AVAudioFrameCount(want))
            } catch {
                throw AppMessage("Could not read back the rendered mix. \(ErrorCenter.describe(error))")
            }
            let got = Int(inBuf.frameLength)
            if got == 0 { break }
            guard let inPtrs = readPointers(inBuf) else { throw AppMessage("The rendered mix could not be read.") }
            for (i, o) in outputs.enumerated() {
                guard let outPtrs = writePointers(o.buffer) else { throw AppMessage("Could not allocate the file writer.") }
                let made = o.limiter.process(inPtrs, frameCount: got, output: outPtrs)
                try emit(o, index: i, frames: made)
            }
            pos += got
            if pos - lastReport > Int(sampleRate) * 10 {
                lastReport = pos
                progress(Double(pos) / Double(max(1, keep)))
            }
        }
        for (i, o) in outputs.enumerated() {
            guard let outPtrs = writePointers(o.buffer) else { throw AppMessage("Could not allocate the file writer.") }
            let made = o.limiter.finish(output: outPtrs)
            try emit(o, index: i, frames: made)
        }
        peakMeter.finish()
        progress(1.0)
        return (meter.integratedLUFS, peakMeter.peakDB)
        // The writers close (and the M4A is finalised) when `outputs` goes away at the end of this function.
    }

    // MARK: Helpers

    private static func floatSettings() -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    private static func wav24Settings() -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    private static func m4aSettings() -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256000,
        ]
    }

    private static func makeWriter(url: URL, settings: [String: Any], what: String) throws -> AVAudioFile {
        try? FileManager.default.removeItem(at: url)
        do {
            return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AppMessage("Could not create \(what). \(ErrorCenter.describe(error))")
        }
    }

    /// Checks that a finished file can be opened and is not empty.
    private static func verifyReadable(_ url: URL, what: String) throws {
        do {
            let f = try AVAudioFile(forReading: url)
            if f.length <= 0 { throw AppMessage("The \(what) came out empty.") }
        } catch let e as AppMessage {
            throw AppMessage("\(e.text) Try bouncing again.")
        } catch {
            throw AppMessage("The \(what) was written but cannot be opened. Try bouncing again. \(ErrorCenter.describe(error))")
        }
    }

    /// Copies a float buffer into another (same frame count, channels mapped, extra channels get channel 0).
    private static func copy(_ src: AVAudioPCMBuffer, into dst: AVAudioPCMBuffer) {
        let n = min(Int(src.frameLength), Int(dst.frameCapacity))
        guard let s = src.floatChannelData, let d = dst.floatChannelData else {
            dst.frameLength = 0
            return
        }
        let sc = Int(src.format.channelCount)
        let dc = Int(dst.format.channelCount)
        for c in 0..<dc {
            let from = s[min(c, sc - 1)]
            let to = d[c]
            for i in 0..<n { to[i] = from[i] }
        }
        dst.frameLength = AVAudioFrameCount(n)
    }

    private static func readPointers(_ buf: AVAudioPCMBuffer) -> [UnsafePointer<Float>]? {
        guard let ch = buf.floatChannelData else { return nil }
        let n = Int(buf.format.channelCount)
        guard n > 0 else { return nil }
        return (0..<n).map { UnsafePointer(ch[$0]) }
    }

    private static func writePointers(_ buf: AVAudioPCMBuffer) -> [UnsafeMutablePointer<Float>]? {
        guard let ch = buf.floatChannelData else { return nil }
        let n = Int(buf.format.channelCount)
        guard n > 0 else { return nil }
        return (0..<n).map { ch[$0] }
    }
}
