import Foundation

/// Sizing rules for the resizable bottom editor (piano roll / takes), in points. Pure logic.
enum EditorSizing {
    /// The small default height.
    static let defaultHeight: Double = 236
    static let minHeight: Double = 180
    /// The editor never takes more than this part of the screen area it shares with the tracks.
    static let maxFraction: Double = 0.6
    /// Room always left for the tracks.
    static let minTracksHeight: Double = 160
    static let dragBarHeight: Double = 28
    /// How much one VoiceOver adjustment changes the height.
    static let step: Double = 40

    /// The allowed heights when the tracks screen is `available` points tall and `fixed` points go to bars that
    /// never resize (tools bar, chord pad, keyboard). The drag bar is accounted for here.
    static func limits(available: Double, fixed: Double) -> ClosedRange<Double> {
        let room = available - max(0, fixed) - dragBarHeight - minTracksHeight
        let upper = min(available * maxFraction, room)
        guard upper.isFinite else { return minHeight...minHeight }
        return minHeight...max(minHeight, upper)
    }

    static func clamp(_ height: Double, _ limits: ClosedRange<Double>) -> Double {
        let h = height.isFinite ? height : defaultHeight
        return min(max(h, limits.lowerBound), limits.upperBound)
    }

    /// Double-tap: a small editor grows to half the screen; anything taller goes back to the small default.
    static func toggled(current: Double, available: Double, limits: ClosedRange<Double>) -> Double {
        let small = clamp(defaultHeight, limits)
        let half = clamp(available * 0.5, limits)
        if abs(half - small) < 1 { return small }
        return current < (small + half) / 2 ? half : small
    }

    /// One VoiceOver step up or down.
    static func adjusted(_ current: Double, increment: Bool, limits: ClosedRange<Double>) -> Double {
        clamp(current + (increment ? step : -step), limits)
    }
}
