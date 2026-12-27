import Foundation

struct ChordSpan: Equatable {
    var start: Double
    var end: Double
    var chord: Chord
}

// MARK: - Timing

extension Song {
    var beatsPerBar: Double { timeSignature.beatsPerBar }
    var secondsPerBeat: Double { 60.0 / max(tempo, 1) }

    func beatsToSeconds(_ beats: Double) -> Double { beats * secondsPerBeat }
    func secondsToBeats(_ seconds: Double) -> Double { seconds / secondsPerBeat }
    func barStartBeat(_ bar: Int) -> Double { Double(bar) * beatsPerBar }

    /// 0-based bar index containing a beat.
    func barIndex(atBeat beat: Double) -> Int {
        Int(floor(beat / beatsPerBar + 1e-9))
    }

    var sectionsEndBar: Int { sections.map { $0.startBar + $0.lengthBars }.max() ?? 0 }

    var contentEndBeat: Double {
        var end = 0.0
        for t in tracks {
            for r in t.regions { end = max(end, r.endBeat) }
        }
        if let lastChord = chords.map({ $0.startBeat }).max() { end = max(end, lastChord + 0.001) }
        return end
    }

    var totalBars: Int {
        let contentBars = Int(ceil(contentEndBeat / beatsPerBar - 1e-9))
        return max(sectionsEndBar, contentBars, 1)
    }

    var lengthBeats: Double { Double(totalBars) * beatsPerBar }

    func sectionIndex(atBeat beat: Double) -> Int? {
        let bar = barIndex(atBeat: beat)
        return sections.firstIndex { bar >= $0.startBar && bar < $0.startBar + $0.lengthBars }
    }

    func section(withID id: UUID) -> SongSection? { sections.first { $0.id == id } }

    func sectionBeatRange(_ s: SongSection) -> ClosedRange<Double> {
        barStartBeat(s.startBar)...barStartBeat(s.startBar + s.lengthBars)
    }

    /// The beat range used when cycle is on.
    var cycleBeatRange: ClosedRange<Double> {
        let a = max(0, min(cycle.startBar, cycle.endBar - 1))
        let b = max(a + 1, cycle.endBar)
        return barStartBeat(a)...barStartBeat(b)
    }

    func formattedPosition(beat: Double) -> (bar: Int, beat: Int) {
        let bpb = beatsPerBar
        let bar = Int(floor(beat / bpb + 1e-9))
        let inBar = beat - Double(bar) * bpb
        let interval = timeSignature.isCompound ? 1.5 : 1.0
        let b = Int(floor(inBar / interval + 1e-9)) + 1
        return (bar + 1, b)
    }
}

// MARK: - Chords

extension Song {
    func chordSpans() -> [ChordSpan] {
        let sorted = chords.sorted { $0.startBeat < $1.startBeat }
        var out: [ChordSpan] = []
        let total = lengthBeats
        for (i, e) in sorted.enumerated() {
            let end = i + 1 < sorted.count ? sorted[i + 1].startBeat : total
            if end > e.startBeat + 1e-9 && e.startBeat < total - 1e-9 {
                out.append(ChordSpan(start: e.startBeat, end: end, chord: e.chord))
            }
        }
        return out
    }

    func chord(atBeat beat: Double) -> Chord? {
        var found: Chord? = nil
        for e in chords.sorted(by: { $0.startBeat < $1.startBeat }) {
            if e.startBeat <= beat + 1e-9 { found = e.chord } else { break }
        }
        return found
    }

    /// Sets (or clears when nil) the chord that starts exactly at `beat`.
    mutating func setChord(_ chord: Chord?, atBeat beat: Double) {
        chords.removeAll { abs($0.startBeat - beat) < 1e-6 }
        if let c = chord { chords.append(ChordEvent(startBeat: beat, chord: c)) }
        chords.sort { $0.startBeat < $1.startBeat }
    }

    func chordEvent(atBeat beat: Double) -> ChordEvent? {
        chords.first { abs($0.startBeat - beat) < 1e-6 }
    }
}

// MARK: - Sections

extension Song {
    private func offsetRange(_ s: SongSection, _ bpb: Double) -> (Double, Double) {
        (Double(s.startBar) * bpb, Double(s.startBar + s.lengthBars) * bpb)
    }

