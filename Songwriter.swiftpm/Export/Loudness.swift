import Foundation

/// ITU-R BS.1770-4 loudness measurement and a simple true-peak-safe limiter.
enum Loudness {
    struct Biquad {
        var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
        var z1: Double = 0
        var z2: Double = 0

        init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
            self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
        }

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    /// The two K-weighting stages for a sample rate.
    static func kWeighting(sampleRate fs: Double) -> (shelf: Biquad, highpass: Biquad) {
        // Stage 1: high shelf
        var f0 = 1681.974450955533
        let g = 3.999843853973347
        var q = 0.7071752369554196
        var k = tan(Double.pi * f0 / fs)
        let vh = pow(10.0, g / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        var a0 = 1.0 + k / q + k * k
        let shelf = Biquad(b0: (vh + vb * k / q + k * k) / a0,
                           b1: 2.0 * (k * k - vh) / a0,
                           b2: (vh - vb * k / q + k * k) / a0,
                           a1: 2.0 * (k * k - 1.0) / a0,
                           a2: (1.0 - k / q + k * k) / a0)
        // Stage 2: RLB high pass
        f0 = 38.13547087602444
        q = 0.5003270373238773
        k = tan(Double.pi * f0 / fs)
        a0 = 1.0 + k / q + k * k
        let hp = Biquad(b0: 1.0, b1: -2.0, b2: 1.0,
                        a1: 2.0 * (k * k - 1.0) / a0,
                        a2: (1.0 - k / q + k * k) / a0)
        return (shelf, hp)
    }

    /// Integrated loudness in LUFS (nil when the signal is too short or entirely below the absolute gate).
    static func integratedLUFS(channels: [[Float]], sampleRate: Double) -> Double? {
        guard !channels.isEmpty, let frames = channels.first?.count, frames > 0 else { return nil }
        let hop = Int((sampleRate * 0.1).rounded())
        let blockChunks = 4
        guard hop > 0, frames >= hop * blockChunks else { return nil }
        let chunkCount = frames / hop

        // Sum of squares per 100 ms chunk, summed over channels (all channel weights are 1.0).
        var chunkEnergy = [Double](repeating: 0, count: chunkCount)
        for ch in channels {
            guard ch.count >= chunkCount * hop else { return nil }
            var filters = kWeighting(sampleRate: sampleRate)
            for c in 0..<chunkCount {
                var sum = 0.0
                let base = c * hop
                for i in 0..<hop {
                    let x = Double(ch[base + i])
                    let y = filters.highpass.process(filters.shelf.process(x))
                    sum += y * y
                }
                chunkEnergy[c] += sum
            }
        }

        let blockLen = Double(hop * blockChunks)
        var blocks: [Double] = []   // mean square (summed over channels) per 400 ms block, 75% overlap
        if chunkCount >= blockChunks {
            for start in 0...(chunkCount - blockChunks) {
                var e = 0.0
                for k in 0..<blockChunks { e += chunkEnergy[start + k] }
                blocks.append(e / blockLen)
            }
        }
        return gatedLoudness(blockPowers: blocks)
    }

    /// BS.1770 gating (absolute -70 LUFS, then relative -10 LU) over 400 ms block mean squares.
    static func gatedLoudness(blockPowers blocks: [Double]) -> Double? {
        func lufs(_ z: Double) -> Double { -0.691 + 10.0 * log10(max(z, 1e-20)) }

        let absGated = blocks.filter { lufs($0) > -70.0 }
        guard !absGated.isEmpty else { return nil }
        let meanAbs = absGated.reduce(0, +) / Double(absGated.count)
        let relThreshold = lufs(meanAbs) - 10.0
        let relGated = absGated.filter { lufs($0) >= relThreshold }
        guard !relGated.isEmpty else { return nil }
        let mean = relGated.reduce(0, +) / Double(relGated.count)
        return lufs(mean)
    }

    static func dB(fromLinear x: Double) -> Double { 20.0 * log10(max(x, 1e-12)) }
    static func linear(fromDB db: Double) -> Double { pow(10.0, db / 20.0) }

    /// Catmull-Rom interpolation value between p1 and p2 at t in 0...1.
    @inline(__always)
    private static func cubic(_ p0: Float, _ p1: Float, _ p2: Float, _ p3: Float, _ t: Float) -> Float {
        let a = -0.5 * p0 + 1.5 * p1 - 1.5 * p2 + 0.5 * p3
        let b = p0 - 2.5 * p1 + 2.0 * p2 - 0.5 * p3
        let c = -0.5 * p0 + 0.5 * p2
        return ((a * t + b) * t + c) * t + p1
    }

    /// Estimated true peak (linear) using 4x oversampling.
    static func truePeak(_ x: [Float]) -> Float {
        let n = x.count
        if n == 0 { return 0 }
        var peak: Float = 0
        for i in 0..<n {
            peak = max(peak, abs(x[i]))
            if i + 1 < n {
                let p0 = i > 0 ? x[i - 1] : x[i]
                let p3 = i + 2 < n ? x[i + 2] : x[i + 1]
                for t in [Float(0.25), 0.5, 0.75] {
                    peak = max(peak, abs(cubic(p0, x[i], x[i + 1], p3, t)))
                }
            }
        }
        return peak
    }

    static func truePeak(channels: [[Float]]) -> Float {
        var p: Float = 0
        for c in channels { p = max(p, truePeak(c)) }
        return p
    }

    static func samplePeak(channels: [[Float]]) -> Float {
        var p: Float = 0
        for c in channels { for s in c { p = max(p, abs(s)) } }
        return p
    }

    /// Offline look-ahead limiter. Brings the estimated true peak down to `ceilingDB` (dBFS).
    static func limit(channels: inout [[Float]], ceilingDB: Double, sampleRate: Double) {
        guard let n = channels.first?.count, n > 0 else { return }
        let ceil = Float(linear(fromDB: ceilingDB))
        let w = max(2, Int(sampleRate * 0.005))

        // Required gain per sample, from sample and inter-sample peaks.
        var required = [Float](repeating: 1, count: n)
        var needsLimiting = false
        for ch in channels {
            for i in 0..<n {
                var p = abs(ch[i])
                if i + 1 < n {
                    let p0 = i > 0 ? ch[i - 1] : ch[i]
                    let p3 = i + 2 < n ? ch[i + 2] : ch[i + 1]
                    for t in [Float(0.25), 0.5, 0.75] {
                        p = max(p, abs(cubic(p0, ch[i], ch[i + 1], p3, t)))
                    }
                }
                if p > ceil {
                    needsLimiting = true
                    required[i] = min(required[i], ceil / p)
                }
            }
        }
        if needsLimiting {
            // Sliding window minimum over w samples with padding of ones, then a box filter of w samples.
            let padded = [Float](repeating: 1, count: w - 1) + required + [Float](repeating: 1, count: w - 1)
            let m = n + w - 1
            var mins = [Float](repeating: 1, count: m)
            let cap = w + 1
            var dq = [Int](repeating: 0, count: cap)
            var head = 0
            var size = 0
            for i in 0..<padded.count {
                let v = padded[i]
                while size > 0 {
                    let backIdx = dq[(head + size - 1) % cap]
                    if padded[backIdx] >= v { size -= 1 } else { break }
                }
                dq[(head + size) % cap] = i
                size += 1
                if dq[head] <= i - w {
                    head = (head + 1) % cap
                    size -= 1
                }
                if i >= w - 1 { mins[i - (w - 1)] = padded[dq[head]] }
            }
            var gain = [Float](repeating: 1, count: n)
            var running: Double = 0
            for j in 0..<min(w, m) { running += Double(mins[j]) }
            for i in 0..<n {
                gain[i] = Float(running / Double(w))
                let drop = i
                let add = i + w
                running -= Double(mins[drop])
                if add < m { running += Double(mins[add]) }
            }
            for c in 0..<channels.count {
                for i in 0..<n { channels[c][i] *= gain[i] }
            }
        }
        // Final guard against any residual overshoot.
        let tp = truePeak(channels: channels)
        if tp > ceil {
            let scale = ceil / tp
            for c in 0..<channels.count {
                for i in 0..<n { channels[c][i] *= scale }
            }
        }
    }
}

// MARK: - Streaming (chunked) loudness, true peak and limiter
//
// The bouncer never holds a whole song in memory. It renders in chunks and feeds these types chunk by chunk.
// Memory use is a few kilobytes plus one Double per 100 ms of audio (the loudness gating blocks).

/// Copies non-interleaved channel arrays into one temporary buffer and hands out a pointer per channel.
private func withChannelPointers<R>(_ channels: [[Float]], channelCount: Int, frames n: Int,
                                    _ body: ([UnsafePointer<Float>]) -> R) -> R {
    let count = max(1, channelCount)
    let storage = UnsafeMutablePointer<Float>.allocate(capacity: max(1, count * n))
    defer { storage.deallocate() }
    var ptrs: [UnsafePointer<Float>] = []
    for c in 0..<count {
        let dst = storage + c * n
        if channels.isEmpty {
            for i in 0..<n { dst[i] = 0 }
        } else {
            let src = channels[min(c, channels.count - 1)]
            for i in 0..<n { dst[i] = i < src.count ? src[i] : 0 }
        }
        ptrs.append(UnsafePointer(dst))
    }
    return body(ptrs)
}

/// Streaming ITU-R BS.1770-4 integrated loudness meter (K-weighting, 400 ms blocks with 75% overlap,
/// absolute and relative gating). Feed chunks of any size; the result matches `Loudness.integratedLUFS`.
struct LoudnessMeter {
    let sampleRate: Double
    let channelCount: Int
    private var shelves: [Loudness.Biquad]
    private var highpasses: [Loudness.Biquad]
    private let hop: Int
    private var fill = 0
    private var partial: [Double]
    private var recent: [Double] = []          // the last (up to 3) 100 ms chunk energies, oldest first
    /// Mean square (summed over channels) of each 400 ms block so far.
    private(set) var blockPowers: [Double] = []
    private(set) var framesProcessed = 0

