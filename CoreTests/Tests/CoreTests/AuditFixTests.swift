import XCTest
@testable import Core

/// Tests for the fixes from the code audit (Dec 2026).
final class SectionEditTests: XCTestCase {
    /// Intro (bars 0-1, beats 0-8), Verse (bars 2-3, beats 8-16), Chorus (bars 4-5, beats 16-24) at 120 bpm.
    private func threeSectionSong() -> Song {
        var s = Song(title: "T", tempo: 120, key: SongKey(root: 0), timeSignature: .fourFour)
        s.sections = Song.normalized([
            SongSection(name: "Intro", letter: "I", lengthBars: 2),
            SongSection(name: "Verse", letter: "A", lengthBars: 2),
            SongSection(name: "Chorus", letter: "C", lengthBars: 2),
        ])
        s.chords = [
            ChordEvent(startBeat: 0, chord: Chord(root: 0)),
            ChordEvent(startBeat: 8, chord: Chord(root: 9, quality: .m)),
            ChordEvent(startBeat: 16, chord: Chord(root: 5)),
        ]
        return s
    }

    private func audioRegion(_ name: String, start: Double, length: Double) -> Region {
        Region(name: name, kind: .audio, startBeat: start, lengthBeats: length,
               takes: [Take(name: "t", fileName: "\(name).caf", offset: 0, duration: 60)])
    }

    func testResizingIntroKeepsRegionSpanningVerseToChorus() {
        var s = threeSectionSong()
        var vox = Track(name: "Vox", kind: .audio)
        vox.regions = [audioRegion("v", start: 10, length: 8)]   // Verse -> Chorus
        var keys = Track(name: "Keys", kind: .instrument, instrument: .grandPiano)
        keys.regions = [Region(name: "k", kind: .midi, startBeat: 12, lengthBeats: 8,
                               notes: [Note(pitch: 60, start: 0, length: 8)])]
        s.tracks = [vox, keys]
        s.resizeSection(id: s.sections[0].id, bars: 1)
        XCTAssertEqual(s.sections.map { $0.startBar }, [0, 1, 3])
        let v = s.tracks[0].regions
        XCTAssertEqual(v.count, 1)
        XCTAssertEqual(v[0].startBeat, 6, accuracy: 1e-9)
        XCTAssertEqual(v[0].lengthBeats, 8, accuracy: 1e-9)       // not trimmed
        XCTAssertEqual(v[0].audioOffset, 0, accuracy: 1e-9)
        let k = s.tracks[1].regions
        XCTAssertEqual(k.count, 1)
        XCTAssertEqual(k[0].startBeat, 8, accuracy: 1e-9)
        XCTAssertEqual(k[0].lengthBeats, 8, accuracy: 1e-9)
        XCTAssertEqual(k[0].notes[0].length, 8, accuracy: 1e-9)
    }

    func testShrinkingSectionRemovesOnlyItsLastBars() {
        var s = threeSectionSong()
        var vox = Track(name: "Vox", kind: .audio)
        vox.regions = [audioRegion("v", start: 10, length: 8)]   // beats 10-18
        s.tracks = [vox]
        s.resizeSection(id: s.sections[1].id, bars: 1)            // Verse loses beats 12-16
        let v = s.tracks[0].regions
        XCTAssertEqual(v.count, 2)
        XCTAssertEqual(v[0].startBeat, 10, accuracy: 1e-9)
        XCTAssertEqual(v[0].lengthBeats, 2, accuracy: 1e-9)
        XCTAssertEqual(v[1].startBeat, 12, accuracy: 1e-9)       // chorus part moved up with the chorus
        XCTAssertEqual(v[1].lengthBeats, 2, accuracy: 1e-9)
        XCTAssertEqual(v[1].audioOffset, 3, accuracy: 1e-9)      // 6 beats at 0.5 s
        XCTAssertEqual(s.chordEvent(atBeat: 12)?.chord.symbol, "F")
    }

