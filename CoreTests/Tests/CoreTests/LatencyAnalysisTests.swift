import Foundation
import XCTest
@testable import Core

/// Tests for the round-trip latency test maths.
final class LatencyAnalysisTests: XCTestCase {
    private let rate = 48000.0

    /// Deterministic noise in -amp...amp.
    private struct Noise {
        var state: UInt64 = 0x2545F4914F6CDD1D
        mutating func next(_ amp: Float) -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float(Double(state >> 11) / Double(1 << 53))   // 0..<1
            return (unit * 2 - 1) * amp
        }
    }

    /// 8 clicks one second apart, the first at 0.8 s; each heard `delays[k]` frames late (nil = not heard).
    private func make(delays: [Int?], noise: Float = 0.002, clickAmp: Float = 0.3,
                      length: Double = 9.0) -> (samples: [Float], clicks: [Int]) {
        var gen = Noise()
        var s = [Float](repeating: 0, count: Int(length * rate))
        for i in 0..<s.count { s[i] = gen.next(noise) }
        var clicks: [Int] = []
        for (k, d) in delays.enumerated() {
            let f = Int(0.8 * rate) + k * Int(rate)
            clicks.append(f)
            guard let d = d else { continue }
            let onset = f + d
            // 3 ms 2 kHz burst starting at its peak, decaying.
            let n = Int(0.003 * rate)
            for j in 0..<n where onset + j < s.count {
                let env = Float(exp(-Double(j) / Double(n) * 4))
                s[onset + j] += clickAmp * env * Float(cos(2 * Double.pi * 2000 * Double(j) / rate))
            }
        }
        return (s, clicks)
    }

    func testSteadyClicksGiveTheExactDelay() {
        let frames = 1123   // 23.396 ms at 48 kHz
        let (s, c) = make(delays: Array(repeating: frames, count: 8))
        let r = LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c)
        XCTAssertNil(r.failure)
        XCTAssertTrue(r.isUsable)
        XCTAssertEqual(r.heard, 8)
        XCTAssertEqual(r.medianMs ?? -1, Double(frames) / rate * 1000, accuracy: 0.05)
        XCTAssertEqual(r.spreadMs ?? -1, 0, accuracy: 0.001)
    }

    func testSmallJitterIsStillUsableAndUsesTheMedian() {
        let d: [Int?] = [960, 1008, 984, 960, 1104, 984, 1008, 984]   // 20...23 ms
        let (s, c) = make(delays: d)
        let r = LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c)
        XCTAssertNil(r.failure)
        XCTAssertEqual(r.medianMs ?? -1, 20.5, accuracy: 0.05)   // median of the sorted delays
        XCTAssertEqual(r.spreadMs ?? -1, 3.0, accuracy: 0.05)
    }

    func testTooFewHeardIsRejected() {
        let d: [Int?] = [1000, nil, 1000, nil, 1000, nil, 1000, 1000]
        let (s, c) = make(delays: d)
        let r = LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c)
        XCTAssertEqual(r.heard, 5)
        XCTAssertEqual(r.failure, .tooFewHeard(heard: 5, total: 8))
        XCTAssertFalse(r.isUsable)
        XCTAssertTrue(r.failure?.message(interfaceLoop: false).contains("Not enough clicks were heard") ?? false)
    }

    func testSixOfEightIsEnough() {
        let d: [Int?] = [1000, nil, 1000, 1000, 1000, nil, 1000, 1000]
        let (s, c) = make(delays: d)
        let r = LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c)
        XCTAssertNil(r.failure)
        XCTAssertNil(r.delaysMs[1])
        XCTAssertEqual(r.heard, 6)
    }

    func testUnsteadyIsRejected() {
        let d: [Int?] = [1000, 1000, 1000, 1000, 1000, 1000, 1000, 1000 + 480]   // one 10 ms late
        let (s, c) = make(delays: d)
        let r = LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c)
        guard case .unsteady(let spread)? = r.failure else { return XCTFail("expected unsteady, got \(String(describing: r.failure))") }
        XCTAssertEqual(spread, 10, accuracy: 0.01)
    }

    func testInterfaceLoopIsStricter() {
        let d: [Int?] = [1000, 1000, 1000, 1000, 1000, 1000, 1000, 1000 + 144]   // 3 ms spread
        let (s, c) = make(delays: d)
        XCTAssertNil(LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c, options: .speakerToMic).failure)
        let loop = LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c, options: .interfaceLoop)
        guard case .unsteady(let spread)? = loop.failure else { return XCTFail("expected unsteady, got \(String(describing: loop.failure))") }
        XCTAssertEqual(spread, 3, accuracy: 0.01)
    }

    func testSilenceIsNoInput() {
        let s = [Float](repeating: 0, count: Int(9 * rate))
        let clicks = (0..<8).map { Int(0.8 * rate) + $0 * Int(rate) }
        XCTAssertEqual(LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: clicks).failure, .noInput)
    }

    func testLoudNoiseIsTooNoisy() {
        let (s, c) = make(delays: Array(repeating: 1000, count: 8), noise: 0.5)
        XCTAssertEqual(LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c).failure, .tooNoisy)
    }

    func testFirstClickTooEarlyHasNoQuietLead() {
        let (s, _) = make(delays: Array(repeating: 1000, count: 8))
        let clicks = (0..<8).map { 100 + $0 * Int(rate) }
        XCTAssertEqual(LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: clicks).failure, .noQuietLead)
    }

    func testQuietClicksBelowTheFloorAreNotHeard() {
        let (s, c) = make(delays: Array(repeating: 1000, count: 8), clickAmp: 0.01)
        let r = LatencyAnalysis.measure(samples: s, sampleRate: rate, clickFrames: c)
        XCTAssertEqual(r.failure, .tooFewHeard(heard: 0, total: 8))
    }

    func testMedian() {
        XCTAssertEqual(LatencyAnalysis.median([3, 1, 2]), 2)
        XCTAssertEqual(LatencyAnalysis.median([4, 1, 3, 2]), 2.5)
        XCTAssertEqual(LatencyAnalysis.median([]), 0)
    }
}