    init(channelCount: Int, sampleRate: Double) {
        let count = max(1, channelCount)
        self.sampleRate = sampleRate
        self.channelCount = count
        let k = Loudness.kWeighting(sampleRate: sampleRate)
        shelves = Array(repeating: k.shelf, count: count)
        highpasses = Array(repeating: k.highpass, count: count)
        hop = max(1, Int((sampleRate * 0.1).rounded()))
        partial = Array(repeating: 0, count: count)
    }

    /// Integrated loudness in LUFS so far (nil when too short or silent).
    var integratedLUFS: Double? { Loudness.gatedLoudness(blockPowers: blockPowers) }

    /// Feeds `frameCount` frames; one pointer per channel.
    mutating func process(_ channels: [UnsafePointer<Float>], frameCount n: Int) {
        guard n > 0, !channels.isEmpty else { return }
        let done = (fill + n) / hop
        var completed = [Double](repeating: 0, count: done)
        for c in 0..<channelCount {
            let src = channels[min(c, channels.count - 1)]
            var sh = shelves[c]
            var hp = highpasses[c]
            var acc = partial[c]
            var f = fill
            var k = 0
            for i in 0..<n {
                let y = hp.process(sh.process(Double(src[i])))
                acc += y * y
                f += 1
                if f == hop {
                    completed[k] += acc
                    k += 1
                    acc = 0
                    f = 0
                }
            }
            shelves[c] = sh
            highpasses[c] = hp
            partial[c] = acc
        }
        fill = (fill + n) % hop
        framesProcessed += n
        for e in completed { pushChunk(e) }
    }

