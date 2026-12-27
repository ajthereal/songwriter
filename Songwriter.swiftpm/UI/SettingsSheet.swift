import SwiftUI
import AVFoundation
import Combine

struct SettingsSheet: View {
    @ObservedObject var session: ProjectSession
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) var dismiss
    @State var showMeasure = false
    /// Changes when the audio route changes, so the latency row shows the value for the new setup.
    @State var routeTick = 0
    /// Channels the current audio input offers (an interface may have several).
    @State var inputCount = AudioSessionManager.shared.inputChannelCount

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Settings") { dismiss() }
            Form {
                Picker("Appearance", selection: $settings.theme) {
                    ForEach(ThemeMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)

                latencyRows

                Picker("Count-in", selection: $settings.countInBars) {
                    Text("Off").tag(0)
                    Text("1 bar").tag(1)
                    Text("2 bars").tag(2)
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("Metronome volume").font(Theme.ui(16))
                    Slider(value: $settings.metronomeVolume, in: 0...1)
                }
                Picker("Default snap", selection: $settings.defaultSnap) {
                    ForEach(SnapMode.allCases) { m in Text(m.label).tag(m) }
                }
                .pickerStyle(.segmented)
                Toggle("Software monitoring (hear the input through the app)", isOn: $settings.softwareMonitoring)
                Text("Leave this off when recording with speakers. Direct monitoring on your interface has no delay. Use headphones if you turn it on.")
                    .font(Theme.serifItalic(13)).foregroundColor(Theme.ink2)

                Section("MIDI and audio devices") {
                    Text(session.midiSourceCount > 0
                         ? "\(session.midiSourceCount) MIDI source\(session.midiSourceCount == 1 ? "" : "s") connected."
                         : "No MIDI keyboard found. Plug it in with USB-C, or tap Bluetooth MIDI to pair it.")
                        .font(Theme.ui(15))
                    BluetoothMIDIButton()
                    Text("Audio output: \(AudioSessionManager.shared.outputName). Input: \(AudioSessionManager.shared.inputName).")
                        .font(Theme.ui(15))
                    if inputCount > 1 {
                        Picker("Record input", selection: $settings.inputChannel) {
                            ForEach(0..<inputCount, id: \.self) { i in Text("Input \(i + 1)").tag(i) }
                        }
                    }
                }
                Section("Sounds and fonts") {
                    Text("Sounds: GeneralUser GS by S. Christian Collins. Fonts: Spectral, Barlow and Barlow Condensed (SIL Open Font License). Licence files are bundled with the app.")
                        .font(Theme.ui(14)).foregroundColor(Theme.ink2)
                }
            }
            .scrollContentBackground(.hidden)
        }
        .background(Theme.paper)
        .sheet(isPresented: $showMeasure) {
            MeasureLatencySheet(session: session).environmentObject(settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification).receive(on: RunLoop.main)) { _ in
            routeTick += 1
            inputCount = AudioSessionManager.shared.inputChannelCount
        }
        .onAppear {
            inputCount = AudioSessionManager.shared.inputChannelCount
            // Keep the picker valid when an interface with fewer inputs is connected now.
            if inputCount > 1 && settings.inputChannel >= inputCount { settings.inputChannel = 0 }
        }
    }

    private var latencyRows: some View {
        let sys = AudioSessionManager.shared
        let _ = routeTick
        let route = sys.routeSignature
        let choice = sys.latencyChoice(overrideMs: settings.latencyOverrideMs)
        let ms = choice.seconds * 1000
        let saved = settings.routeLatency[route]
        return Group {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Latency: \(LatencyAnalysis.format(ms)) ms").font(Theme.uiMedium(16)).monospacedDigit()
                Text(sourceLabel(choice.source, routeName: saved?.routeName ?? sys.routeDescription))
                    .font(Theme.ui(15)).foregroundColor(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Stepper("Adjust latency", onIncrement: { adjust(to: ms + 1) }, onDecrement: { adjust(to: ms - 1) })
                    .labelsHidden()
            }
            HStack(spacing: 10) {
                TextActionButton(title: "Measure latency", systemName: "waveform", prominent: true) { showMeasure = true }
                if choice.source != .reported {
                    TextActionButton(title: "Reset to iOS value") { settings.resetLatency(route: route) }
                }
            }
            Text("Recorded audio is moved earlier by this amount so it lines up with the music. Measure once for each mic and headphone setup; each setup keeps its own value. If vocals still sound late, increase it.")
                .font(Theme.serifItalic(13)).foregroundColor(Theme.ink2)
        }
    }

    private func sourceLabel(_ source: AudioSessionManager.LatencySource, routeName: String) -> String {
        switch source {
        case .measured: return "(measured for \(routeName))"
        case .setByHand: return "(set by hand for \(routeName))"
        case .setByHandAllSetups: return "(set by hand)"
        case .reported: return "(reported by iOS)"
        }
    }

    /// The steppers store a hand-set value for the current setup.
    private func adjust(to ms: Double) {
        let sys = AudioSessionManager.shared
        settings.setLatency(ms: ms, measured: false, route: sys.routeSignature, routeName: sys.routeDescription)
    }
}