    func testDeleteSectionKeepsPartsOutsideIt() {
        var s = threeSectionSong()
        var vox = Track(name: "Vox", kind: .audio)
        vox.regions = [audioRegion("a", start: 12, length: 8)]   // starts in Verse, ends in Chorus
        var vox2 = Track(name: "Vox 2", kind: .audio)
        vox2.regions = [audioRegion("b", start: 4, length: 8)]   // starts in Intro, ends in Verse
        var keys = Track(name: "Keys", kind: .instrument, instrument: .grandPiano)
        keys.regions = [Region(name: "k", kind: .midi, startBeat: 2, lengthBeats: 20,
                               notes: [Note(pitch: 60, start: 0, length: 1), Note(pitch: 64, start: 15, length: 2)])]
        s.tracks = [vox, vox2, keys]
        s.deleteSection(id: s.sections[1].id)

        XCTAssertEqual(s.sections.map { $0.name }, ["Intro", "Chorus"])
        XCTAssertEqual(s.chords.map { $0.chord.symbol }, ["C", "F"])
        let a = s.tracks[0].regions
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(a[0].startBeat, 8, accuracy: 1e-9)
        XCTAssertEqual(a[0].lengthBeats, 4, accuracy: 1e-9)
        XCTAssertEqual(a[0].audioOffset, 2, accuracy: 1e-9)      // skipped 4 beats at 0.5 s
        let b = s.tracks[1].regions
        XCTAssertEqual(b.count, 1)
        XCTAssertEqual(b[0].startBeat, 4, accuracy: 1e-9)
        XCTAssertEqual(b[0].lengthBeats, 4, accuracy: 1e-9)
        let k = s.tracks[2].regions
        XCTAssertEqual(k.count, 2)
        XCTAssertEqual(k[0].startBeat, 2, accuracy: 1e-9)
        XCTAssertEqual(k[0].lengthBeats, 6, accuracy: 1e-9)
        XCTAssertEqual(k[1].startBeat, 8, accuracy: 1e-9)
        XCTAssertEqual(k[1].lengthBeats, 6, accuracy: 1e-9)
        XCTAssertEqual(k[1].notes.map { $0.pitch }, [64])
        XCTAssertEqual(k[1].notes[0].start, 1, accuracy: 1e-9)
    }

    func testMoveSectionNeverMakesBadRegions() {
        var s = threeSectionSong()
        var vox = Track(name: "Vox", kind: .audio)
        vox.regions = [audioRegion("a", start: 12, length: 8), audioRegion("b", start: 2, length: 20)]
        s.tracks = [vox]
        s.moveSection(from: 2, to: 0)
        s.moveSection(from: 1, to: 2)
        for r in s.tracks[0].regions {
            XCTAssertGreaterThanOrEqual(r.startBeat, 0)
            XCTAssertGreaterThan(r.lengthBeats, 0)
        }
        XCTAssertEqual(s.tracks[0].regions.count, 2)
    }

    func testDuplicateSectionNamesAreNumbered() {
        var s = threeSectionSong()
        s.duplicateSection(id: s.sections[1].id)
        XCTAssertEqual(s.sections.map { $0.name }, ["Intro", "Verse", "Verse 2", "Chorus"])
        s.duplicateSection(id: s.sections[2].id)
        XCTAssertEqual(s.sections.map { $0.name }, ["Intro", "Verse", "Verse 2", "Verse 3", "Chorus"])
        s.duplicateSection(id: s.sections[1].id)
        XCTAssertEqual(s.sections[2].name, "Verse 4")   // 2 and 3 are taken
    }

    func testNextSectionName() {
        XCTAssertEqual(Song.nextSectionName("Verse", existing: ["Verse"]), "Verse 2")
        XCTAssertEqual(Song.nextSectionName("Verse 2", existing: ["Verse", "Verse 2"]), "Verse 3")
        XCTAssertEqual(Song.nextSectionName("Verse", existing: ["Verse", "Verse 2"]), "Verse 3")
        XCTAssertEqual(Song.nextSectionName("Pre-Chorus", existing: []), "Pre-Chorus 2")
        XCTAssertEqual(Song.nextSectionName("Chorus 9", existing: []), "Chorus 10")
    }