    /// Convenience for arrays (one array per channel, equal lengths).
    mutating func process(_ channels: [[Float]]) {
        guard let n = channels.first?.count, n > 0 else { return }
        let count = channelCount
        withChannelPointers(channels, channelCount: count, frames: n) { ptrs in
            self.process(ptrs, frameCount: n)
        }
    }

    private mutating func pushChunk(_ e: Double) {
        if recent.count == 3 {
            var sum = 0.0
            sum += recent[0]
            sum += recent[1]
            sum += recent[2]
            sum += e
            blockPowers.append(sum / Double(hop * 4))
            recent.removeFirst()
        }
        recent.append(e)
    }
}

/// 4x oversampling interpolator used for true-peak estimation: a 12-tap Hann-windowed sinc, split into the three
/// fractional phases 0.25, 0.5 and 0.75 between two samples (polyphase FIR).
enum TruePeakFIR {
    /// Taps on each side of the interval being interpolated.
    static let half = 6
    static let taps = 12

    /// coefficients[p * 12 + m]: phase p (0.25, 0.5, 0.75), tap m multiplies x[j - 5 + m] for the interval x[j]...x[j + 1].
    static let coefficients: [Float] = {
        var out = [Float](repeating: 0, count: 36)
        for p in 0..<3 {
            let d = Double(p + 1) / 4.0
            var row = [Double](repeating: 0, count: 12)
            var sum = 0.0
            for m in 0..<12 {
                let t = d - Double(m - 5)
                let sinc = abs(t) < 1e-12 ? 1.0 : sin(Double.pi * t) / (Double.pi * t)
                let u = t / Double(TruePeakFIR.half)
                let window = abs(u) < 1.0 ? 0.5 * (1.0 + cos(Double.pi * u)) : 0.0
                row[m] = sinc * window
                sum += row[m]
            }
            for m in 0..<12 { out[p * 12 + m] = Float(row[m] / sum) }
        }
        return out
    }()

