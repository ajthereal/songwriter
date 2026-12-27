import XCTest
@testable import Core

/// Comping: swipe assignment, playback parts, and comps following region edits.
final class CompTests: XCTestCase {
    private let a = UUID()
    private let b = UUID()
    private let c = UUID()

    /// An 8-beat audio region with takes A, B, C (A active) at 120 bpm (0.5 s per beat).
    private func region(start: Double = 0, length: Double = 8) -> Region {
        Region(name: "Vox", kind: .audio, startBeat: start, lengthBeats: length,
               takes: [Take(id: a, name: "Take 1", fileName: "a.caf", offset: 1, duration: 60),
                       Take(id: b, name: "Take 2", fileName: "b.caf", offset: 9, duration: 60),
                       Take(id: c, name: "Take 3", fileName: "c.caf", offset: 17, duration: 60)],
               activeTake: 0)
    }

    private func song(with r: Region) -> (Song, UUID) {
        var s = Song(title: "T", tempo: 120)
        s.sections = Song.normalized([SongSection(name: "Verse", letter: "A", lengthBars: 4),
                                      SongSection(name: "Chorus", letter: "C", lengthBars: 4)])
        var t = Track(name: "Vox", kind: .audio)
        t.regions = [r]
        s.tracks = [t]
        return (s, t.id)
    }

    private func parts(_ r: Region) -> [String] {
        r.segments().map { s in
            let name = s.takeID == a ? "A" : (s.takeID == b ? "B" : (s.takeID == c ? "C" : "?"))
            return "\(name)\(fmt(s.start))-\(fmt(s.end))"
        }
    }

    private func fmt(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(v)
    }

    // MARK: Segments

    func testEmptyCompPlaysActiveTakeThroughout() {
        var r = region()
        XCTAssertEqual(parts(r), ["A0-8"])
        r.activeTake = 1
        XCTAssertEqual(parts(r), ["B0-8"])
        XCTAssertFalse(r.hasComp)
    }

    func testSegmentsFillGapsAndIgnoreMissingTakes() {
        var r = region()
        r.comp = [CompSegment(start: 2, end: 3, takeID: b),
                  CompSegment(start: 3, end: 5, takeID: UUID()),
                  CompSegment(start: 6, end: 12, takeID: c)]
        XCTAssertEqual(parts(r), ["A0-2", "B2-3", "A3-6", "C6-8"])
    }

    func testSegmentsMergeSameTakeAndAbsorbSlivers() {
        var r = region()
        r.comp = [CompSegment(start: 0, end: 2, takeID: b), CompSegment(start: 2, end: 4, takeID: b),
                  CompSegment(start: 4, end: 4.0001, takeID: c), CompSegment(start: 4.0001, end: 8, takeID: a)]
        XCTAssertEqual(parts(r), ["B0-4.0001", "A4.0001-8"])
    }

    func testMIDIRegionHasNoSegments() {
        let r = Region(name: "k", kind: .midi, startBeat: 0, lengthBeats: 4)
        XCTAssertTrue(r.segments().isEmpty)
    }

    // MARK: Swipe

    func testAssignSplitsAndMerges() {
        var r = region()
        r.assign(range: 2...4, to: b)
        XCTAssertEqual(parts(r), ["A0-2", "B2-4", "A4-8"])
        r.assign(range: 4...6, to: b)
        XCTAssertEqual(parts(r), ["A0-2", "B2-6", "A6-8"])
        r.assign(range: 3...7, to: c)
        XCTAssertEqual(parts(r), ["A0-2", "B2-3", "C3-7", "A7-8"])
        XCTAssertEqual(r.comp.count, 4)
        XCTAssertEqual(r.activeTake, 0)
    }

    func testAssignWholeRegionCollapsesToThatTake() {
        var r = region()
        r.assign(range: 2...4, to: b)
        r.assign(range: 0...8, to: c)
        XCTAssertTrue(r.comp.isEmpty)
        XCTAssertEqual(r.activeTake, 2)
        XCTAssertEqual(parts(r), ["C0-8"])
    }

    func testAssignBackToActiveTakeClearsComp() {
        var r = region()
        r.assign(range: 2...4, to: b)
        r.assign(range: 1...5, to: a)
        XCTAssertTrue(r.comp.isEmpty)
        XCTAssertEqual(r.activeTake, 0)
    }

    func testAssignClipsToRegionAndIgnoresUnknownTake() {
        var r = region()
        r.assign(range: -3...2, to: b)
        XCTAssertEqual(parts(r), ["B0-2", "A2-8"])
        r.assign(range: 6...20, to: c)
        XCTAssertEqual(parts(r), ["B0-2", "A2-6", "C6-8"])
        let before = r
        r.assign(range: 0...4, to: UUID())
        XCTAssertEqual(r, before)
        r.assign(range: 9...10, to: b)
        XCTAssertEqual(r, before)
    }