    func testDuplicateSectionCopyWinsOverSpillingAudio() {
        var s = threeSectionSong()
        var vox = Track(name: "Vox", kind: .audio)
        vox.regions = [audioRegion("a", start: 8, length: 12)]   // Verse, 4 beats into Chorus
        s.tracks = [vox]
        s.duplicateSection(id: s.sections[1].id)                  // copy at beats 16-24
        let r = s.tracks[0].regions
        XCTAssertEqual(r.count, 2)
        XCTAssertEqual(r[0].startBeat, 8, accuracy: 1e-9)
        XCTAssertEqual(r[0].lengthBeats, 8, accuracy: 1e-9)       // trimmed where its copy starts
        XCTAssertEqual(r[1].startBeat, 16, accuracy: 1e-9)
        XCTAssertEqual(r[1].lengthBeats, 12, accuracy: 1e-9)
    }
}

final class TimingChangeTests: XCTestCase {
    private func song() -> Song {
        var s = Song(title: "T", tempo: 120)
        s.sections = Song.normalized([SongSection(name: "A", letter: "A", lengthBars: 4)])
        var vox = Track(name: "Vox", kind: .audio)
        vox.regions = [Region(name: "v", kind: .audio, startBeat: 8, lengthBeats: 8,
                              takes: [Take(name: "t", fileName: "a.caf", offset: 0.1, duration: 30)], audioOffset: 0.5)]
        var keys = Track(name: "Keys", kind: .instrument)
        keys.regions = [Region(name: "k", kind: .midi, startBeat: 8, lengthBeats: 8, notes: [Note(pitch: 60, start: 4, length: 4)])]
        s.tracks = [vox, keys]
        return s
    }

    func testTimeSignatureKeepsAudioLength() {
        var s = song()
        let secondsBefore = s.beatsToSeconds(s.tracks[0].regions[0].lengthBeats)
        s.setTimeSignature(.threeFour)
        let v = s.tracks[0].regions[0]
        XCTAssertEqual(v.startBeat, 6, accuracy: 1e-9)                       // still bar 3
        XCTAssertEqual(s.beatsToSeconds(v.lengthBeats), secondsBefore, accuracy: 1e-9)
        XCTAssertEqual(v.audioOffset, 0.5, accuracy: 1e-9)
        let k = s.tracks[1].regions[0]
        XCTAssertEqual(k.startBeat, 6, accuracy: 1e-9)
        XCTAssertEqual(k.lengthBeats, 6, accuracy: 1e-9)                     // MIDI follows the bars
        XCTAssertEqual(k.notes[0].start, 3, accuracy: 1e-9)
        s.setTimeSignature(.sixEight)                                         // same bar length as 3/4
        XCTAssertEqual(s.tracks[0].regions[0].lengthBeats, 8, accuracy: 1e-9)
    }

    func testTempoKeepsAudioSeconds() {
        var s = song()
        let secondsBefore = s.beatsToSeconds(s.tracks[0].regions[0].lengthBeats)   // 4 s
        s.setTempo(60)
        XCTAssertEqual(s.tempo, 60)
        let v = s.tracks[0].regions[0]
        XCTAssertEqual(v.startBeat, 8, accuracy: 1e-9)
        XCTAssertEqual(v.lengthBeats, 4, accuracy: 1e-9)
        XCTAssertEqual(s.beatsToSeconds(v.lengthBeats), secondsBefore, accuracy: 1e-9)
        XCTAssertEqual(v.audioOffset, 0.5, accuracy: 1e-9)
        XCTAssertEqual(s.tracks[1].regions[0].lengthBeats, 8, accuracy: 1e-9)  // MIDI unchanged
        s.setTempo(1000)
        XCTAssertEqual(s.tempo, 240)
        XCTAssertEqual(s.beatsToSeconds(s.tracks[0].regions[0].lengthBeats), secondsBefore, accuracy: 1e-9)
        s.setTempo(.nan)
        XCTAssertEqual(s.tempo, 240)
    }
}