    /// The largest factor by which an interpolated value can exceed the largest sample under the taps.
    static let bound: Float = {
        var b: Float = 1
        for p in 0..<3 {
            var s: Float = 0
            for m in 0..<12 { s += abs(TruePeakFIR.coefficients[p * 12 + m]) }
            b = max(b, s)
        }
        return b
    }()

    /// Peak of the interval between x[t - 6] and x[t - 5] (both samples and three points in between).
    /// `ring` holds one channel's recent samples; t is the index of the newest sample.
    @inline(__always)
    static func intervalPeak(_ ring: UnsafeMutablePointer<Float>, mask: Int, newest t: Int,
                             _ c: UnsafeMutablePointer<Float>) -> Float {
        var v1: Float = 0
        var v2: Float = 0
        var v3: Float = 0
        let base = t - 11
        for m in 0..<12 {
            let x = ring[(base + m) & mask]
            v1 += c[m] * x
            v2 += c[12 + m] * x
            v3 += c[24 + m] * x
        }
        let a = abs(ring[(t - 6) & mask])
        let b = abs(ring[(t - 5) & mask])
        return max(max(a, b), max(abs(v1), max(abs(v2), abs(v3))))
    }

    static func makeCoefficientBuffer() -> UnsafeMutablePointer<Float> {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: 36)
        for i in 0..<36 { p[i] = TruePeakFIR.coefficients[i] }
        return p
    }
}

/// Streaming true-peak meter (4x oversampled). Call `finish()` after the last chunk so the final samples are measured.
final class TruePeakMeter {
    let channelCount: Int
    private let ring: UnsafeMutablePointer<Float>      // 16 samples per channel
    private let flags: UnsafeMutablePointer<Int>       // loud-channel count per frame, 16 frames
    private let coeffs: UnsafeMutablePointer<Float>
    private let zeros: UnsafeMutablePointer<Float>
    private var loud = 0
    private var t = 0
    private var finished = false
    /// Highest estimated true peak so far (linear).
    private(set) var peak: Float = 0

