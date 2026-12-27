import Foundation

/// One part of a comp: a beat range inside an audio region (relative to the region start) that plays from one take.
struct CompSegment: Codable, Equatable {
    /// Beats relative to the region start.
    var start: Double
    /// Beats relative to the region start (exclusive).
    var end: Double
    var takeID: UUID

    enum CodingKeys: String, CodingKey {
        case start, end, takeID
    }

    init(start: Double, end: Double, takeID: UUID) {
        self.start = start
        self.end = end
        self.takeID = takeID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.value(.start, or: 0.0)
        end = try c.value(.end, or: 0.0)
        takeID = try c.decode(UUID.self, forKey: .takeID)
    }

    var length: Double { end - start }
}

/// A comp part resolved to its take, for playback.
struct CompPiece: Equatable {
    /// Beats relative to the region start.
    var start: Double
    var end: Double
    var take: Take
}

/// One part of a flattened comp: copy `duration` seconds from `fileName` at `fileStart` to `outStart` in the new file.
/// `fileStart` can be negative (the take starts later than the region): that part is silence.
struct FlattenPiece: Equatable {
    var fileName: String
    var fileStart: Double
    var outStart: Double
    var duration: Double
}

/// Plays one take (or the comp) of one audio region with its track soloed. Changes nothing in the song.
struct Audition: Equatable {
    var trackID: UUID
    var regionID: UUID
    /// The take to hear on its own, or nil for the comp.
    var takeID: UUID?
}

extension Region {
    static let compEpsilon = 1e-6
    /// Comp parts shorter than this (in beats) are given to their neighbour.
    static let minCompPart = 0.001

    func takeIndex(id: UUID) -> Int? { takes.firstIndex { $0.id == id } }

    /// The id of the take that plays wherever the comp has no part (and everywhere when there is no comp).
    var activeTakeID: UUID? { activeTakeValue?.id }

    /// True when different parts of the region play from different takes.
    var hasComp: Bool { kind == .audio && !comp.isEmpty }

    /// What plays, as ordered parts that cover the whole region (0 to `lengthBeats`). Gaps in the stored comp
    /// play the active take; parts pointing at a missing take are ignored. Neighbouring parts from the same take
    /// are merged. Empty for MIDI regions and audio regions without a usable active take.
    func segments() -> [CompSegment] {
        let eps = Region.compEpsilon
        guard kind == .audio, let fallback = activeTakeID, lengthBeats > eps else { return [] }
        let len = lengthBeats
        let known = Set(takes.map { $0.id })
        let parts = comp.compactMap { s -> CompSegment? in
            guard known.contains(s.takeID), s.start.isFinite, s.end.isFinite else { return nil }
            let a = max(0, s.start)
            let b = min(len, s.end)
            return b - a > eps ? CompSegment(start: a, end: b, takeID: s.takeID) : nil
        }.sorted { $0.start < $1.start }
        var out: [CompSegment] = []
        var cursor = 0.0
        for p in parts {
            var a = max(p.start, cursor)
            if p.end <= a + eps { continue }
            if a > cursor + eps {
                out.append(CompSegment(start: cursor, end: a, takeID: fallback))
            } else {
                a = cursor
            }
            out.append(CompSegment(start: a, end: p.end, takeID: p.takeID))
            cursor = p.end
        }
        if cursor < len - eps {
            out.append(CompSegment(start: cursor, end: len, takeID: fallback))
        } else if !out.isEmpty {
            out[out.count - 1].end = len
        }
        return Region.tidyComp(out)
    }

    /// Merges neighbouring parts from the same take and gives slivers to the part before them (or after, for the first).
    static func tidyComp(_ parts: [CompSegment]) -> [CompSegment] {
        var list = parts
        // Slivers first, so their neighbours can merge afterwards.
        var i = 0
        while i < list.count && list.count > 1 {
            if list[i].length < minCompPart {
                if i > 0 {
                    list[i - 1].end = list[i].end
                } else {
                    list[1].start = list[0].start
                }
                list.remove(at: i)
            } else {
                i += 1
            }
        }
        var out: [CompSegment] = []
        for s in list {
            if let last = out.last, last.takeID == s.takeID, s.start <= last.end + compEpsilon {
                out[out.count - 1].end = max(last.end, s.end)
            } else {
                out.append(s)
            }
        }
        return out
    }

    /// Stores the comp as a full cover of the region, or clears it when one take plays throughout
    /// (that take becomes the active take), so a comp that is really one take is saved the old way.
    mutating func normalizeComp() {
        guard kind == .audio else {
            comp = []
            return
        }
        if comp.isEmpty { return }
        let full = segments()
        if full.count <= 1 {
            if let only = full.first, let i = takeIndex(id: only.takeID) { activeTake = i }
            comp = []
        } else {
            comp = full
        }
    }

    /// The swipe: the given beat range (relative to the region start) plays from `takeID`. Neighbouring parts are
    /// split or shortened, and parts from the same take merge.
    mutating func assign(range: ClosedRange<Double>, to takeID: UUID) {
        let eps = Region.compEpsilon
        guard kind == .audio, takeIndex(id: takeID) != nil else { return }
        let a = max(0, range.lowerBound)
        let b = min(lengthBeats, range.upperBound)
        guard b - a > eps else { return }
        var out: [CompSegment] = []
        for s in segments() {
            if s.end <= a + eps || s.start >= b - eps {
                out.append(s)
                continue
            }
            if s.start < a - eps { out.append(CompSegment(start: s.start, end: a, takeID: s.takeID)) }
            if s.end > b + eps { out.append(CompSegment(start: b, end: s.end, takeID: s.takeID)) }
        }
        out.append(CompSegment(start: a, end: b, takeID: takeID))
        out.sort { $0.start < $1.start }
        comp = out
        normalizeComp()
    }