    /// Recomputes `startBar` so sections are contiguous from bar 0.
    static func normalized(_ sections: [SongSection]) -> [SongSection] {
        var out = sections
        var bar = 0
        for i in out.indices {
            out[i].startBar = bar
            bar += out[i].lengthBars
        }
        return out
    }

    /// Replaces the section list and moves chords and regions along with the section each one starts in.
    /// Chords that land past the end of their (shortened) section are dropped; regions keep their length.
    /// To remove bars, cut the region content first (see `cutRegions(from:to:)`), as delete and resize do.
    mutating func replaceSections(_ newSectionsRaw: [SongSection]) {
        let bpb = beatsPerBar
        let old = sections
        let new = Song.normalized(newSectionsRaw)
        let oldEnd = Double(old.map { $0.startBar + $0.lengthBars }.max() ?? 0) * bpb
        let newEnd = Double(new.map { $0.startBar + $0.lengthBars }.max() ?? 0) * bpb

        /// Returns the new start and the end of the destination section, or nil when the item is dropped.
        func map(_ s: Double) -> (start: Double, limit: Double)? {
            for o in old {
                let (a, b) = offsetRange(o, bpb)
                if s >= a - 1e-9 && s < b - 1e-9 {
                    guard let n = new.first(where: { $0.id == o.id }) else { return nil }
                    let (na, nb) = offsetRange(n, bpb)
                    let t = s - a + na
                    if t < nb - 1e-9 { return (t, nb) }
                    return nil
                }
            }
            if s >= oldEnd - 1e-9 { return (s + (newEnd - oldEnd), Double.greatestFiniteMagnitude) }
            return (s, Double.greatestFiniteMagnitude)
        }

        var newChords: [ChordEvent] = []
        for c in chords {
            if let m = map(c.startBeat) {
                var e = c
                e.startBeat = m.start
                newChords.append(e)
            }
        }
        chords = newChords.sorted { $0.startBeat < $1.startBeat }

        for ti in tracks.indices {
            var regions: [Region] = []
            for r in tracks[ti].regions {
                guard let m = map(r.startBeat) else { continue }
                var nr = r
                nr.startBeat = max(0, m.start)
                if nr.lengthBeats > 1e-6 && nr.startBeat.isFinite { regions.append(nr) }
            }
            tracks[ti].regions = regions.sorted { $0.startBeat < $1.startBeat }
        }
        sections = new
        let total = totalBars
        cycle.endBar = min(max(cycle.endBar, 1), max(total, 1))
        cycle.startBar = min(cycle.startBar, cycle.endBar - 1)
        if cycle.startBar < 0 { cycle.startBar = 0 }
    }

    static func clipped(_ region: Region, toLength length: Double) -> Region {
        var r = region
        let len = max(0, length)
        r.lengthBeats = len
        r.notes = r.notes.compactMap { n in
            if n.start >= len - 1e-9 { return nil }
            var m = n
            m.length = min(n.length, len - n.start)
            return m
        }
        r.pedal = r.pedal.filter { $0.beat < len }
        return r
    }

    @discardableResult
    mutating func addSection(name: String, letter: String, bars: Int, at index: Int? = nil) -> UUID {
        let s = SongSection(name: name, letter: letter, lengthBars: max(1, min(bars, 64)))
        var list = sections
        let i = min(max(index ?? list.count, 0), list.count)
        list.insert(s, at: i)
        replaceSections(list)
        return s.id
    }

    /// Removes the region content in an absolute beat range on every track (regions are split at the edges).
    /// Nothing moves; use before a relayout that closes the gap.
    mutating func cutRegions(from: Double, to: Double) {
        guard to - from > 1e-6 else { return }
        for t in tracks { clearRange(trackID: t.id, from: from, to: to) }
    }

    /// Deletes a section with its chords. Region content inside the section is removed; parts of regions that
    /// stick out of it are kept, and everything after the section moves up to close the gap.
    mutating func deleteSection(id: UUID) {
        guard sections.count > 1, let s = section(withID: id) else { return }
        cutRegions(from: barStartBeat(s.startBar), to: barStartBeat(s.endBar))
        replaceSections(sections.filter { $0.id != id })
    }

