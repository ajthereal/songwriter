import Foundation

struct Note: Codable, Equatable, Identifiable {
    var id: UUID
    var pitch: Int
    /// Beats relative to the region start.
    var start: Double
    var length: Double
    var velocity: Int

    enum CodingKeys: String, CodingKey {
        case id, pitch, start, length, velocity
    }

    init(id: UUID = UUID(), pitch: Int, start: Double, length: Double, velocity: Int = 90) {
        self.id = id
        self.pitch = pitch
        self.start = start
        self.length = length
        self.velocity = velocity
    }
}

struct PedalEvent: Codable, Equatable {
    /// Beats relative to the region start.
    var beat: Double
    var down: Bool
}

struct Take: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    /// File name inside the project's audio folder.
    var fileName: String
    /// Seconds into the file at which the owning region's start lines up (latency already applied).
    var offset: Double
    /// Usable length in seconds.
    var duration: Double

    enum CodingKeys: String, CodingKey {
        case id, name, fileName, offset, duration
    }

    init(id: UUID = UUID(), name: String, fileName: String, offset: Double, duration: Double) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.offset = offset
        self.duration = duration
    }
}

enum RegionKind: String, Codable {
    case midi
    case audio
}

struct Region: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var kind: RegionKind
    var startBeat: Double
    var lengthBeats: Double
    var notes: [Note]
    var pedal: [PedalEvent]
    var takes: [Take]
    var activeTake: Int
    /// Extra seconds skipped in every take (set by trimming and splitting).
    var audioOffset: Double
    /// Which take plays in which part of the region (see Comp.swift). Empty: the active take plays throughout.
    var comp: [CompSegment]

    enum CodingKeys: String, CodingKey {
        case id, name, kind, startBeat, lengthBeats, notes, pedal, takes, activeTake, audioOffset, comp
    }

    init(id: UUID = UUID(), name: String, kind: RegionKind, startBeat: Double, lengthBeats: Double,
         notes: [Note] = [], pedal: [PedalEvent] = [], takes: [Take] = [], activeTake: Int = 0, audioOffset: Double = 0,
         comp: [CompSegment] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.startBeat = startBeat
        self.lengthBeats = lengthBeats
        self.notes = notes
        self.pedal = pedal
        self.takes = takes
        self.activeTake = activeTake
        self.audioOffset = audioOffset
        self.comp = comp
    }

    var endBeat: Double { startBeat + lengthBeats }

    var activeTakeValue: Take? {
        guard kind == .audio, takes.indices.contains(activeTake) else { return nil }
        return takes[activeTake]
    }

    /// A copy with fresh identifiers (used by duplicate / loop / split).
    func copyWithNewIDs() -> Region {
        var r = self
        r.id = UUID()
        r.notes = notes.map { n in
            var m = n
            m.id = UUID()
            return m
        }
        return r
    }
}

enum TrackKind: String, Codable {
    case audio
    case instrument
}

enum InstrumentKind: String, Codable, CaseIterable, Equatable {
    case grandPiano
    case ePiano
    case bass
    case drums
    case pad
    case strings

    var displayName: String {
        switch self {
        case .grandPiano: return "Grand Piano"
        case .ePiano: return "E-Piano"
        case .bass: return "Bass"
        case .drums: return "Drums"
        case .pad: return "Pad"
        case .strings: return "Strings"
        }
    }

    /// General MIDI program number in the bundled SoundFont.
    var program: Int {
        switch self {
        case .grandPiano: return 0
        case .ePiano: return 4
        case .bass: return 33
        case .drums: return 0
        case .pad: return 89
        case .strings: return 48
        }
    }

    var isDrums: Bool { self == .drums }

    var styles: [BandStyle] {
        switch self {
        case .grandPiano: return [.pianoBallad, .pianoPop, .pianoSustained]
        case .ePiano: return [.epPads, .epComp]
        case .bass: return [.bassRoots, .bassRootFive, .bassEighths]
        case .drums: return [.drumsBallad, .drumsPop, .drumsHalfTime, .drumsOff]
        case .pad, .strings: return [.padSustained]
        }
    }

    var defaultStyle: BandStyle { styles[0] }

    var defaultColor: TrackColorKey {
        switch self {
        case .grandPiano: return .piano
        case .ePiano: return .ePiano
        case .bass: return .bass
        case .drums: return .drums
        case .pad: return .ePiano
        case .strings: return .audio2
        }
    }
}

enum BandStyle: String, Codable, CaseIterable, Equatable {
    case pianoBallad
    case pianoPop
    case pianoSustained
    case epPads
    case epComp
    case bassRoots
    case bassRootFive
    case bassEighths
    case drumsBallad
    case drumsPop
    case drumsHalfTime
    case drumsOff
    case padSustained