    func testUseWholeTake() {
        var r = region()
        r.assign(range: 2...4, to: b)
        r.useWholeTake(c)
        XCTAssertTrue(r.comp.isEmpty)
        XCTAssertEqual(r.activeTake, 2)
    }

    // MARK: Deleting takes

    func testDeletingAnUnusedOrUsedTakeFallsBackToActive() {
        var r = region()
        r.assign(range: 2...4, to: b)
        r.assign(range: 6...8, to: c)
        XCTAssertTrue(r.deleteTake(id: b))
        XCTAssertEqual(r.takes.count, 2)
        XCTAssertEqual(r.activeTake, 0)
        XCTAssertEqual(parts(r), ["A0-6", "C6-8"])
    }

    func testDeletingActiveTakeUsesNextTake() {
        var r = region()
        r.assign(range: 2...4, to: c)
        XCTAssertTrue(r.deleteTake(id: a))
        // B (the next take) becomes active and takes over A's parts.
        XCTAssertEqual(r.takes.map { $0.id }, [b, c])
        XCTAssertEqual(r.activeTakeID, b)
        XCTAssertEqual(parts(r), ["B0-2", "C2-4", "B4-8"])
    }

    func testDeletingLastActiveTakeUsesPrevious() {
        var r = region()
        r.activeTake = 2
        XCTAssertTrue(r.deleteTake(id: c))
        XCTAssertEqual(r.activeTakeID, b)
    }

    func testDeletingTheOnlyTakeIsRefused() {
        var r = Region(name: "v", kind: .audio, startBeat: 0, lengthBeats: 4,
                       takes: [Take(id: a, name: "t", fileName: "a.caf", offset: 0, duration: 10)])
        XCTAssertFalse(r.deleteTake(id: a))
        XCTAssertEqual(r.takes.count, 1)
    }

    func testDeletingTakeAdjustsActiveIndex() {
        var r = region()
        r.activeTake = 2
        r.deleteTake(id: a)
        XCTAssertEqual(r.activeTakeID, c)
    }

    // MARK: Region edits

    func testSplitSlicesAndRebasesComp() {
        var r = region(start: 4)
        r.assign(range: 2...6, to: b)
        var (s, tid) = song(with: r)
        let rightID = s.splitRegion(trackID: tid, regionID: r.id, atBeat: 7)   // 3 beats in
        XCTAssertNotNil(rightID)
        let regs = s.tracks[0].regions
        XCTAssertEqual(regs.count, 2)
        XCTAssertEqual(parts(regs[0]), ["A0-2", "B2-3"])
        XCTAssertEqual(parts(regs[1]), ["B0-3", "A3-5"])
        XCTAssertEqual(regs[1].audioOffset, 1.5, accuracy: 1e-9)
    }

    func testSplitCollapsesASideThatIsOneTake() {
        var r = region()
        r.assign(range: 4...8, to: b)
        var (s, tid) = song(with: r)
        s.splitRegion(trackID: tid, regionID: r.id, atBeat: 4)
        let regs = s.tracks[0].regions
        XCTAssertTrue(regs[0].comp.isEmpty)
        XCTAssertEqual(regs[0].activeTakeID, a)
        XCTAssertTrue(regs[1].comp.isEmpty)
        XCTAssertEqual(regs[1].activeTakeID, b)
    }

    func testSplitWithoutCompKeepsActiveTake() {
        var r = region()
        r.activeTake = 1
        var (s, tid) = song(with: r)
        s.splitRegion(trackID: tid, regionID: r.id, atBeat: 3)
        XCTAssertTrue(s.tracks[0].regions.allSatisfy { $0.comp.isEmpty && $0.activeTake == 1 })
    }

    func testTrimStartShiftsAndClipsComp() {
        var r = region(start: 4)
        r.assign(range: 2...6, to: b)
        r.trimStart(by: 3, secondsPerBeat: 0.5)
        XCTAssertEqual(r.startBeat, 7, accuracy: 1e-9)
        XCTAssertEqual(parts(r), ["B0-3", "A3-5"])
    }

    func testTrimStartOutwardsFillsWithActiveTake() {
        var r = region(start: 4)
        r.audioOffset = 2
        r.activeTake = 0
        r.assign(range: 0...2, to: b)
        r.trimStart(by: -2, secondsPerBeat: 0.5)
        XCTAssertEqual(r.startBeat, 2, accuracy: 1e-9)
        XCTAssertEqual(parts(r), ["A0-2", "B2-4", "A4-10"])
    }