    mutating func renameSection(id: UUID, name: String, letter: String? = nil) {
        guard let i = sections.firstIndex(where: { $0.id == id }) else { return }
        sections[i].name = name
        if let l = letter { sections[i].letter = l }
    }

    /// Changes a section's length. Shortening removes its last bars (chords and region content in them);
    /// regions elsewhere, including parts that continue past the section, keep their length and move with the song.
    mutating func resizeSection(id: UUID, bars: Int) {
        guard let i = sections.firstIndex(where: { $0.id == id }) else { return }
        let old = sections[i]
        let newBars = max(1, min(bars, 64))
        if newBars == old.lengthBars { return }
        if newBars < old.lengthBars {
            cutRegions(from: barStartBeat(old.startBar + newBars), to: barStartBeat(old.endBar))
        }
        var list = sections
        list[i].lengthBars = newBars
        replaceSections(list)
    }

    /// Moves the section at `from` so it ends up at index `to` (index in the resulting array).
    mutating func moveSection(from: Int, to: Int) {
        guard sections.indices.contains(from) else { return }
        var list = sections
        let s = list.remove(at: from)
        let dest = min(max(to, 0), list.count)
        list.insert(s, at: dest)
        replaceSections(list)
    }

    /// Inserts a copy of the section (with its chords and regions) right after the original.
    @discardableResult
    mutating func duplicateSection(id: UUID) -> UUID? {
        guard let i = sections.firstIndex(where: { $0.id == id }) else { return nil }
        let bpb = beatsPerBar
        let original = sections[i]
        var copy = original
        copy.id = UUID()
        copy.name = Song.nextSectionName(original.name, existing: sections.map { $0.name })
        var list = sections
        list.insert(copy, at: i + 1)
        replaceSections(list)

        // After the relayout the original keeps its range and the copy's range is empty; fill it.
        guard let o = section(withID: original.id), let c = section(withID: copy.id) else { return nil }
        let oStart = Double(o.startBar) * bpb
        let oEnd = Double(o.endBar) * bpb
        let shift = Double(c.startBar - o.startBar) * bpb
        var addedChords: [ChordEvent] = []
        for e in chords where e.startBeat >= oStart - 1e-9 && e.startBeat < oEnd - 1e-9 {
            addedChords.append(ChordEvent(startBeat: e.startBeat + shift, chord: e.chord))
        }
        chords.append(contentsOf: addedChords)
        chords.sort { $0.startBeat < $1.startBeat }
        for ti in tracks.indices {
            var extra: [Region] = []
            var copiedFrom: [(copy: UUID, original: UUID)] = []
            for r in tracks[ti].regions where r.startBeat >= oStart - 1e-9 && r.startBeat < oEnd - 1e-9 {
                var nr = r.copyWithNewIDs()
                nr.startBeat += shift
                extra.append(nr)
                if r.kind == .audio && r.endBeat > oEnd + 1e-6 { copiedFrom.append((copy: nr.id, original: r.id)) }
            }
            tracks[ti].regions.append(contentsOf: extra)
            tracks[ti].regions.sort { $0.startBeat < $1.startBeat }
            // An audio region that ran past the original section would now play over its own copy: the copy wins.
            let trackID = tracks[ti].id
            for pair in copiedFrom {
                resolveAudioOverlaps(trackID: trackID, keeping: pair.copy, only: [pair.original])
            }
        }
        return copy.id
    }

    /// "Verse" -> "Verse 2", "Verse 2" -> "Verse 3", skipping names already used.
    static func nextSectionName(_ name: String, existing: [String]) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        var base = trimmed
        var n = 1
        if let space = trimmed.lastIndex(of: " ") {
            let tail = String(trimmed[trimmed.index(after: space)...])
            let head = String(trimmed[..<space]).trimmingCharacters(in: .whitespaces)
            if let k = Int(tail), k >= 0, !head.isEmpty {
                base = head
                n = k
            }
        }
        if base.isEmpty { base = "Section" }
        let used = Set(existing.map { $0.trimmingCharacters(in: .whitespaces) })
        var candidate = "\(base) \(n + 1)"
        var guardCount = 0
        while used.contains(candidate) && guardCount < 1000 {
            n += 1
            guardCount += 1
            candidate = "\(base) \(n + 1)"
        }
        return candidate
    }
}