    /// Plays one take throughout: clears the comp and makes that take active.
    mutating func useWholeTake(_ takeID: UUID) {
        guard let i = takeIndex(id: takeID) else { return }
        activeTake = i
        comp = []
    }

    /// Deletes a take (never the last one). Its parts of the comp fall back to the active take; when the active
    /// take itself is deleted, the next take (or the previous one, for the last) becomes active.
    @discardableResult
    mutating func deleteTake(id: UUID) -> Bool {
        guard kind == .audio, takes.count > 1, let idx = takeIndex(id: id) else { return false }
        let full = comp.isEmpty ? [] : segments()
        takes.remove(at: idx)
        if activeTake > idx {
            activeTake -= 1
        } else if activeTake == idx {
            activeTake = min(idx, takes.count - 1)
        }
        activeTake = max(0, min(activeTake, takes.count - 1))
        guard let fallback = activeTakeID else {
            comp = []
            return true
        }
        if !full.isEmpty {
            comp = full.map { s in s.takeID == id ? CompSegment(start: s.start, end: s.end, takeID: fallback) : s }
            normalizeComp()
        }
        return true
    }

    /// The comp parts inside [from, to) of the region, re-based so `from` becomes beat 0. An empty comp stays empty.
    func compSlice(from: Double, to: Double) -> [CompSegment] {
        guard kind == .audio, !comp.isEmpty else { return [] }
        return segments().compactMap { s in
            let a = max(s.start, from)
            let b = min(s.end, to)
            return b - a > Region.compEpsilon ? CompSegment(start: a - from, end: b - from, takeID: s.takeID) : nil
        }
    }

    /// Scales comp positions (used when a tempo change rescales an audio region's length in beats).
    mutating func scaleComp(by factor: Double) {
        guard factor.isFinite, factor > 0, !comp.isEmpty else { return }
        comp = comp.map { CompSegment(start: $0.start * factor, end: $0.end * factor, takeID: $0.takeID) }
    }

    /// The parts that play, each with its take.
    func playbackPieces() -> [CompPiece] {
        segments().compactMap { s in
            guard let t = takes.first(where: { $0.id == s.takeID }) else { return nil }
            return CompPiece(start: s.start, end: s.end, take: t)
        }
    }

    /// Seconds into a take's file for a beat inside the region (beats relative to the region start).
    func fileSeconds(take: Take, atRegionBeat rel: Double, secondsPerBeat spb: Double) -> Double {
        take.offset + audioOffset + rel * spb
    }

    /// What to copy where when the comp is rendered into one new file that starts at the region start.
    func flattenPlan(secondsPerBeat spb: Double) -> [FlattenPiece] {
        playbackPieces().map { p in
            FlattenPiece(fileName: p.take.fileName,
                         fileStart: fileSeconds(take: p.take, atRegionBeat: p.start, secondsPerBeat: spb),
                         outStart: p.start * spb,
                         duration: (p.end - p.start) * spb)
        }
    }

    /// "Comp 1", "Comp 2", ... skipping names already used by takes.
    func nextCompTakeName() -> String {
        let used = Set(takes.map { $0.name })
        var n = 1
        while used.contains("Comp \(n)") && n < 1000 { n += 1 }
        return "Comp \(n)"
    }

    /// A take for a flattened comp file (`fileSeconds` long) whose sample 0 lines up with the region start.
    func flattenedTake(fileName: String, fileSeconds: Double) -> Take {
        // offset + audioOffset is the file second at the region start, so the offset cancels the region's offset.
        // Like a recorded take, `duration` counts the seconds after `offset` (trimming uses duration - audioOffset).
        let offset = -audioOffset
        return Take(name: nextCompTakeName(), fileName: fileName, offset: offset, duration: max(0, fileSeconds - offset))
    }

    /// Adds the flattened take and makes it the only thing that plays. The old takes are kept.
    mutating func applyFlattened(_ take: Take) {
        takes.append(take)
        activeTake = takes.count - 1
        comp = []
    }
}

extension Song {
    /// A copy that plays only the auditioned track (soloed, every other track muted), with the auditioned
    /// region playing the chosen take throughout, or its comp when `takeID` is nil.
    func auditionCopy(_ a: Audition) -> Song {
        var s = self
        for ti in s.tracks.indices {
            let target = s.tracks[ti].id == a.trackID
            s.tracks[ti].solo = target
            s.tracks[ti].muted = !target
            if target, let take = a.takeID,
               let ri = s.tracks[ti].regions.firstIndex(where: { $0.id == a.regionID }) {
                s.tracks[ti].regions[ri].useWholeTake(take)
            }
        }
        return s
    }

    /// Where an audition starts (one bar before the region) and stops (the region end), in beats.
    func auditionRange(trackID: UUID, regionID: UUID) -> (from: Double, to: Double)? {
        guard let r = region(trackID: trackID, regionID: regionID), r.kind == .audio else { return nil }
        return (max(0, r.startBeat - beatsPerBar), r.endBeat)
    }
}
