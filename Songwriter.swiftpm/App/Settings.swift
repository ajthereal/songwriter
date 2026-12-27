import SwiftUI

enum ThemeMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum SnapMode: String, CaseIterable, Identifiable {
    case bar
    case beat
    case eighth
    case off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .bar: return "Bar"
        case .beat: return "Beat"
        case .eighth: return "1/8"
        case .off: return "Off"
        }
    }
    /// Grid size in beats (nil when snapping is off).
    func grid(beatsPerBar: Double) -> Double? {
        switch self {
        case .bar: return beatsPerBar
        case .beat: return 1.0
        case .eighth: return 0.5
        case .off: return nil
        }
    }
    func snap(_ value: Double, beatsPerBar: Double) -> Double {
        Snap.nearest(value, grid: grid(beatsPerBar: beatsPerBar))
    }
}

/// A latency remembered for one audio setup (input and output devices), see `AudioSessionManager.routeSignature`.
struct RouteLatency: Codable, Equatable {
    /// Milliseconds that recordings on this setup are moved earlier.
    var ms: Double
    /// True when it came from the round-trip test, false when it was adjusted by hand.
    var measured: Bool
    /// Readable name of the setup, for example "iPad Microphone and Headphones".
    var routeName: String
    var date: Date
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let defaults = UserDefaults.standard

    @Published var theme: ThemeMode { didSet { defaults.set(theme.rawValue, forKey: "theme") } }
    /// Older single latency set by hand for every audio setup (kept from earlier versions).
    /// It is used only for a setup that has no latency of its own in `routeLatency`.
    /// nil means "use the value reported by the audio system".
    @Published var latencyOverrideMs: Double? {
        didSet {
            if let v = latencyOverrideMs { defaults.set(v, forKey: "latencyOverrideMs") } else { defaults.removeObject(forKey: "latencyOverrideMs") }
        }
    }
    /// Latency per audio setup, keyed by `AudioSessionManager.routeSignature`. Wins over `latencyOverrideMs`.
    @Published var routeLatency: [String: RouteLatency] {
        didSet {
            if let data = try? JSONEncoder().encode(routeLatency) { defaults.set(data, forKey: "routeLatency") }
        }
    }
    @Published var countInBars: Int { didSet { defaults.set(countInBars, forKey: "countInBars") } }
    @Published var metronomeVolume: Double { didSet { defaults.set(metronomeVolume, forKey: "metronomeVolume") } }
    @Published var defaultSnap: SnapMode { didSet { defaults.set(defaultSnap.rawValue, forKey: "defaultSnap") } }
    @Published var softwareMonitoring: Bool { didSet { defaults.set(softwareMonitoring, forKey: "softwareMonitoring") } }
    @Published var clickOn: Bool { didSet { defaults.set(clickOn, forKey: "clickOn") } }
    /// Input channel recorded from a multi-input interface, 0-based (0 = input 1). Clamped to what the input has.
    @Published var inputChannel: Int { didSet { defaults.set(inputChannel, forKey: "inputChannel") } }

    var bluetoothWarningShown: Bool {
        get { defaults.bool(forKey: "bluetoothWarningShown") }
        set { defaults.set(newValue, forKey: "bluetoothWarningShown") }
    }

    init() {
        theme = ThemeMode(rawValue: defaults.string(forKey: "theme") ?? "") ?? .system
        if defaults.object(forKey: "latencyOverrideMs") != nil {
            latencyOverrideMs = defaults.double(forKey: "latencyOverrideMs")
        } else {
            latencyOverrideMs = nil
        }
        if let data = defaults.data(forKey: "routeLatency"),
           let saved = try? JSONDecoder().decode([String: RouteLatency].self, from: data) {
            routeLatency = saved
        } else {
            routeLatency = [:]
        }
        countInBars = defaults.object(forKey: "countInBars") != nil ? defaults.integer(forKey: "countInBars") : 1
        metronomeVolume = defaults.object(forKey: "metronomeVolume") != nil ? defaults.double(forKey: "metronomeVolume") : 0.6
        defaultSnap = SnapMode(rawValue: defaults.string(forKey: "defaultSnap") ?? "") ?? .beat
        softwareMonitoring = defaults.bool(forKey: "softwareMonitoring")
        clickOn = defaults.object(forKey: "clickOn") != nil ? defaults.bool(forKey: "clickOn") : true
        inputChannel = max(0, defaults.integer(forKey: "inputChannel"))
    }

    /// Remembers a latency for one audio setup (0...500 ms, one decimal).
    func setLatency(ms: Double, measured: Bool, route: String, routeName: String) {
        let v = (min(500, max(0, ms)) * 10).rounded() / 10
        routeLatency[route] = RouteLatency(ms: v, measured: measured, routeName: routeName, date: Date())
    }

    /// Goes back to the latency iOS reports for this setup. The older all-setups value is cleared too,
    /// otherwise it would still apply here.
    func resetLatency(route: String) {
        routeLatency[route] = nil
        latencyOverrideMs = nil
    }
}