final class TolerantDecodingTests: XCTestCase {
    func testMissingOptionalFieldsUseDefaults() throws {
        let id = UUID().uuidString
        let json = """
        {"version": 1, "id": "\(id)",
         "key": {"root": 15, "minor": true},
         "timeSignature": {"numerator": 4, "denominator": 0},
         "sections": [{"name": "A", "lengthBars": 4}],
         "chords": [{"startBeat": 0, "chord": {"root": 14}}],
         "tracks": [
           {"kind": "instrument",
            "regions": [{"kind": "midi", "startBeat": 0, "lengthBeats": 4,
                         "notes": [{"pitch": 60, "start": 0, "length": 1}]}]},
           {"kind": "audio", "instrument": "theremin", "style": "polka",
            "regions": [{"kind": "audio", "startBeat": 0, "lengthBeats": 4,
                         "takes": [{"fileName": "a.caf", "duration": 3}]}]}
         ]}
        """
        let song = try SongCodec.decode(Data(json.utf8))
        XCTAssertEqual(song.id.uuidString, id)
        XCTAssertEqual(song.title, "Untitled Song")
        XCTAssertEqual(song.tempo, 90)
        XCTAssertEqual(song.key, SongKey(root: 3, minor: true))
        XCTAssertEqual(song.timeSignature, .fourFour)
        XCTAssertEqual(song.cycle, CycleRange(startBar: 0, endBar: 4))
        XCTAssertEqual(song.sections[0].letter, "")
        XCTAssertEqual(song.sections[0].lyrics, "")
        XCTAssertEqual(song.chords[0].chord, Chord(root: 2))
        let t0 = song.tracks[0]
        XCTAssertEqual(t0.instrument, .grandPiano)
        XCTAssertEqual(t0.style, .pianoBallad)
        XCTAssertEqual(t0.volume, 0.8, accuracy: 1e-12)
        XCTAssertEqual(t0.pan, 0, accuracy: 1e-12)
        XCTAssertFalse(t0.muted)
        XCTAssertTrue(t0.vocalChain)
        XCTAssertEqual(t0.regions[0].notes[0].velocity, 90)
        XCTAssertTrue(t0.regions[0].pedal.isEmpty)
        let t1 = song.tracks[1]
        XCTAssertEqual(t1.instrument, .grandPiano)        // unknown value falls back
        XCTAssertEqual(t1.colorKey, .vocal)
        XCTAssertEqual(t1.regions[0].takes[0].offset, 0, accuracy: 1e-12)
        XCTAssertEqual(t1.regions[0].takes[0].name, "Take")
        XCTAssertEqual(t1.regions[0].activeTake, 0)
        XCTAssertEqual(t1.regions[0].audioOffset, 0, accuracy: 1e-12)
    }

    func testMalformedEssentialFieldIsRejected() {
        let json = """
        {"version": 1, "id": "\(UUID().uuidString)",
         "tracks": [{"kind": "audio", "regions": [{"startBeat": 0, "lengthBeats": 4}]}]}
        """
        XCTAssertThrowsError(try SongCodec.decode(Data(json.utf8))) { error in
            XCTAssertEqual(error as? SongCodec.CodecError, .unreadable)
        }
    }

    func testDemoRoundTripIsStable() throws {
        var demo = Song.demo()
        var vox = demo.tracks[0]
        vox.regions = [Region(name: "Take", kind: .audio, startBeat: 8, lengthBeats: 16,
                              takes: [Take(name: "Take 1", fileName: "take-1.caf", offset: 0.02, duration: 12)],
                              activeTake: 0, audioOffset: 0.25)]
        demo.tracks[0] = vox
        demo.tracks[4].regions[0].pedal = [PedalEvent(beat: 0, down: true), PedalEvent(beat: 3.5, down: false)]
        let data = try SongCodec.encode(demo)
        let back = try SongCodec.decode(data)
        XCTAssertEqual(back, demo)
        let again = try SongCodec.encode(back)
        XCTAssertEqual(again, data)                        // encoding output unchanged
    }

    func testMigrationSetsCurrentVersion() {
        var s = Song.demo()
        s.version = 1
        let m = SongCodec.migrate(s, from: 1)
        XCTAssertEqual(m.version, Song.currentVersion)
        XCTAssertEqual(m.tracks, s.tracks)
    }
}