    var displayName: String {
        switch self {
        case .pianoBallad: return "Ballad comp"
        case .pianoPop: return "Pop eighths"
        case .pianoSustained: return "Sustained"
        case .epPads: return "Pads"
        case .epComp: return "Comp"
        case .bassRoots: return "Roots"
        case .bassRootFive: return "Root-five"
        case .bassEighths: return "Eighths"
        case .drumsBallad: return "Ballad"
        case .drumsPop: return "Pop"
        case .drumsHalfTime: return "Half-time"
        case .drumsOff: return "Off"
        case .padSustained: return "Sustained"
        }
    }
}

enum TrackColorKey: String, Codable, CaseIterable, Equatable {
    case vocal
    case audio2
    case piano
    case ePiano
    case bass
    case drums

    var displayName: String {
        switch self {
        case .vocal: return "Blue"
        case .audio2: return "Slate"
        case .piano: return "Amber"
        case .ePiano: return "Violet"
        case .bass: return "Green"
        case .drums: return "Red"
        }
    }
}

struct Track: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var kind: TrackKind
    var instrument: InstrumentKind
    var colorKey: TrackColorKey
    /// 0...1, 0.8 is the default.
    var volume: Double
    /// -1...1
    var pan: Double
    var muted: Bool
    var solo: Bool
    var follow: Bool
    var style: BandStyle
    var regions: [Region]
    var vocalChain: Bool
    var reverbAmount: Double

    enum CodingKeys: String, CodingKey {
        case id, name, kind, instrument, colorKey, volume, pan, muted, solo, follow, style, regions, vocalChain, reverbAmount
    }

    init(id: UUID = UUID(), name: String, kind: TrackKind, instrument: InstrumentKind = .grandPiano,
         colorKey: TrackColorKey? = nil, volume: Double = 0.8, pan: Double = 0, muted: Bool = false, solo: Bool = false,
         follow: Bool = false, style: BandStyle? = nil, regions: [Region] = [], vocalChain: Bool = true, reverbAmount: Double = 0.2) {
        self.id = id
        self.name = name
        self.kind = kind
        self.instrument = instrument
        self.colorKey = colorKey ?? (kind == .audio ? .vocal : instrument.defaultColor)
        self.volume = volume
        self.pan = pan
        self.muted = muted
        self.solo = solo
        self.follow = follow
        self.style = style ?? instrument.defaultStyle
        self.regions = regions
        self.vocalChain = vocalChain
        self.reverbAmount = reverbAmount
    }

    var instrumentLabel: String {
        switch kind {
        case .audio: return "Audio"
        case .instrument: return instrument.displayName
        }
    }
}

struct SongSection: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var letter: String
    var startBar: Int
    var lengthBars: Int
    var lyrics: String

    enum CodingKeys: String, CodingKey {
        case id, name, letter, startBar, lengthBars, lyrics
    }

    init(id: UUID = UUID(), name: String, letter: String, startBar: Int = 0, lengthBars: Int, lyrics: String = "") {
        self.id = id
        self.name = name
        self.letter = letter
        self.startBar = startBar
        self.lengthBars = lengthBars
        self.lyrics = lyrics
    }

    var endBar: Int { startBar + lengthBars }
}

struct ChordEvent: Codable, Equatable, Identifiable {
    var id: UUID
    /// Absolute beat position (bar start or half bar).
    var startBeat: Double
    var chord: Chord

    enum CodingKeys: String, CodingKey {
        case id, startBeat, chord
    }

    init(id: UUID = UUID(), startBeat: Double, chord: Chord) {
        self.id = id
        self.startBeat = startBeat
        self.chord = chord
    }
}

struct CycleRange: Codable, Equatable {
    var startBar: Int
    var endBar: Int
}

struct Song: Codable, Equatable, Identifiable {
    static let currentVersion = 1

    var version: Int
    var id: UUID
    var title: String
    var tempo: Double
    var key: SongKey
    var timeSignature: TimeSignature
    var sections: [SongSection]
    var chords: [ChordEvent]
    var tracks: [Track]
    var cycle: CycleRange

    enum CodingKeys: String, CodingKey {
        case version, id, title, tempo, key, timeSignature, sections, chords, tracks, cycle
    }

    init(id: UUID = UUID(), title: String = "Untitled Song", tempo: Double = 90, key: SongKey = SongKey(root: 0),
         timeSignature: TimeSignature = .fourFour, sections: [SongSection] = [], chords: [ChordEvent] = [],
         tracks: [Track] = [], cycle: CycleRange = CycleRange(startBar: 0, endBar: 4)) {
        self.version = Song.currentVersion
        self.id = id
        self.title = title
        self.tempo = tempo
        self.key = key
        self.timeSignature = timeSignature
        self.sections = sections
        self.chords = chords
        self.tracks = tracks
        self.cycle = cycle
    }
}

/// Reads and writes a song as JSON with a schema version check.
enum SongCodec {
    enum CodecError: Error, Equatable {
        case unsupportedVersion(Int)
        case unreadable
    }