// MARK: - Time signature

extension Song {
    /// Changes the time signature and rescales positions so every bar stays at the same bar number.
    /// MIDI content is rescaled with its bars. Audio regions keep their length in beats, because a beat is
    /// always a quarter note at the song tempo, so the recording keeps its real-time length and is not cut.
    mutating func setTimeSignature(_ new: TimeSignature) {
        let oldBPB = beatsPerBar
        let newBPB = new.beatsPerBar
        guard abs(oldBPB - newBPB) > 1e-9 else {
            timeSignature = new
            return
        }
        let f = newBPB / oldBPB
        for i in chords.indices { chords[i].startBeat *= f }
        for ti in tracks.indices {
            for ri in tracks[ti].regions.indices {
                tracks[ti].regions[ri].startBeat *= f
                if tracks[ti].regions[ri].kind == .audio { continue }
                tracks[ti].regions[ri].lengthBeats *= f
                for ni in tracks[ti].regions[ri].notes.indices {
                    tracks[ti].regions[ri].notes[ni].start *= f
                    tracks[ti].regions[ri].notes[ni].length *= f
                }
                for pi in tracks[ti].regions[ri].pedal.indices {
                    tracks[ti].regions[ri].pedal[pi].beat *= f
                }
            }
        }
        timeSignature = new
    }

    /// Changes the tempo (clamped to 40...240). Everything stays at the same bar and beat. Audio regions keep
    /// their real-time length (there is no time-stretch), so their length in beats is rescaled.
    /// Call this instead of assigning `tempo` directly.
    mutating func setTempo(_ newTempo: Double) {
        guard newTempo.isFinite else { return }
        let target = min(max(newTempo, 40), 240)
        let oldSPB = secondsPerBeat
        tempo = target
        let newSPB = secondsPerBeat
        guard abs(oldSPB - newSPB) > 1e-12, newSPB > 0 else { return }
        let f = oldSPB / newSPB
        for ti in tracks.indices {
            for ri in tracks[ti].regions.indices where tracks[ti].regions[ri].kind == .audio {
                tracks[ti].regions[ri].lengthBeats *= f
                // Comp parts are in beats too: they keep their real-time position in the recording.
                tracks[ti].regions[ri].scaleComp(by: f)
            }
        }
    }
}

// MARK: - Regions

extension Song {
    func trackIndex(_ id: UUID) -> Int? { tracks.firstIndex { $0.id == id } }

    func region(trackID: UUID, regionID: UUID) -> Region? {
        guard let ti = trackIndex(trackID) else { return nil }
        return tracks[ti].regions.first { $0.id == regionID }
    }

    /// Splits a region at an absolute beat. Returns the id of the right-hand region.
    @discardableResult
    mutating func splitRegion(trackID: UUID, regionID: UUID, atBeat beat: Double) -> UUID? {
        guard let ti = trackIndex(trackID), let ri = tracks[ti].regions.firstIndex(where: { $0.id == regionID }) else { return nil }
        let r = tracks[ti].regions[ri]
        let local = beat - r.startBeat
        guard local > 0.01, local < r.lengthBeats - 0.01 else { return nil }

        var left = r
        var right = r.copyWithNewIDs()
        left.lengthBeats = local
        right.startBeat = beat
        right.lengthBeats = r.lengthBeats - local
        right.name = r.name

        if r.kind == .midi {
            var leftNotes: [Note] = []
            var rightNotes: [Note] = []
            for n in r.notes {
                if n.start >= local - 1e-9 {
                    var m = n
                    m.id = UUID()
                    m.start = n.start - local
                    rightNotes.append(m)
                } else {
                    var l = n
                    if n.start + n.length > local + 1e-9 {
                        l.length = local - n.start
                        let rest = n.start + n.length - local
                        if rest >= 0.1 {
                            rightNotes.append(Note(pitch: n.pitch, start: 0, length: rest, velocity: n.velocity))
                        }
                    }
                    leftNotes.append(l)
                }
            }
            left.notes = leftNotes
            right.notes = rightNotes.sorted { $0.start < $1.start }
            left.pedal = r.pedal.filter { $0.beat < local }
            var rightPedal = r.pedal.filter { $0.beat >= local }.map { PedalEvent(beat: $0.beat - local, down: $0.down) }
            if Region.pedalIsDown(r.pedal, before: local) && !rightPedal.contains(where: { abs($0.beat) < 1e-9 }) {
                rightPedal.insert(PedalEvent(beat: 0, down: true), at: 0)
            }
            right.pedal = rightPedal
        } else {
            right.audioOffset = r.audioOffset + local * secondsPerBeat
            // Each half keeps its part of the comp, re-based to its own start.
            left.comp = r.compSlice(from: 0, to: local)
            left.normalizeComp()
            right.comp = r.compSlice(from: local, to: r.lengthBeats)
            right.normalizeComp()
        }
        tracks[ti].regions[ri] = left
        tracks[ti].regions.insert(right, at: ri + 1)
        return right.id
    }