    func testTrimEndClipsComp() {
        var r = region()
        r.assign(range: 2...4, to: b)
        r.assign(range: 6...8, to: c)
        r.trimEnd(toLength: 5)
        XCTAssertEqual(parts(r), ["A0-2", "B2-4", "A4-5"])
        r.trimEnd(toLength: 2)
        XCTAssertTrue(r.comp.isEmpty)
        XCTAssertEqual(r.activeTakeID, a)
    }

    func testRegionPlacedOverAnotherClipsItsComp() {
        var under = region(start: 0)
        under.assign(range: 1...3, to: b)
        under.assign(range: 5...7, to: c)
        var (s, tid) = song(with: under)
        let top = Region(name: "top", kind: .audio, startBeat: 2, lengthBeats: 4,
                         takes: [Take(name: "x", fileName: "x.caf", offset: 0, duration: 10)])
        s.tracks[0].regions.append(top)
        s.resolveAudioOverlaps(trackID: tid, keeping: top.id)
        let regs = s.tracks[0].regions.filter { $0.id != top.id }.sorted { $0.startBeat < $1.startBeat }
        XCTAssertEqual(regs.count, 2)
        XCTAssertEqual(parts(regs[0]), ["A0-1", "B1-2"])
        XCTAssertEqual(regs[1].startBeat, 6, accuracy: 1e-9)
        XCTAssertEqual(parts(regs[1]), ["C0-1", "A1-2"])
    }

    func testDuplicateAndLoopKeepComp() {
        var r = region()
        r.assign(range: 2...4, to: b)
        var (s, tid) = song(with: r)
        guard let copyID = s.duplicateRegion(trackID: tid, regionID: r.id) else { return XCTFail("no copy") }
        let copy = s.tracks[0].regions.first { $0.id == copyID }
        XCTAssertEqual(copy.map { parts($0) } ?? [], ["A0-2", "B2-4", "A4-8"])
        s.loopRegion(trackID: tid, regionID: copyID, times: 2)
        XCTAssertEqual(s.tracks[0].regions.count, 3)
        XCTAssertTrue(s.tracks[0].regions.allSatisfy { parts($0) == ["A0-2", "B2-4", "A4-8"] })
    }

    func testTempoChangeScalesComp() {
        var r = region()
        r.assign(range: 2...4, to: b)
        var (s, _) = song(with: r)
        s.setTempo(60)    // half the tempo: a beat lasts twice as long, so the recording covers half the beats
        let v = s.tracks[0].regions[0]
        XCTAssertEqual(v.lengthBeats, 4, accuracy: 1e-9)
        XCTAssertEqual(parts(v), ["A0-1", "B1-2", "A2-4"])
    }

    func testSectionMoveMovesRegionWithItsComp() {
        var r = region(start: 0)   // in the verse (bars 0-3)
        r.assign(range: 2...4, to: b)
        var (s, _) = song(with: r)
        s.moveSection(from: 0, to: 1)
        let v = s.tracks[0].regions[0]
        XCTAssertEqual(v.startBeat, 16, accuracy: 1e-9)
        XCTAssertEqual(parts(v), ["A0-2", "B2-4", "A4-8"])
    }

    func testDeletingSectionCutsCompAtTheEdge() {
        var r = region(start: 12)  // last bar of the verse into the chorus
        r.assign(range: 2...6, to: b)
        var (s, _) = song(with: r)
        s.deleteSection(id: s.sections[0].id)
        let regs = s.tracks[0].regions
        XCTAssertEqual(regs.count, 1)
        XCTAssertEqual(regs[0].startBeat, 0, accuracy: 1e-9)
        XCTAssertEqual(parts(regs[0]), ["B0-2", "A2-4"])
        XCTAssertEqual(regs[0].audioOffset, 2, accuracy: 1e-9)
    }

    // MARK: Playback and flatten

    func testPlaybackPiecesAndFileSeconds() {
        var r = region()
        r.audioOffset = 0.5
        r.assign(range: 2...8, to: b)
        let pieces = r.playbackPieces()
        XCTAssertEqual(pieces.map { $0.take.id }, [a, b])
        XCTAssertEqual(r.fileSeconds(take: pieces[1].take, atRegionBeat: 2, secondsPerBeat: 0.5), 10.5, accuracy: 1e-9)
    }