    static func encode(_ song: Song) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(song)
    }

    static func decode(_ data: Data) throws -> Song {
        struct VersionProbe: Decodable { var version: Int }
        let decoder = JSONDecoder()
        guard let probe = try? decoder.decode(VersionProbe.self, from: data) else { throw CodecError.unreadable }
        if probe.version > Song.currentVersion || probe.version < 1 { throw CodecError.unsupportedVersion(probe.version) }
        let song: Song
        do {
            song = try decoder.decode(Song.self, from: data)
        } catch {
            throw CodecError.unreadable
        }
        return migrate(song, from: probe.version)
    }

    /// Upgrades a song read from an older schema version to `Song.currentVersion`.
    /// Add one case per schema change; each case falls through to the next newer one.
    static func migrate(_ song: Song, from version: Int) -> Song {
        var s = song
        var v = version
        while v < Song.currentVersion {
            switch v {
            // case 1: (v1 -> v2 changes go here)
            default:
                break
            }
            v += 1
        }
        s.version = Song.currentVersion
        return s
    }
}

// MARK: - Tolerant decoding
//
// Every type decodes missing non-essential fields with a default, so files written before a field
// existed still open. Encoding stays synthesized (same keys as before), so files remain compatible.

extension KeyedDecodingContainer {
    /// The value for `key`, or `fallback` when the key is missing or null. A present but malformed value still throws.
    func value<T: Decodable>(_ key: Key, or fallback: @autoclosure () -> T) throws -> T {
        if let v = try decodeIfPresent(T.self, forKey: key) { return v }
        return fallback()
    }

    /// Like `value(_:or:)` but also falls back when the value cannot be read (e.g. an enum case this version does not know).
    func lenientValue<T: Decodable>(_ key: Key, or fallback: @autoclosure () -> T) -> T {
        if let v = try? decodeIfPresent(T.self, forKey: key) { return v }
        return fallback()
    }
}

extension Note {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        pitch = try c.decode(Int.self, forKey: .pitch)
        start = try c.decode(Double.self, forKey: .start)
        length = try c.decode(Double.self, forKey: .length)
        velocity = try c.value(.velocity, or: 90)
    }
}

extension Take {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        name = try c.value(.name, or: "Take")
        fileName = try c.decode(String.self, forKey: .fileName)
        offset = try c.value(.offset, or: 0.0)
        duration = try c.decode(Double.self, forKey: .duration)
    }
}

extension Region {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        name = try c.value(.name, or: "Region")
        kind = try c.decode(RegionKind.self, forKey: .kind)
        startBeat = try c.decode(Double.self, forKey: .startBeat)
        lengthBeats = try c.decode(Double.self, forKey: .lengthBeats)
        notes = try c.value(.notes, or: [Note]())
        pedal = try c.value(.pedal, or: [PedalEvent]())
        takes = try c.value(.takes, or: [Take]())
        activeTake = try c.value(.activeTake, or: 0)
        audioOffset = try c.value(.audioOffset, or: 0.0)
        // A comp this version cannot read is dropped (the active take plays) rather than failing the whole song.
        comp = c.lenientValue(.comp, or: [CompSegment]())
    }
}

extension Track {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(TrackKind.self, forKey: .kind)
        let instrument = c.lenientValue(.instrument, or: InstrumentKind.grandPiano)
        self.id = try c.value(.id, or: UUID())
        self.name = try c.value(.name, or: kind == .audio ? "Audio" : instrument.displayName)
        self.kind = kind
        self.instrument = instrument
        self.colorKey = c.lenientValue(.colorKey, or: kind == .audio ? TrackColorKey.vocal : instrument.defaultColor)
        self.volume = try c.value(.volume, or: 0.8)
        self.pan = try c.value(.pan, or: 0.0)
        self.muted = try c.value(.muted, or: false)
        self.solo = try c.value(.solo, or: false)
        self.follow = try c.value(.follow, or: false)
        self.style = c.lenientValue(.style, or: instrument.defaultStyle)
        self.regions = try c.value(.regions, or: [Region]())
        self.vocalChain = try c.value(.vocalChain, or: true)
        self.reverbAmount = try c.value(.reverbAmount, or: 0.2)
    }
}

extension SongSection {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        name = try c.value(.name, or: "Section")
        letter = try c.value(.letter, or: "")
        let bar: Int = try c.value(.startBar, or: 0)
        let bars: Int = try c.decode(Int.self, forKey: .lengthBars)
        startBar = max(0, bar)
        lengthBars = max(1, bars)
        lyrics = try c.value(.lyrics, or: "")
    }
}

extension ChordEvent {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, or: UUID())
        startBeat = try c.decode(Double.self, forKey: .startBeat)
        chord = try c.decode(Chord.self, forKey: .chord)
    }
}

extension Song {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.value(.title, or: "Untitled Song")
        let t = try c.value(.tempo, or: 90.0)
        tempo = (t.isFinite && t > 0) ? t : 90
        key = try c.value(.key, or: SongKey(root: 0))
        timeSignature = try c.value(.timeSignature, or: TimeSignature.fourFour)
        sections = try c.value(.sections, or: [SongSection]())
        chords = try c.value(.chords, or: [ChordEvent]())
        tracks = try c.value(.tracks, or: [Track]())
        cycle = try c.value(.cycle, or: CycleRange(startBar: 0, endBar: 4))
    }
}