final class AuditTheoryTests: XCTestCase {
    func testRootFiveOnSlashChord() {
        let song = Song.demo()                             // bar 0 D, bar 1 A/C#
        let notes = BandGenerator.generate(song: song, instrument: .bass, style: .bassRootFive)
        guard let d5 = notes.first(where: { abs($0.start - 2) < 1e-9 }),
              let bass = notes.first(where: { abs($0.start - 4) < 1e-9 }),
              let fifth = notes.first(where: { abs($0.start - 6) < 1e-9 }) else {
            XCTFail("missing notes")
            return
        }
        XCTAssertEqual(d5.pitch % 12, 9)                   // A over D
        XCTAssertEqual(bass.pitch % 12, 1)                 // C# (slash bass)
        XCTAssertEqual(fifth.pitch % 12, 4)                // E (fifth of A), not G#
        XCTAssertGreaterThan(fifth.pitch, bass.pitch)
        XCTAssertEqual(BandGenerator.fifthAboveBass(Chord(root: 0, bass: 7), bassNote: 31) % 12, 0)   // C/G -> C
        XCTAssertEqual(BandGenerator.fifthAboveBass(Chord(root: 11, quality: .dim), bassNote: 35) % 12, 5)
    }

    func testMakeEditableKeepsChordsAfterLastSection() {
        var song = Song.demo()
        song.setChord(Chord(root: 7), atBeat: 64)           // bar 17, after the chorus
        XCTAssertEqual(song.totalBars, 17)
        let piano = song.tracks[1]
        let generated = song.playbackNotes(for: piano)
        XCTAssertTrue(generated.contains { $0.start >= 64 })
        song.makeEditable(trackID: piano.id)
        let after = song.tracks[1]
        XCTAssertEqual(after.regions.count, song.sections.count + 1)
        XCTAssertEqual(after.regions.last?.name, "End")
        XCTAssertEqual(after.regions.last?.startBeat ?? 0, 64, accuracy: 1e-9)
        let converted = song.playbackNotes(for: after)
        XCTAssertEqual(converted.count, generated.count)
    }

    func testChordPadSpelling() {
        let c = SongKey(root: 0).chordPad()
        XCTAssertEqual(c[7].label, "\u{266D}VII")
        XCTAssertEqual(c[7].chord.symbol, "Bb")
        XCTAssertEqual(c[8].chord.symbol, "D")
        XCTAssertEqual(SongKey(root: 7).chordPad()[7].chord.symbol, "F")
        XCTAssertEqual(SongKey(root: 2).spelledChord(root: 10).symbol, "Bb")          // bVI in D
        XCTAssertEqual(SongKey(root: 0).spelledChord(root: 3).symbol, "Eb")           // bIII in C
        XCTAssertEqual(SongKey(root: 9, minor: true).spelledChord(root: 10).symbol, "Bb")   // bII in A minor
        XCTAssertEqual(SongKey(root: 2, minor: true).spelledChord(root: 1, quality: .dim).symbol, "C#dim")
        XCTAssertEqual(SongKey(root: 0).spelledChord(root: 6, quality: .dim).symbol, "F#dim")
    }

    func testEbMinorUsesFlats() {
        let key = SongKey(root: 3, minor: true)
        XCTAssertEqual(key.tonicName, "Eb")
        XCTAssertTrue(key.usesFlats)
        // Cb is written B: chords store a pitch class with a flat/sharp preference only.
        XCTAssertEqual(key.diatonicChords().map { $0.chord.symbol }, ["Ebm", "Fdim", "Gb", "Abm", "Bbm", "B", "Db"])
        XCTAssertEqual(key.chordPad()[7].chord.symbol, "Bb")
        XCTAssertFalse(SongKey(root: 6, minor: true).usesFlats)   // F# minor
        XCTAssertFalse(SongKey(root: 6).usesFlats)                // F# major
    }
}