/// The round-trip latency test: plays clicks, listens for them and offers the measured value.
struct MeasureLatencySheet: View {
    @ObservedObject var session: ProjectSession
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) var dismiss
    @StateObject private var test = LatencyTest()
    @State private var mode: LatencyTestMode = .speakerToMic
    /// A problem found before the test could start (recording, microphone access).
    @State private var message = ""
    /// Whether the sheet is still on screen, read by callbacks that arrive after it closed.
    @State private var life = SheetLife()

    /// A reference, so callbacks see the value of now rather than of when they were made.
    final class SheetLife {
        var open = true
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Measure latency") {
                test.cancel()
                dismiss()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Songwriter plays 8 clicks and listens for them through your mic. The delay it hears is how far recordings get shifted so they sit exactly on the beat.")
                        .font(Theme.serifItalic(15)).foregroundColor(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) {
                        ForEach(LatencyTestMode.allCases) { m in modeCard(m) }
                    }
                    Text(mode.guidance)
                        .font(Theme.ui(15)).foregroundColor(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if AudioSessionManager.shared.isBluetoothOutput {
                        Label {
                            Text("The sound is going to Bluetooth. Bluetooth adds a delay that changes from moment to moment, so the result may be unreliable. Wired headphones or your interface give a steady result.")
                                .font(Theme.ui(15))
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                        }
                        .foregroundColor(Theme.muteOn)
                    }
                    phaseView
                    if !message.isEmpty {
                        Text(message)
                            .font(Theme.ui(15)).foregroundColor(Theme.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }
        }
        .background(Theme.paper)
        .interactiveDismissDisabled(test.isRunning)
        .onDisappear {
            life.open = false
            test.cancel()
            // A running test gives the audio back when it ends (onEnded); otherwise give it back now.
            // resumeAudio does nothing when the audio is not suspended, so it never runs twice.
            if !test.isRunning { session.resumeAudio() }
        }
    }

    private func modeCard(_ m: LatencyTestMode) -> some View {
        let selected = m == mode
        return Button {
            mode = m
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(m.title).font(Theme.uiSemibold(16)).foregroundColor(Theme.ink)
                Text(m.subtitle).font(Theme.ui(14)).foregroundColor(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Theme.armed : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Theme.red : Theme.line, lineWidth: selected ? 2 : 1.2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(test.isRunning)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var phaseView: some View {
        switch test.phase {
        case .idle:
            startButton(title: "Start the 10-second test")
        case .preparing, .running:
            VStack(alignment: .leading, spacing: 10) {
                Text("Listening for the clicks. Keep the room quiet.")
                    .font(Theme.uiMedium(16)).foregroundColor(Theme.ink)
                ProgressView(value: test.progress).tint(Theme.red)
                HStack(spacing: 8) {
                    Text("Input").font(Theme.ui(14)).foregroundColor(Theme.ink2)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.line)
                            Capsule().fill(Theme.red)
                                .frame(width: geo.size.width * CGFloat(min(1, max(0, test.level))))
                        }
                    }
                    .frame(height: 6)
                }
                TextActionButton(title: "Cancel") { test.cancel() }
            }
        case .finished(let m):
            resultCard(m)
        case .failed(let text):
            VStack(alignment: .leading, spacing: 10) {
                Text(text)
                    .font(Theme.ui(15)).foregroundColor(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
                startButton(title: "Test again")
            }
        }
    }

    private func startButton(title: String) -> some View {
        Button {
            start()
        } label: {
            Text(title)
                .font(Theme.uiSemibold(18))
                .foregroundColor(Theme.onAccent)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.red))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    @ViewBuilder
    private func resultCard(_ m: LatencyMeasurement) -> some View {
        let r = m.result
        VStack(alignment: .leading, spacing: 10) {
            if r.isUsable, let med = r.medianMs {
                Text("\(LatencyAnalysis.format(med)) ms")
                    .font(Theme.condensedBold(56)).foregroundColor(Theme.ink).monospacedDigit()
                Text(heardLine(r)).font(Theme.uiMedium(16)).foregroundColor(Theme.ink)
                ClickBars(delays: r.delaysMs).frame(height: 44)
                Text("iOS reported \(LatencyAnalysis.format(m.reportedMs)) ms for this setup. New recordings will move \(LatencyAnalysis.format(med)) ms earlier.")
                    .font(Theme.ui(15)).foregroundColor(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    TextActionButton(title: "Use \(LatencyAnalysis.format(med)) ms", prominent: true) { use(m, ms: med) }
                    TextActionButton(title: "Test again") { start() }
                }
            } else {
                Text("This result can't be used").font(Theme.serifMediumItalic(20)).foregroundColor(Theme.ink)
                Text(r.failure?.message(interfaceLoop: m.mode == .interfaceLoop) ?? "No clicks were heard. Test again.")
                    .font(Theme.ui(15)).foregroundColor(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
                if r.heard > 0 {
                    ClickBars(delays: r.delaysMs).frame(height: 44)
                }
                Text("\(r.heard) of \(r.total) clicks heard.").font(Theme.ui(15)).foregroundColor(Theme.ink2)
                startButton(title: "Test again")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
    }

    private func heardLine(_ r: LatencyAnalysis.Result) -> String {
        let spread = r.spreadMs ?? 0
        let steadiness = spread <= 1.0 ? "steady" : "spread \(LatencyAnalysis.format(spread)) ms"
        return "\(r.heard) of \(r.total) clicks heard, \(steadiness)"
    }

    private func start() {
        message = ""
        if session.isRecording {
            message = "Stop recording first, then measure latency."
            return
        }
        switch AudioSessionManager.shared.micState {
        case .denied:
            message = "Microphone access is off. Open Settings, then Privacy & Security, then Microphone, and switch on Songwriter. Then test again."
        case .undetermined:
            AudioSessionManager.shared.requestMic { granted in
                if granted {
                    begin()
                } else {
                    message = "The test needs the microphone. Allow microphone access, then test again."
                }
            }
        case .granted:
            begin()
        }
    }

    private func begin() {
        if session.isRecording {
            message = "Stop recording first, then measure latency."
            return
        }
        // The test uses its own audio engine: the song stops and the app's engine lets go of the microphone
        // first. When the test ends (finished, failed or cancelled) the app's engine starts again and the armed
        // input is reconnected.
        let s = session
        let life = self.life
        let test = self.test
        let mode = self.mode
        test.onEnded = { s.resumeAudio() }
        s.suspendAudio {
            // The sheet closed (or the audio came back) while the engine was stopping: don't start the test.
            guard life.open, s.audioSuspended, !test.isRunning else {
                if !test.isRunning { s.resumeAudio() }
                return
            }
            test.start(mode: mode)
        }
    }

    private func use(_ m: LatencyMeasurement, ms: Double) {
        settings.setLatency(ms: ms, measured: true, route: m.routeSignature, routeName: m.routeName)
        dismiss()
    }
}

/// One small bar per click: taller means heard later. A missed click shows as a short grey stub.
struct ClickBars: View {
    var delays: [Double?]

    var body: some View {
        let heard = delays.compactMap { $0 }
        let lo = (heard.min() ?? 0) - 0.5
        let hi = (heard.max() ?? 0) + 0.5
        return HStack(alignment: .bottom, spacing: 6) {
            ForEach(Array(delays.enumerated()), id: \.offset) { item in
                if let d = item.element {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Theme.red)
                        .frame(width: 14, height: 12 + 32 * CGFloat((d - lo) / max(0.001, hi - lo)))
                } else {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Theme.line)
                        .frame(width: 14, height: 6)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(heard.count) of \(delays.count) clicks heard")
    }
}