    init(channelCount: Int) {
        let count = max(1, channelCount)
        self.channelCount = count
        let ringBuf = UnsafeMutablePointer<Float>.allocate(capacity: 16 * count)
        ringBuf.initialize(repeating: 0, count: 16 * count)
        ring = ringBuf
        let flagsBuf = UnsafeMutablePointer<Int>.allocate(capacity: 16)
        flagsBuf.initialize(repeating: 0, count: 16)
        flags = flagsBuf
        coeffs = TruePeakFIR.makeCoefficientBuffer()
        let zerosBuf = UnsafeMutablePointer<Float>.allocate(capacity: 16)
        zerosBuf.initialize(repeating: 0, count: 16)
        zeros = zerosBuf
    }

    deinit {
        ring.deallocate()
        flags.deallocate()
        coeffs.deallocate()
        zeros.deallocate()
    }

    var peakDB: Double { Loudness.dB(fromLinear: Double(peak)) }

    func process(_ channels: [UnsafePointer<Float>], frameCount n: Int) {
        guard n > 0, !channels.isEmpty else { return }
        let span = 2 * TruePeakFIR.half
        for i in 0..<n {
            let threshold = peak / TruePeakFIR.bound
            var count = 0
            for c in 0..<channelCount {
                let x = channels[min(c, channels.count - 1)][i]
                ring[c * 16 + (t & 15)] = x
                if abs(x) > threshold { count += 1 }
            }
            loud -= flags[(t - span) & 15]
            flags[t & 15] = count
            loud += count
            if loud > 0 {
                for c in 0..<channelCount {
                    let p = TruePeakFIR.intervalPeak(ring + c * 16, mask: 15, newest: t, coeffs)
                    if p > peak { peak = p }
                }
            }
            t += 1
        }
    }

    func process(_ channels: [[Float]]) {
        guard let n = channels.first?.count, n > 0 else { return }
        withChannelPointers(channels, channelCount: self.channelCount, frames: n) { ptrs in
            self.process(ptrs, frameCount: n)
        }
    }

    /// Measures the last few samples (the interpolator looks ahead by a few samples).
    func finish() {
        guard !finished else { return }
        finished = true
        let ptrs = [UnsafePointer<Float>](repeating: UnsafePointer(zeros), count: channelCount)
        process(ptrs, frameCount: TruePeakFIR.half)
    }
}

/// Streaming look-ahead limiter with 4x oversampled (true-peak) detection.
///
/// Signal flow per frame: input x pre-gain, true-peak detection, required gain, sliding minimum over the look-ahead
/// window, release, then a box filter of the same length. Because every gain value that reaches a sample is a mean of
/// values no larger than that sample's required gain, peaks never pass the ceiling; a final clamp guards the samples.
/// Output lags input by `latency` frames. Every output frame comes out exactly once: the frames returned by all
/// `process` calls followed by `finish` add up to the number of input frames.
final class StreamingLimiter {
    let channelCount: Int
    /// Hard ceiling (linear).
    let ceiling: Float
    let preGain: Float
    /// Frames of delay between input and output.
    let latency: Int
    private let target: Float          // ceiling minus 0.1 dB, the level the gain envelope aims at
    private let threshold: Float       // below this no interpolated value can reach the target
    private let window: Int
    private let cap: Int
    private let mask: Int
    private let ring: UnsafeMutablePointer<Float>
    private let coeffs: UnsafeMutablePointer<Float>
    private let flags: UnsafeMutablePointer<Int>
    private var loud = 0
    private var prevPeak: Float = 0
    private let dqIdx: UnsafeMutablePointer<Int>
    private let dqVal: UnsafeMutablePointer<Float>
    private let dqMask: Int
    private var dqHead = 0
    private var dqSize = 0
    private let releaseCoef: Float
    private var envPrev: Float = 1
    private let box: UnsafeMutablePointer<Float>
    private var boxPos = 0
    private var boxSum: Double
    private let zeros: UnsafeMutablePointer<Float>
    private var t = 0
    private var finished = false
    /// Smallest gain applied so far (1 = never limited).
    private(set) var minimumGain: Float = 1

