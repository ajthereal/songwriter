import Foundation

/// Pure snapping maths for the timeline and editors. Grids are in beats (quarter notes).
enum Snap {
    /// Rounds `beat` to the nearest grid line. A nil, zero or negative grid returns the value unchanged.
    static func nearest(_ beat: Double, grid: Double?) -> Double {
        guard let g = grid, g > 1e-9, beat.isFinite else { return beat }
        return (beat / g).rounded() * g
    }

    /// The grid line at or before `beat`.
    static func down(_ beat: Double, grid: Double?) -> Double {
        guard let g = grid, g > 1e-9, beat.isFinite else { return beat }
        return floor(beat / g + 1e-9) * g
    }

    /// The grid line at or after `beat`.
    static func up(_ beat: Double, grid: Double?) -> Double {
        guard let g = grid, g > 1e-9, beat.isFinite else { return beat }
        return ceil(beat / g - 1e-9) * g
    }

    /// Snaps a region start: nearest grid line, never before bar 1.
    static func position(_ beat: Double, grid: Double?) -> Double {
        max(0, nearest(beat, grid: grid))
    }

    /// Snaps a moving edge so the resulting length stays at least `minLength` (and at least one grid step when snapping).
    static func end(_ beat: Double, start: Double, grid: Double?, minLength: Double = 0.25) -> Double {
        let snapped = nearest(beat, grid: grid)
        var minLen = minLength
        if let g = grid, g > 1e-9 { minLen = max(minLength, g) }
        return max(start + minLen, snapped)
    }
}
