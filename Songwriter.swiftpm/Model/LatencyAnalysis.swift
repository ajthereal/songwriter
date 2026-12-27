import Foundation

/// The maths of the round-trip latency test, with no audio APIs so it can be unit-tested.
///
/// Input: the recorded input as one contiguous run of samples (sample 0 is the first sample the input
/// delivered), its sample rate, and the sample index at which each click was scheduled to play,
/// expressed on the same clock (see `LatencyTest` for how the two are put on one clock).
/// Output: the delay from each scheduled click to the moment it was heard, and whether the result is
/// steady enough to use.
enum LatencyAnalysis {
    struct Options: Equatable {
        /// The detection threshold never goes below this (0...1 full scale).
        var minThreshold: Float = 0.02
        /// The threshold is at least this many times the noise floor (RMS).
        var noiseFactor: Float = 8
        /// The result is rejected when the heard delays differ by more than this.
        var maxSpreadMs: Double = 5
        /// The result is rejected when fewer clicks than this were heard.
        var minHeard: Int = 6
        /// How far before its scheduled time a click is searched for (seconds).
        var searchBefore: Double = 0.02
        /// How far after its scheduled time a click is searched for (seconds).
        var searchAfter: Double = 0.6
        /// Length of the noise-floor window that ends just before the first click (seconds).
        var noiseSeconds: Double = 0.3
        /// Gap left between the end of the noise window and the first click (seconds).
        var noiseGap: Double = 0.03

        /// Mic held near a speaker: rooms are noisy and speakers ring, so allow more spread.
        static let speakerToMic = Options()
        /// A cable from the output to the input: the signal is clean and should be very steady.
        static let interfaceLoop = Options(minThreshold: 0.01, maxSpreadMs: 2)
    }

    enum Failure: Equatable {
        /// Nothing at all came in (all samples zero).
        case noInput
        /// There is not enough recorded audio before the first click to measure the noise floor.
        case noQuietLead
        /// The noise before the clicks is too loud to pick the clicks out.
        case tooNoisy
        case tooFewHeard(heard: Int, total: Int)
        case unsteady(spreadMs: Double)
        /// The clicks seemed to arrive before they were played.
        case impossible

        /// Plain English explanation shown to the user.
        func message(interfaceLoop: Bool) -> String {
            switch self {
            case .noInput:
                return "No sound came in from the input. Check that the microphone is allowed and not muted, then test again."
            case .noQuietLead:
                return "The test started before the input was ready. Test again."
            case .tooNoisy:
                return "It is too noisy to pick out the clicks. Find a quieter spot (or turn the input gain down a little), then test again."
            case .tooFewHeard(let heard, let total):
                if interfaceLoop {
                    return "Not enough clicks were heard (\(heard) of \(total)). Check that the cable goes from the output to input 1, turn the output and input gain up, then test again."
                }
                return "Not enough clicks were heard (\(heard) of \(total)). Move the mic closer to the speaker or turn the volume up, then test again."
            case .unsteady(let spread):
                return "The clicks came back at uneven times (they differ by \(LatencyAnalysis.format(spread)) ms). Echo, noise or Bluetooth can cause this. Keep the room quiet and test again."
            case .impossible:
                return "The timing looks wrong: the clicks seemed to arrive before they were played. Test again."
            }
        }
    }

    struct Result: Equatable {
        /// Delay of each click in milliseconds, in the order played; nil when that click was not heard.
        var delaysMs: [Double?]
        var noiseRMS: Float
        var threshold: Float
        var medianMs: Double?
        /// Largest minus smallest heard delay.
        var spreadMs: Double?
        var failure: Failure?

        var heard: Int { delaysMs.compactMap { $0 }.count }
        var total: Int { delaysMs.count }
        var isUsable: Bool { failure == nil && medianMs != nil }
    }

    /// Finds each click's onset after its scheduled sample index and measures the delays.
    static func measure(samples: [Float], sampleRate: Double, clickFrames: [Int],
                        options: Options = .speakerToMic) -> Result {
        let total = clickFrames.count
        var result = Result(delaysMs: Array(repeating: nil, count: total), noiseRMS: 0, threshold: 0,
                            medianMs: nil, spreadMs: nil, failure: nil)
        guard sampleRate > 0, total > 0, let firstClick = clickFrames.min() else {
            result.failure = .tooFewHeard(heard: 0, total: total)
            return result
        }

        var overallPeak: Float = 0
        for v in samples {
            let a = abs(v)
            if a > overallPeak { overallPeak = a }
        }
        if samples.isEmpty || overallPeak < 1e-6 {
            result.failure = .noInput
            return result
        }

        // Noise floor: a quiet stretch just before the first click.
        let noiseEnd = min(samples.count, firstClick - Int(options.noiseGap * sampleRate))
        let noiseStart = max(0, noiseEnd - Int(options.noiseSeconds * sampleRate))
        guard noiseEnd - noiseStart >= max(1, Int(0.05 * sampleRate)) else {
            result.failure = .noQuietLead
            return result
        }
        var sumSquares: Double = 0
        var noisePeak: Float = 0
        for i in noiseStart..<noiseEnd {
            let v = samples[i]
            sumSquares += Double(v) * Double(v)
            noisePeak = max(noisePeak, abs(v))
        }
        let rms = Float((sumSquares / Double(noiseEnd - noiseStart)).squareRoot())
        let threshold = max(options.minThreshold, rms * options.noiseFactor, noisePeak * 1.5)
        result.noiseRMS = rms
        result.threshold = threshold
        if threshold > 0.5 {
            result.failure = .tooNoisy
            return result
        }

        // Each click: the first sample at or above the threshold inside its search window, then a short
        // walk back (at most 1 ms) to where that same edge rises out of the noise.
        let riseLevel = max(rms * 3, threshold * 0.25)
        let before = Int(options.searchBefore * sampleRate)
        let after = Int(options.searchAfter * sampleRate)
        let walkBack = max(1, Int(0.001 * sampleRate))
        var delays: [Double?] = []
        delays.reserveCapacity(total)
        for f in clickFrames {
            let lo = max(0, f - before)
            let hi = min(samples.count, f + after)
            var onset: Int? = nil
            if lo < hi {
                for i in lo..<hi where abs(samples[i]) >= threshold {
                    onset = i
                    break
                }
            }
            guard var o = onset else {
                delays.append(nil)
                continue
            }
            let limit = max(lo, o - walkBack)
            while o > limit && abs(samples[o - 1]) >= riseLevel { o -= 1 }
            delays.append(Double(o - f) / sampleRate * 1000.0)
        }
        result.delaysMs = delays

        let heard = delays.compactMap { $0 }
        if heard.isEmpty {
            result.failure = .tooFewHeard(heard: 0, total: total)
            return result
        }
        let med = median(heard)
        let spread = (heard.max() ?? 0) - (heard.min() ?? 0)
        result.medianMs = med
        result.spreadMs = spread
        if heard.count < min(options.minHeard, total) {
            result.failure = .tooFewHeard(heard: heard.count, total: total)
        } else if spread > options.maxSpreadMs {
            result.failure = .unsteady(spreadMs: spread)
        } else if med < 0 {
            result.failure = .impossible
        }
        return result
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    /// One decimal place, for messages ("23.4").
    static func format(_ ms: Double) -> String {
        String(format: "%.1f", ms)
    }
}