    init(channelCount: Int, sampleRate: Double, ceilingDB: Double, preGain: Float = 1,
         lookaheadSeconds: Double = 0.005, releaseSeconds: Double = 0.1) {
        let count = max(1, channelCount)
        self.channelCount = count
        self.preGain = preGain
        ceiling = Float(Loudness.linear(fromDB: ceilingDB))
        let aim = Float(Loudness.linear(fromDB: ceilingDB - 0.1))
        target = aim
        threshold = aim / TruePeakFIR.bound
        let w = max(2, Int(sampleRate * lookaheadSeconds))
        window = w
        let lat = TruePeakFIR.half + w - 1
        latency = lat
        var c = 16
        while c < lat + 1 { c *= 2 }
        cap = c
        mask = c - 1
        let ringBuf = UnsafeMutablePointer<Float>.allocate(capacity: c * count)
        ringBuf.initialize(repeating: 0, count: c * count)
        ring = ringBuf
        coeffs = TruePeakFIR.makeCoefficientBuffer()
        let flagsBuf = UnsafeMutablePointer<Int>.allocate(capacity: 16)
        flagsBuf.initialize(repeating: 0, count: 16)
        flags = flagsBuf
        var dc = 2
        while dc < w + 1 { dc *= 2 }
        dqMask = dc - 1
        let dqIdxBuf = UnsafeMutablePointer<Int>.allocate(capacity: dc)
        dqIdxBuf.initialize(repeating: 0, count: dc)
        dqIdx = dqIdxBuf
        let dqValBuf = UnsafeMutablePointer<Float>.allocate(capacity: dc)
        dqValBuf.initialize(repeating: 1, count: dc)
        dqVal = dqValBuf
        let rs = max(1.0, releaseSeconds * sampleRate)
        releaseCoef = Float(exp(-1.0 / rs))
        let boxBuf = UnsafeMutablePointer<Float>.allocate(capacity: w)
        boxBuf.initialize(repeating: 1, count: w)
        box = boxBuf
        boxSum = Double(w)
        let zerosBuf = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        zerosBuf.initialize(to: 0)
        zeros = zerosBuf
    }

    deinit {
        ring.deallocate()
        coeffs.deallocate()
        flags.deallocate()
        dqIdx.deallocate()
        dqVal.deallocate()
        box.deallocate()
        zeros.deallocate()
    }

    /// Smallest gain applied so far, in dB (0 = never limited).
    var maximumReductionDB: Double { Loudness.dB(fromLinear: Double(minimumGain)) }

    /// Feeds `frameCount` input frames and writes the frames that are ready to `output` (capacity >= frameCount).
    /// Returns the number of frames written.
    @discardableResult
    func process(_ input: [UnsafePointer<Float>], frameCount n: Int, output: [UnsafeMutablePointer<Float>]) -> Int {
        guard n > 0, !input.isEmpty, !output.isEmpty, !finished else { return 0 }
        return run(input, silent: false, frameCount: n, output: output)
    }

    /// Flushes the look-ahead: writes the last `latency` frames to `output` (capacity >= latency). Returns frames written.
    @discardableResult
    func finish(output: [UnsafeMutablePointer<Float>]) -> Int {
        guard !finished, !output.isEmpty else { return 0 }
        finished = true
        let ptrs = [UnsafePointer<Float>](repeating: UnsafePointer(zeros), count: channelCount)
        return run(ptrs, silent: true, frameCount: latency, output: output)
    }