    /// Places a copy right after the original. Returns the new id.
    @discardableResult
    mutating func duplicateRegion(trackID: UUID, regionID: UUID) -> UUID? {
        guard let ti = trackIndex(trackID), let r = tracks[ti].regions.first(where: { $0.id == regionID }) else { return nil }
        var copy = r.copyWithNewIDs()
        copy.startBeat = r.endBeat
        if r.kind == .audio { copy.audioOffset = r.audioOffset }
        tracks[ti].regions.append(copy)
        tracks[ti].regions.sort { $0.startBeat < $1.startBeat }
        if r.kind == .audio { resolveAudioOverlaps(trackID: trackID, keeping: copy.id) }
        return copy.id
    }

    /// Repeats the region so it plays `times` times in total (times >= 1).
    mutating func loopRegion(trackID: UUID, regionID: UUID, times: Int) {
        guard let ti = trackIndex(trackID), let r = tracks[ti].regions.first(where: { $0.id == regionID }), times > 1 else { return }
        for k in 1..<min(times, 64) {
            var copy = r.copyWithNewIDs()
            copy.startBeat = r.startBeat + Double(k) * r.lengthBeats
            tracks[ti].regions.append(copy)
            if r.kind == .audio { resolveAudioOverlaps(trackID: trackID, keeping: copy.id) }
        }
        tracks[ti].regions.sort { $0.startBeat < $1.startBeat }
    }

    /// On an audio track only one region can sound at a time: the given region wins and the parts of other
    /// audio regions under it are removed (they are trimmed or split around it, like placing a region in Logic).
    /// Call after a region was moved, duplicated or looped. MIDI regions are left alone (they may overlap).
    /// - Parameter only: when given, only these regions are trimmed.
    mutating func resolveAudioOverlaps(trackID: UUID, keeping regionID: UUID, only: Set<UUID>? = nil) {
        guard let ti = trackIndex(trackID),
              let w = tracks[ti].regions.first(where: { $0.id == regionID }), w.kind == .audio else { return }
        let a = w.startBeat
        let b = w.endBeat
        let spb = secondsPerBeat
        let eps = 1e-6
        var out: [Region] = []
        for r in tracks[ti].regions {
            if r.id == w.id || r.kind != .audio || r.endBeat <= a + eps || r.startBeat >= b - eps
                || !(only?.contains(r.id) ?? true) {
                out.append(r)
                continue
            }
            let hasLeft = r.startBeat < a - eps
            if hasLeft {
                var left = r
                left.lengthBeats = a - r.startBeat
                left.comp = r.compSlice(from: 0, to: a - r.startBeat)
                left.normalizeComp()
                out.append(left)
            }
            if r.endBeat > b + eps {
                var right = hasLeft ? r.copyWithNewIDs() : r
                right.startBeat = b
                right.lengthBeats = r.endBeat - b
                right.audioOffset = r.audioOffset + (b - r.startBeat) * spb
                right.comp = r.compSlice(from: b - r.startBeat, to: r.lengthBeats)
                right.normalizeComp()
                out.append(right)
            }
        }
        tracks[ti].regions = out.sorted { $0.startBeat < $1.startBeat }
    }