final class PedalAndOverlapTests: XCTestCase {
    func testSplitCarriesHeldPedal() {
        var s = Song(title: "T", tempo: 120)
        var t = Track(name: "Keys", kind: .instrument)
        t.regions = [Region(name: "r", kind: .midi, startBeat: 0, lengthBeats: 8,
                            pedal: [PedalEvent(beat: 1, down: true), PedalEvent(beat: 6, down: false)])]
        s.tracks = [t]
        s.splitRegion(trackID: t.id, regionID: t.regions[0].id, atBeat: 3)
        let regs = s.tracks[0].regions
        XCTAssertEqual(regs[0].pedal, [PedalEvent(beat: 1, down: true)])
        XCTAssertEqual(regs[1].pedal, [PedalEvent(beat: 0, down: true), PedalEvent(beat: 3, down: false)])
    }

    func testSplitWithPedalUpAddsNothing() {
        var s = Song(title: "T", tempo: 120)
        var t = Track(name: "Keys", kind: .instrument)
        t.regions = [Region(name: "r", kind: .midi, startBeat: 0, lengthBeats: 8,
                            pedal: [PedalEvent(beat: 0.5, down: true), PedalEvent(beat: 1.5, down: false)])]
        s.tracks = [t]
        s.splitRegion(trackID: t.id, regionID: t.regions[0].id, atBeat: 3)
        XCTAssertTrue(s.tracks[0].regions[1].pedal.isEmpty)
    }

    func testTrimStartCarriesHeldPedal() {
        var r = Region(name: "r", kind: .midi, startBeat: 0, lengthBeats: 8,
                       pedal: [PedalEvent(beat: 1, down: true), PedalEvent(beat: 6, down: false)])
        r.trimStart(by: 2, secondsPerBeat: 0.5)
        XCTAssertEqual(r.pedal, [PedalEvent(beat: 0, down: true), PedalEvent(beat: 4, down: false)])
        var u = Region(name: "u", kind: .midi, startBeat: 0, lengthBeats: 8,
                       pedal: [PedalEvent(beat: 0.5, down: true), PedalEvent(beat: 1.5, down: false)])
        u.trimStart(by: 2, secondsPerBeat: 0.5)
        XCTAssertTrue(u.pedal.isEmpty)
    }

    func testDuplicatedAudioRegionWinsOverlap() {
        var s = Song(title: "T", tempo: 120)
        var t = Track(name: "Vox", kind: .audio)
        let take = Take(name: "t", fileName: "a.caf", offset: 0, duration: 60)
        t.regions = [Region(name: "A", kind: .audio, startBeat: 0, lengthBeats: 4, takes: [take]),
                     Region(name: "B", kind: .audio, startBeat: 6, lengthBeats: 6, takes: [take])]
        s.tracks = [t]
        let copyID = s.duplicateRegion(trackID: t.id, regionID: t.regions[0].id)
        let regs = s.tracks[0].regions
        XCTAssertEqual(regs.count, 3)
        XCTAssertEqual(regs[1].id, copyID)
        XCTAssertEqual(regs[1].startBeat, 4, accuracy: 1e-9)
        XCTAssertEqual(regs[2].name, "B")
        XCTAssertEqual(regs[2].startBeat, 8, accuracy: 1e-9)    // B starts where the copy ends
        XCTAssertEqual(regs[2].lengthBeats, 4, accuracy: 1e-9)
        XCTAssertEqual(regs[2].audioOffset, 1, accuracy: 1e-9)  // skipped 2 beats at 0.5 s
    }

    func testMovedAudioRegionSplitsTheOneUnderIt() {
        var s = Song(title: "T", tempo: 120)
        var t = Track(name: "Vox", kind: .audio)
        let big = Region(name: "Big", kind: .audio, startBeat: 0, lengthBeats: 16)
        let small = Region(name: "Small", kind: .audio, startBeat: 4, lengthBeats: 4)
        t.regions = [big, small]
        s.tracks = [t]
        s.resolveAudioOverlaps(trackID: t.id, keeping: small.id)
        let regs = s.tracks[0].regions
        XCTAssertEqual(regs.map { $0.name }, ["Big", "Small", "Big"])
        XCTAssertEqual(regs[0].lengthBeats, 4, accuracy: 1e-9)
        XCTAssertEqual(regs[2].startBeat, 8, accuracy: 1e-9)
        XCTAssertEqual(regs[2].lengthBeats, 8, accuracy: 1e-9)
        XCTAssertEqual(regs[2].audioOffset, 4, accuracy: 1e-9)
        XCTAssertNotEqual(regs[0].id, regs[2].id)
    }