    /// Convenience for arrays: returns the frames that are ready (one array per channel).
    func process(_ input: [[Float]]) -> [[Float]] {
        guard let n = input.first?.count, n > 0 else { return Array(repeating: [], count: channelCount) }
        return collect(capacity: n) { out in
            withChannelPointers(input, channelCount: self.channelCount, frames: n) { ptrs in
                self.process(ptrs, frameCount: n, output: out)
            }
        }
    }

    /// Convenience for arrays: the remaining frames after the last `process` call.
    func finish() -> [[Float]] {
        return collect(capacity: max(1, latency)) { out in self.finish(output: out) }
    }

    private func collect(capacity: Int, _ body: ([UnsafeMutablePointer<Float>]) -> Int) -> [[Float]] {
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacity * channelCount)
        defer { storage.deallocate() }
        var ptrs: [UnsafeMutablePointer<Float>] = []
        for c in 0..<channelCount { ptrs.append(storage + c * capacity) }
        let got = body(ptrs)
        var out: [[Float]] = []
        for c in 0..<channelCount {
            out.append(Array(UnsafeBufferPointer(start: ptrs[c], count: got)))
        }
        return out
    }

    private func run(_ input: [UnsafePointer<Float>], silent: Bool, frameCount n: Int,
                     output: [UnsafeMutablePointer<Float>]) -> Int {
        let span = 2 * TruePeakFIR.half
        let half = TruePeakFIR.half
        let inCount = input.count
        let outCount = output.count
        var written = 0
        for i in 0..<n {
            let now = t
            var count = 0
            for c in 0..<channelCount {
                let x: Float = silent ? 0 : input[min(c, inCount - 1)][i] * preGain
                ring[c * cap + (now & mask)] = x
                if abs(x) > threshold { count += 1 }
            }
            loud -= flags[(now - span) & 15]
            flags[now & 15] = count
            loud += count

            // True peak of the interval j...j+1, j = now - half.
            var pj: Float = 0
            if loud > 0 {
                for c in 0..<channelCount {
                    let p = TruePeakFIR.intervalPeak(ring + c * cap, mask: mask, newest: now, coeffs)
                    if p > pj { pj = p }
                }
            }
            // Frame j touches the intervals before and after it.
            let pk = max(prevPeak, pj)
            prevPeak = pj
            let required: Float = pk > target ? target / pk : 1

            // Sliding minimum of the required gain over the look-ahead window.
            let j = now - half
            while dqSize > 0 && dqVal[(dqHead + dqSize - 1) & dqMask] >= required { dqSize -= 1 }
            dqIdx[(dqHead + dqSize) & dqMask] = j
            dqVal[(dqHead + dqSize) & dqMask] = required
            dqSize += 1
            while dqIdx[dqHead] <= j - window {
                dqHead = (dqHead + 1) & dqMask
                dqSize -= 1
            }
            let minimum = dqVal[dqHead]

            // Instant attack (already smoothed by the box filter), exponential release toward 1.
            let released = 1 - (1 - envPrev) * releaseCoef
            let env = min(minimum, released)
            envPrev = env

            // Box filter over the window gives the gain for frame j - window + 1 = now - latency.
            boxSum += Double(env) - Double(box[boxPos])
            box[boxPos] = env
            boxPos += 1
            if boxPos == window { boxPos = 0 }

            if now >= latency {
                let gain = min(1, Float(boxSum / Double(window)))
                if gain < minimumGain { minimumGain = gain }
                let o = now - latency
                for c in 0..<channelCount {
                    var y = ring[c * cap + (o & mask)] * gain
                    if y > ceiling { y = ceiling } else if y < -ceiling { y = -ceiling }
                    let dst = output[min(c, outCount - 1)]
                    dst[written] = y
                }
                written += 1
            }
            t = now + 1
        }
        return written
    }
}