    /// Makes room on a track: regions are split at the range edges and anything inside the range is removed.
    mutating func clearRange(trackID: UUID, from: Double, to: Double) {
        guard let ti = trackIndex(trackID), to - from > 1e-6 else { return }
        for r in tracks[ti].regions {
            if r.startBeat < from - 1e-6 && r.endBeat > from + 1e-6 {
                splitRegion(trackID: trackID, regionID: r.id, atBeat: from)
            }
        }
        for r in tracks[ti].regions {
            if r.startBeat < to - 1e-6 && r.endBeat > to + 1e-6 {
                splitRegion(trackID: trackID, regionID: r.id, atBeat: to)
            }
        }
        tracks[ti].regions.removeAll { $0.startBeat >= from - 1e-6 && $0.endBeat <= to + 1e-6 }
    }

    mutating func deleteRegion(trackID: UUID, regionID: UUID) {
        guard let ti = trackIndex(trackID) else { return }
        tracks[ti].regions.removeAll { $0.id == regionID }
    }
}

// MARK: - Quantize

enum Quantizer {
    /// Grid in beats for the given label.
    static func grid(quarter: Bool = false, eighth: Bool = false, sixteenth: Bool = false, tripletEighth: Bool = false) -> Double {
        if quarter { return 1.0 }
        if eighth { return 0.5 }
        if sixteenth { return 0.25 }
        if tripletEighth { return 1.0 / 3.0 }
        return 0.25
    }

    /// Snaps note starts to the nearest grid line. Note ends are kept unless that would make a note too short.
    static func quantize(_ notes: [Note], grid: Double) -> [Note] {
        guard grid > 0.0001 else { return notes }
        return notes.map { n in
            var m = n
            let end = n.start + n.length
            m.start = max(0, (n.start / grid).rounded() * grid)
            m.length = max(grid / 2, end - m.start)
            return m
        }
    }
}


// MARK: - Region trimming

extension Region {
    /// Whether the sustain pedal is held at `beat`, judging by the events strictly before it
    /// (the latest one wins; for equal beats the later event in the list wins).
    static func pedalIsDown(_ events: [PedalEvent], before beat: Double) -> Bool {
        var down = false
        var latest = -Double.greatestFiniteMagnitude
        for p in events where p.beat < beat {
            if p.beat >= latest {
                latest = p.beat
                down = p.down
            }
        }
        return down
    }

    /// Moves the start edge by `delta` beats (positive shortens). Notes keep their absolute positions.
    mutating func trimStart(by delta: Double, secondsPerBeat: Double, minLength: Double = 0.25) {
        var d = delta
        if lengthBeats - d < minLength { d = lengthBeats - minLength }
        if startBeat + d < 0 { d = -startBeat }
        if abs(d) < 1e-9 { return }
        if kind == .audio {
            let newOffset = audioOffset + d * secondsPerBeat
            let base = activeTakeValue?.offset ?? 0
            if base + newOffset < 0 {
                d = -(base + audioOffset) / secondsPerBeat
            }
            audioOffset += d * secondsPerBeat
        }
        // The comp keeps its place in the recording: parts move by -d and are clipped to the new length.
        let slicedComp: [CompSegment]? = hasComp ? compSlice(from: d, to: lengthBeats) : nil
        startBeat += d
        lengthBeats -= d
        if let c = slicedComp {
            comp = c
            normalizeComp()
        }
        if kind == .midi {
            var out: [Note] = []
            for n in notes {
                var m = n
                m.start -= d
                if m.start + m.length <= 1e-9 { continue }
                if m.start < 0 {
                    m.length += m.start
                    m.start = 0
                }
                out.append(m)
            }
            notes = out
            let wasDown = d > 0 && Region.pedalIsDown(pedal, before: d)
            var kept: [PedalEvent] = pedal.compactMap { p in
                let b = p.beat - d
                return b >= 0 ? PedalEvent(beat: b, down: p.down) : nil
            }
            if wasDown && !kept.contains(where: { abs($0.beat) < 1e-9 }) {
                kept.insert(PedalEvent(beat: 0, down: true), at: 0)
            }
            pedal = kept
        }
    }

    /// Sets the region length (the end edge), clipping notes.
    mutating func trimEnd(toLength newLength: Double, minLength: Double = 0.25) {
        let len = max(minLength, newLength)
        if kind == .midi && len < lengthBeats {
            self = Song.clipped(self, toLength: len)
        } else {
            if hasComp && len < lengthBeats { comp = compSlice(from: 0, to: len) }
            lengthBeats = len
            normalizeComp()
        }
    }
}