    func testMidiOverlapsAreLeftAlone() {
        var s = Song(title: "T", tempo: 120)
        var t = Track(name: "Keys", kind: .instrument)
        t.regions = [Region(name: "A", kind: .midi, startBeat: 0, lengthBeats: 8),
                     Region(name: "B", kind: .midi, startBeat: 4, lengthBeats: 8)]
        s.tracks = [t]
        s.duplicateRegion(trackID: t.id, regionID: t.regions[0].id)
        XCTAssertEqual(s.tracks[0].regions.count, 3)
        XCTAssertEqual(s.tracks[0].regions.first { $0.name == "B" }?.lengthBeats ?? 0, 8, accuracy: 1e-9)
    }
}

final class AudioCleanupTests: XCTestCase {
    func testOnlyOldUnreferencedAudioFiles() {
        var s = Song(title: "T")
        var t = Track(name: "Vox", kind: .audio)
        t.regions = [Region(name: "r", kind: .audio, startBeat: 0, lengthBeats: 4,
                            takes: [Take(name: "t", fileName: "take-a.caf", offset: 0, duration: 2)])]
        s.tracks = [t]
        let now = Date()
        let old = now.addingTimeInterval(-3600)
        let files = [
            AudioCleanup.FileInfo(name: "take-a.caf", modified: old),
            AudioCleanup.FileInfo(name: "take-b.caf", modified: old),
            AudioCleanup.FileInfo(name: "take-c.caf", modified: now.addingTimeInterval(-10)),
            AudioCleanup.FileInfo(name: "notes.txt", modified: old),
            AudioCleanup.FileInfo(name: ".hidden.caf", modified: old),
            AudioCleanup.FileInfo(name: "OLD.WAV", modified: old),
        ]
        XCTAssertEqual(AudioCleanup.unusedFiles(files, song: s, now: now), ["OLD.WAV", "take-b.caf"])
        XCTAssertEqual(AudioCleanup.referencedFileNames(in: s), ["take-a.caf"])
    }
}

final class SnapTests: XCTestCase {
    func testSnap() {
        XCTAssertEqual(Snap.nearest(2.3, grid: 1), 2, accuracy: 1e-12)
        XCTAssertEqual(Snap.nearest(2.3, grid: nil), 2.3, accuracy: 1e-12)
        XCTAssertEqual(Snap.nearest(2.3, grid: 0), 2.3, accuracy: 1e-12)
        XCTAssertEqual(Snap.nearest(1.26, grid: 0.5), 1.5, accuracy: 1e-12)
        XCTAssertEqual(Snap.nearest(5.9, grid: 4), 4, accuracy: 1e-12)
        XCTAssertEqual(Snap.nearest(0.3, grid: 1.0 / 3.0), 1.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(Snap.down(1.99, grid: 0.5), 1.5, accuracy: 1e-12)
        XCTAssertEqual(Snap.down(2.0, grid: 0.5), 2.0, accuracy: 1e-12)
        XCTAssertEqual(Snap.up(2.01, grid: 0.5), 2.5, accuracy: 1e-12)
        XCTAssertEqual(Snap.up(2.0, grid: 0.5), 2.0, accuracy: 1e-12)
        XCTAssertEqual(Snap.position(-0.4, grid: 1), 0, accuracy: 1e-12)
        XCTAssertEqual(Snap.end(4.1, start: 4, grid: 1), 5, accuracy: 1e-12)
        XCTAssertEqual(Snap.end(7.2, start: 4, grid: 1), 7, accuracy: 1e-12)
        XCTAssertEqual(Snap.end(4.1, start: 4, grid: nil), 4.25, accuracy: 1e-12)
    }
}
