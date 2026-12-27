import Foundation
import CoreMIDI
import AVFoundation

/// Receives MIDI 1.0 channel voice messages from every connected source (USB-C and Bluetooth keyboards).
final class MIDIInput {
    static let shared = MIDIInput()

    /// Note, velocity, host time in seconds (0 when the source gave no time stamp). Called on the CoreMIDI thread.
    var onNoteOn: ((Int, Int, Double) -> Void)? {
        get { lock.sync { handlers.noteOn } }
        set { lock.sync { handlers.noteOn = newValue } }
    }
    /// Note, host time in seconds (0 = unknown). Called on the CoreMIDI thread.
    var onNoteOff: ((Int, Double) -> Void)? {
        get { lock.sync { handlers.noteOff } }
        set { lock.sync { handlers.noteOff = newValue } }
    }
    /// Pedal down, host time in seconds (0 = unknown). Called on the CoreMIDI thread.
    var onSustain: ((Bool, Double) -> Void)? {
        get { lock.sync { handlers.sustain } }
        set { lock.sync { handlers.sustain = newValue } }
    }
    /// Called on the main thread when the number of connected sources changes.
    var onSourcesChanged: ((Int) -> Void)?

    /// Set on the main thread, read on the CoreMIDI thread: always accessed under `lock`.
    private struct Handlers {
        var noteOn: ((Int, Int, Double) -> Void)?
        var noteOff: ((Int, Double) -> Void)?
        var sustain: ((Bool, Double) -> Void)?
    }
    private var handlers = Handlers()

    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var started = false
    private let scanQueue = DispatchQueue(label: "songwriter.midi.scan")
    private var connectedSources: [Int32: MIDIEndpointRef] = [:]   // only touched on scanQueue
    private let lock = NSLock()
    private var count_ = 0
    var sourceCount: Int { lock.lock(); defer { lock.unlock() }; return count_ }

    func start() {
        guard !started else { return }
        let status = MIDIClientCreateWithBlock("Songwriter" as CFString, &client) { [weak self] notification in
            if notification.pointee.messageID == .msgSetupChanged {
                self?.rescan()
            }
        }
        guard status == noErr else {
            ErrorCenter.post("MIDI is not available (error \(status)). You can still use the on-screen keyboard.")
            return
        }
        let portStatus = MIDIInputPortCreateWithProtocol(client, "Songwriter In" as CFString, ._1_0, &port) { [weak self] eventList, _ in
            self?.handle(eventList)
        }
        guard portStatus == noErr else {
            ErrorCenter.post("Could not open the MIDI input (error \(portStatus)). You can still use the on-screen keyboard.")
            return
        }
        started = true
        rescan()
    }

    /// Connects newly appeared sources and disconnects ones that vanished. Runs on a private serial queue.
    func rescan() {
        scanQueue.async { [weak self] in self?.performRescan() }
    }

    private func performRescan() {
        guard port != 0 else { return }
        var present: [Int32: MIDIEndpointRef] = [:]
        let count = MIDIGetNumberOfSources()
        for i in 0..<count {
            let src = MIDIGetSource(i)
            if src == 0 { continue }
            var uid: Int32 = 0
            if MIDIObjectGetIntegerProperty(src, kMIDIPropertyUniqueID, &uid) != noErr { continue }
            present[uid] = src
        }
        for (uid, src) in connectedSources where present[uid] == nil {
            MIDIPortDisconnectSource(port, src)
            connectedSources[uid] = nil
        }
        for (uid, src) in present where connectedSources[uid] == nil {
            if MIDIPortConnectSource(port, src, nil) == noErr { connectedSources[uid] = src }
        }
        let connected = connectedSources.count
        lock.lock(); count_ = connected; lock.unlock()
        DispatchQueue.main.async { self.onSourcesChanged?(connected) }
    }

    private func handle(_ listPtr: UnsafePointer<MIDIEventList>) {
        let h: Handlers = lock.sync { handlers }
        for packetPtr in listPtr.unsafeSequence() {
            let packet = packetPtr.pointee
            let count = Int(packet.wordCount)
            let stamp = packet.timeStamp
            let host: Double = stamp == 0 ? 0 : AVAudioTime.seconds(forHostTime: stamp)
            withUnsafeBytes(of: packet.words) { raw in
                let words = raw.bindMemory(to: UInt32.self)
                var i = 0
                while i < count && i < words.count {
                    process(words[i], host: host, h)
                    i += 1
                }
            }
        }
    }

    private func process(_ word: UInt32, host: Double, _ h: Handlers) {
        let messageType = (word >> 28) & 0xF
        guard messageType == 0x2 else { return }       // MIDI 1.0 channel voice
        let status = Int((word >> 16) & 0xF0)
        let data1 = Int((word >> 8) & 0x7F)
        let data2 = Int(word & 0x7F)
        switch status {
        case 0x90:
            if data2 > 0 { h.noteOn?(data1, data2, host) } else { h.noteOff?(data1, host) }
        case 0x80:
            h.noteOff?(data1, host)
        case 0xB0:
            if data1 == 64 { h.sustain?(data2 >= 64, host) }
        default:
            break
        }
    }
}