    func testFlattenPlan() {
        var r = region()
        r.audioOffset = 0.5
        r.assign(range: 2...8, to: b)
        let plan = r.flattenPlan(secondsPerBeat: 0.5)
        XCTAssertEqual(plan.count, 2)
        XCTAssertEqual(plan[0].fileName, "a.caf")
        XCTAssertEqual(plan[0].fileStart, 1.5, accuracy: 1e-9)
        XCTAssertEqual(plan[0].outStart, 0, accuracy: 1e-9)
        XCTAssertEqual(plan[0].duration, 1, accuracy: 1e-9)
        XCTAssertEqual(plan[1].fileName, "b.caf")
        XCTAssertEqual(plan[1].fileStart, 10.5, accuracy: 1e-9)
        XCTAssertEqual(plan[1].outStart, 1, accuracy: 1e-9)
        XCTAssertEqual(plan[1].duration, 3, accuracy: 1e-9)
    }

    func testApplyFlattenedKeepsOldTakesAndLinesUp() {
        var r = region()
        r.audioOffset = 0.5
        r.assign(range: 2...8, to: b)
        let t = r.flattenedTake(fileName: "comp.caf", fileSeconds: 4)
        XCTAssertEqual(t.name, "Comp 1")
        // The region can be trimmed out to the end of the new file: duration - audioOffset = 4 s.
        XCTAssertEqual(t.duration - r.audioOffset, 4, accuracy: 1e-12)
        r.applyFlattened(t)
        XCTAssertEqual(r.takes.count, 4)
        XCTAssertTrue(r.comp.isEmpty)
        XCTAssertEqual(r.activeTakeID, t.id)
        // Sample 0 of the new file plays at the region start.
        XCTAssertEqual(r.fileSeconds(take: t, atRegionBeat: 0, secondsPerBeat: 0.5), 0, accuracy: 1e-12)
        XCTAssertEqual(r.nextCompTakeName(), "Comp 2")
    }

    // MARK: Audition

    func testAuditionCopySolosTrackAndPicksTake() {
        var r = region()
        r.assign(range: 2...4, to: b)
        var (s, tid) = song(with: r)
        var keys = Track(name: "Keys", kind: .instrument)
        keys.solo = true
        s.tracks.append(keys)
        s.tracks[0].muted = true
        let one = s.auditionCopy(Audition(trackID: tid, regionID: r.id, takeID: c))
        XCTAssertTrue(one.tracks[0].solo)
        XCTAssertFalse(one.tracks[0].muted)
        XCTAssertFalse(one.tracks[1].solo)
        XCTAssertTrue(one.tracks[1].muted)
        XCTAssertEqual(parts(one.tracks[0].regions[0]), ["C0-8"])
        let comp = s.auditionCopy(Audition(trackID: tid, regionID: r.id, takeID: nil))
        XCTAssertEqual(parts(comp.tracks[0].regions[0]), ["A0-2", "B2-4", "A4-8"])
        // The song itself is unchanged.
        XCTAssertTrue(s.tracks[1].solo)
    }

    func testAuditionRangeStartsOneBarEarly() {
        let (s, tid) = song(with: region(start: 2))
        let range = s.auditionRange(trackID: tid, regionID: s.tracks[0].regions[0].id)
        XCTAssertEqual(range?.from ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(range?.to ?? -1, 10, accuracy: 1e-9)
        let (s2, tid2) = song(with: region(start: 8))
        XCTAssertEqual(s2.auditionRange(trackID: tid2, regionID: s2.tracks[0].regions[0].id)?.from ?? -1, 4, accuracy: 1e-9)
    }

    // MARK: Files

    func testOldFilesWithoutCompStillOpen() throws {
        let json = """
        {"version":1,"id":"\(UUID().uuidString)","tracks":[{"kind":"audio","regions":[{"kind":"audio","startBeat":0,"lengthBeats":4,
        "takes":[{"fileName":"a.caf","duration":3}]}]}]}
        """
        let s = try SongCodec.decode(Data(json.utf8))
        XCTAssertEqual(s.tracks[0].regions[0].comp, [])
        XCTAssertEqual(s.tracks[0].regions[0].segments().count, 1)
    }

    func testCompRoundTripsAndBadCompIsDropped() throws {
        var r = region()
        r.assign(range: 2...4, to: b)
        let (s, _) = song(with: r)
        let back = try SongCodec.decode(try SongCodec.encode(s))
        XCTAssertEqual(back.tracks[0].regions[0].comp, s.tracks[0].regions[0].comp)

        let json = """
        {"version":1,"id":"\(UUID().uuidString)","tracks":[{"kind":"audio","regions":[{"kind":"audio","startBeat":0,"lengthBeats":4,
        "takes":[{"fileName":"a.caf","duration":3}],"comp":[{"start":0,"end":2,"takeID":"not-a-uuid"}]}]}]}
        """
        let bad = try SongCodec.decode(Data(json.utf8))
        XCTAssertEqual(bad.tracks[0].regions[0].comp, [])
    }
}
