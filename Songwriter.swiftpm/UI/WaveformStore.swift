import SwiftUI
import AVFoundation

/// Computes and caches waveform peaks (one value per 10 ms) for recorded takes, off the main thread.
final class WaveformStore: ObservableObject {
    static let shared = WaveformStore()
    static let bucketSeconds: Double = 0.01

    @Published var version = 0
    private var cache: [String: [Float]] = [:]
    private var loading = Set<String>()
    /// Files that could not be read, with when it was tried; they are tried again after `retryDelay`
    /// (a take may still be being written, or the file may come back after an import).
    private var failedAt: [String: Date] = [:]
    /// Failed reads per file; after a few, retries happen only when a view asks again (next appearance).
    private var failures: [String: Int] = [:]
    private var retryScheduled = Set<String>()
    private static let retryDelay: TimeInterval = 4
    private static let automaticRetries = 3
    private let queue = DispatchQueue(label: "com.ajthereal.songwriter.waveforms", qos: .utility)

    func peaks(dir: URL, fileName: String) -> [Float]? {
        let key = dir.path + "/" + fileName
        if let p = cache[key] { return p }
        if loading.contains(key) { return nil }
        if let t = failedAt[key] {
            let wait = WaveformStore.retryDelay - Date().timeIntervalSince(t)
            if wait > 0 {
                // Ask views to look again once the wait is over (a few times only, so a file that is
                // really gone does not keep the app busy).
                if (failures[key] ?? 0) <= WaveformStore.automaticRetries && !retryScheduled.contains(key) {
                    retryScheduled.insert(key)
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.05) { [weak self] in
                        guard let self = self else { return }
                        self.retryScheduled.remove(key)
                        guard self.failedAt[key] != nil, !self.loading.contains(key) else { return }
                        self.version += 1
                    }
                }
                return nil
            }
        }
        loading.insert(key)
        let url = dir.appendingPathComponent(fileName)
        queue.async {
            var result: [Float] = []
            var failed = false
            do {
                let file = try AVAudioFile(forReading: url)
                let sr = file.processingFormat.sampleRate
                let bucket = max(1, Int(sr * WaveformStore.bucketSeconds))
                let chunk = 16384
                guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk)) else { throw AppMessage("buffer") }
                var current: Float = 0
                var inBucket = 0
                while file.framePosition < file.length {
                    try file.read(into: buf, frameCount: AVAudioFrameCount(chunk))
                    let n = Int(buf.frameLength)
                    if n == 0 { break }
                    guard let ch = buf.floatChannelData else { break }
                    for i in 0..<n {
                        current = max(current, abs(ch[0][i]))
                        inBucket += 1
                        if inBucket >= bucket {
                            result.append(current)
                            current = 0
                            inBucket = 0
                        }
                    }
                }
                if inBucket > 0 { result.append(current) }
            } catch {
                // A missing file is reported when playing; the region shows no waveform until a retry works.
                failed = true
            }
            DispatchQueue.main.async {
                self.loading.remove(key)
                if failed || result.isEmpty {
                    self.failedAt[key] = Date()
                    self.failures[key, default: 0] += 1
                } else {
                    self.failedAt[key] = nil
                    self.failures[key] = nil
                    self.cache[key] = result
                }
                self.version += 1
            }
        }
        return nil
    }
}
