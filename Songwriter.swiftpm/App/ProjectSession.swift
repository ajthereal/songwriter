import SwiftUI
import Combine

enum ViewMode: String, CaseIterable, Identifiable {
    case tracks = "Tracks"
    case chart = "Chart"
    case lyrics = "Lyrics"
    var id: String { rawValue }
}

enum ActiveSheet: Identifiable, Equatable {
    case tempo
    case sections
    case bounce
    case settings
    case track(UUID)
    case chord(Double)
    case addTrack

    var id: String {
        switch self {
        case .tempo: return "tempo"
        case .sections: return "sections"
        case .bounce: return "bounce"
        case .settings: return "settings"
        case .track(let u): return "track-\(u.uuidString)"
        case .chord(let b): return "chord-\(b)"
        case .addTrack: return "addTrack"
        }
    }
}

final class MeterModel: ObservableObject {
    @Published var level: Float = 0
}

/// The transport position shown while playing. Kept apart from the session so the bar counter ticking
/// does not make every view that observes the session (timeline lanes, ruler, headers) render again.
final class TransportModel: ObservableObject {
    /// The bar under the playhead while playing (0-based, -1 during a count-in).
    @Published var playingBar = 0
}

/// Remembers generated follow-chords parts so the timeline and the piano roll do not run the band
/// generator on every draw. A part is reused while its inputs (chords, sections without their lyrics,
/// time signature, song length, instrument and style) are the same. Main thread only.
final class BandPartCache {
    private struct Key: Equatable {
        var chords: [ChordEvent]
        var sections: [SongSection]
        var timeSignature: TimeSignature
        var totalBars: Int
        var instrument: InstrumentKind
        var style: BandStyle
    }

    private var entries: [(key: Key, notes: [AbsNote])] = []
    private let limit = 24

    func notes(song: Song, instrument: InstrumentKind, style: BandStyle) -> [AbsNote] {
        let key = Key(chords: song.chords,
                      sections: song.sections.map { var s = $0; s.lyrics = ""; return s },
                      timeSignature: song.timeSignature,
                      totalBars: song.totalBars,
                      instrument: instrument,
                      style: style)
        if let i = entries.firstIndex(where: { $0.key == key }) {
            let hit = entries.remove(at: i)
            entries.append(hit)
            return hit.notes
        }
        let notes = BandGenerator.generate(song: song, instrument: instrument, style: style)
        entries.append((key, notes))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        return notes
    }
}

/// Thread-safe weak reference to the current engine, for MIDI callbacks on the CoreMIDI thread.
private final class EngineRef {
    private let lock = NSLock()
    private weak var value: AudioEngine?
    func set(_ e: AudioEngine?) { lock.sync { value = e } }
    func get() -> AudioEngine? { lock.sync { value } }
}

/// Everything about the open project: the song, selection, transport, undo and autosave.
final class ProjectSession: ObservableObject, Identifiable {
    let projectID: UUID
    var id: UUID { projectID }
    let store = ProjectStore.shared
    let settings = AppSettings.shared
    /// Replaced only when the media services were reset.
    private(set) var engine: AudioEngine
    let meter = MeterModel()
    let transport = TransportModel()
    let bandCache = BandPartCache()

    @Published var song: Song {
        didSet {
            if song != oldValue { songDidChange(from: oldValue) }
        }
    }
    @Published var viewMode: ViewMode = .tracks
    @Published var selectedTrackID: UUID? {
        didSet { updateLiveTarget() }
    }
    @Published var selectedRegionID: UUID? {
        didSet { if selectedRegionID != nil && selectedFollowTrackID != nil { selectedFollowTrackID = nil } }
    }
    /// A generated (follow chords) part is selected; it has no region of its own.
    @Published var selectedFollowTrackID: UUID? {
        didSet { if selectedFollowTrackID != nil && selectedRegionID != nil { selectedRegionID = nil } }
    }
    @Published var snap: SnapMode
    @Published var pxPerBeat: CGFloat = 16
    @Published var followOn = true
    @Published var followPaused = false
    @Published var editorOpen = true
    @Published var armedTrackID: UUID?
    @Published var cycleOn = false {
        didSet { if cycleOn != oldValue { scheduleLoopUpdate() } }
    }
    @Published var isPlaying = false
    @Published var isRecording = false
    /// The bar under the playhead while playing; published by `transport`, not by the session.
    var playingBar: Int {
        get { transport.playingBar }
        set { if transport.playingBar != newValue { transport.playingBar = newValue } }
    }
    @Published var stoppedBeat: Double = 0
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var showMicDenied = false
    @Published var midiSourceCount = 0
    @Published var sheet: ActiveSheet?
    @Published var rollPxPerBeat: CGFloat = 72
    /// Height of one piano-roll row (vertical zoom).
    @Published var rollRowHeight: CGFloat = 18
    @Published var showKeyboard = false
    @Published var showChordPad = true
    @Published var recordStartBeat: Double = 0
    /// The take (or comp) being heard on its own from the Takes editor, while it plays.
    @Published var auditioning: Audition?
    /// Regions whose comp is being rendered into a new take.
    @Published var flatteningRegions = Set<UUID>()
    /// Where the playhead goes back to when an audition ends.
    private var auditionReturnBeat: Double = 0

    private var undoStack = UndoStack<Song>(limit: 100)
    /// The song as it was when the open gesture began (nil when no gesture is open).
    private var gestureStart: Song?
    /// Coalescing of continuous edits (sliders, typing): one undo step per burst with the same key.
    private var coalesceKey: String?
    private var coalesceTime = Date.distantPast
    private static let coalesceWindow: TimeInterval = 1.0
    private var tempoDragging = false
    private var engineUpdateItem: DispatchWorkItem?
    private var loopUpdateItem: DispatchWorkItem?
    /// Increases with every play / record / stop request. Stop results carrying an older number are stale:
    /// they never change the transport state, but a take they carry is still committed.
    private var transportGen = 0
    private var closing = false
    /// The app's engine is stopped so the latency test has the microphone (see `suspendAudio`).
    private(set) var audioSuspended = false
    private var closeWaiters: [() -> Void] = []
    private let engineRef = EngineRef()
    private let saveQueue = DispatchQueue(label: "com.ajthereal.songwriter.save", qos: .utility)
    private let saveSubject = PassthroughSubject<Void, Never>()
    private var cancellables = Set<AnyCancellable>()
    private var timer: Timer?
    private var lastLiveInstrumentTrack: UUID?

    init(song: Song) {
        self.song = song
        projectID = song.id
        snap = AppSettings.shared.defaultSnap
        let savedZoom = UserDefaults.standard.double(forKey: "zoomPxPerBar.\(song.id.uuidString)")
        let barPx = savedZoom > 0 ? CGFloat(savedZoom) : ProjectSession.defaultBarPx
        pxPerBeat = min(ProjectSession.maxBarPx, max(ProjectSession.minBarPx, barPx)) / CGFloat(max(1, song.beatsPerBar))
        engine = AudioEngine(projectAudioDir: ProjectStore.shared.audioDir(song.id))
        selectedTrackID = song.tracks.first(where: { $0.kind == .instrument })?.id ?? song.tracks.first?.id
        lastLiveInstrumentTrack = song.tracks.first(where: { $0.kind == .instrument })?.id

        installEngine(engine)
        updateLiveTarget()

        saveSubject
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.saveNow() }
            .store(in: &cancellables)
        settings.$softwareMonitoring
            .sink { [weak self] on in self?.engine.setSoftwareMonitoring(on) }
            .store(in: &cancellables)
        settings.$inputChannel
            .sink { [weak self] ch in self?.engine.setInputChannel(ch) }
            .store(in: &cancellables)

        let midi = MIDIInput.shared
        let ref = engineRef
        midi.onNoteOn = { p, v, t in ref.get()?.liveNoteOn(p, velocity: v, hostTime: t) }
        midi.onNoteOff = { p, t in ref.get()?.liveNoteOff(p, hostTime: t) }
        midi.onSustain = { d, t in ref.get()?.liveSustain(d, hostTime: t) }
        midi.onSourcesChanged = { [weak self] n in self?.midiSourceCount = n }
        midi.start()
        midiSourceCount = midi.sourceCount

        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.tickUI() }

        // Recordings no take uses any more (deleted regions, discarded takes) are removed when the project
        // opens, before any edit exists that an undo could bring back. Runs on the save queue so it never
        // races a save.
        let store = self.store
        let pid = projectID
        saveQueue.async { store.cleanUnusedAudio(projectID: pid) }
    }

    deinit {
        timer?.invalidate()
    }

    // MARK: - Lifecycle

    /// Closes the project. A take that is being recorded is stopped, written, committed and saved first;
    /// `completion` runs on the main thread when everything is done.
    func close(completion: (() -> Void)? = nil) {
        if let c = completion { closeWaiters.append(c) }
        if closing { return }
        closing = true
        timer?.invalidate()
        timer = nil
        loopUpdateItem?.cancel()
        engineUpdateItem?.cancel()
        commitOpenGesture()
        let midi = MIDIInput.shared
        midi.onNoteOn = nil
        midi.onNoteOff = nil
        midi.onSustain = nil
        midi.onSourcesChanged = nil
        engineRef.set(nil)
        transportGen += 1
        isPlaying = false
        isRecording = false
        engine.finishAll { result in
            if let r = result, r.hasRecording { self.commitRecording(r) }
            self.saveNow(synchronous: true)
            // The undo history ends with the session, so files the saved song no longer uses can go.
            let store = self.store
            let pid = self.projectID
            self.saveQueue.async { store.cleanUnusedAudio(projectID: pid) }
            self.engine.shutdown()
            self.cancellables.removeAll()
            let waiters = self.closeWaiters
            self.closeWaiters = []
            for w in waiters { w() }
        }
    }

    func interrupted() {
        if isPlaying { stop() }
        saveNow(synchronous: true)
    }

    /// The interruption (call, other app) has ended: get the engine running again.
    func interruptionEnded() {
        guard !closing else { return }
        engine.resumeAfterInterruption()
    }

    /// Stops playback, removes the input tap and stops the app's audio engine so another engine (the latency
    /// test) has the microphone alone. Never call it while recording (callers check). Calling it again before
    /// `resumeAudio` does nothing more. `completion` runs on the main thread once the engine has stopped; it is
    /// not called when the project is closing.
    func suspendAudio(completion: (() -> Void)? = nil) {
        guard !closing else { return }
        if isRecording { return }
        if isPlaying { stop() }
        if audioSuspended {
            if let c = completion { engine.suspend(completion: c) }    // runs after the first suspend finished
            return
        }
        audioSuspended = true
        engine.suspend(completion: completion)
    }

    /// Starts the app's engine again after `suspendAudio` and reconnects the armed input and its meter.
    /// Does nothing when the audio is not suspended, so it is safe to call more than once.
    func resumeAudio() {
        guard audioSuspended else { return }
        audioSuspended = false
        guard !closing else { return }
        engine.resume()
    }

    /// Headphones, a microphone or an interface were plugged in or out.
    func audioRouteChanged() {
        guard !closing else { return }
        engine.audioRouteChanged()
    }

    /// The media services were reset: every audio object is invalid, so a fresh engine is built.
    /// A take that was being recorded is committed with whatever was written.
    func audioSystemWasReset() {
        guard !closing else { return }
        let old = engine
        transportGen += 1
        isPlaying = false
        isRecording = false
        playingBar = 0
        engineRef.set(nil)
        old.abandonAfterMediaReset { [weak self] result in
            guard let self = self, !self.closing else { return }
            if let r = result, r.hasRecording { self.commitRecording(r) }
            let fresh = AudioEngine(projectAudioDir: self.audioDir)
            // The latency test may still be running: the new engine waits for `resumeAudio` too.
            if self.audioSuspended { fresh.suspend() }
            self.installEngine(fresh)
            if let t = self.armedTrack, t.kind == .audio {
                self.engine.armInput(true) { [weak self] message in
                    if let m = message {
                        ErrorCenter.post(m)
                        self?.armedTrackID = nil
                    }
                }
            }
        }
    }

    /// Connects an engine to this session and gives it the current song and settings.
    private func installEngine(_ e: AudioEngine) {
        engine = e
        engineRef.set(e)
        e.onStopped = { [weak self] result in self?.handleStopped(result) }
        e.setInputChannel(settings.inputChannel)
        e.update(song: song)
        e.setSoftwareMonitoring(settings.softwareMonitoring)
        e.setLiveTarget(trackID: lastLiveInstrumentTrack)
    }

    private func tickUI() {
        if isPlaying {
            if let beat = engine.currentBeat() {
                let bar = beat < 0 ? -1 : song.barIndex(atBeat: beat)
                if bar != playingBar { playingBar = bar }
            }
        }
        if armedTrack?.kind == .audio || isRecording {
            meter.level = engine.inputLevel
        } else if meter.level != 0 {
            meter.level = 0
        }
    }

    // MARK: - Derived

    var armedTrack: Track? {
        guard let id = armedTrackID else { return nil }
        return song.tracks.first { $0.id == id }
    }

    var selectedTrack: Track? {
        guard let id = selectedTrackID else { return nil }
        return song.tracks.first { $0.id == id }
    }

    func selectRegion(trackID: UUID, regionID: UUID) {
        selectedTrackID = trackID
        selectedRegionID = regionID
        editorOpen = true
    }

    func selectFollowPart(trackID: UUID) {
        selectedTrackID = trackID
        selectedFollowTrackID = trackID
        editorOpen = true
    }

    func clearRegionSelection(trackID: UUID? = nil) {
        if let t = trackID { selectedTrackID = t }
        selectedRegionID = nil
        selectedFollowTrackID = nil
    }

    /// The track whose generated part is selected, if it still follows the chords.
    var selectedFollowTrack: Track? {
        guard let id = selectedFollowTrackID,
              let t = song.tracks.first(where: { $0.id == id }),
              t.kind == .instrument, t.follow else { return nil }
        return t
    }

    /// The generated part of a follow-chords track (cached).
    func followNotes(for track: Track) -> [AbsNote] {
        bandCache.notes(song: song, instrument: track.instrument, style: track.style)
    }

    var selectedRegion: (track: Track, region: Region)? {
        guard let rid = selectedRegionID else { return nil }
        for t in song.tracks {
            if let r = t.regions.first(where: { $0.id == rid }) { return (t, r) }
        }
        return nil
    }

    /// The beat to show: live position while playing, otherwise where the playhead was left.
    func displayBeat() -> Double {
        engine.currentBeat() ?? stoppedBeat
    }

    // MARK: - Editing

    private func songDidChange(from old: Song) {
        if closing { return }
        saveSubject.send()
        scheduleEngineUpdate()
        if song.cycleBeatRange != old.cycleBeatRange { scheduleLoopUpdate() }
    }

    private func scheduleEngineUpdate() {
        engineUpdateItem?.cancel()
        if closing { return }
        let snapshot = song
        let item = DispatchWorkItem { [weak self] in self?.engine.update(song: snapshot) }
        engineUpdateItem = item
        // While the tempo slider is dragged the engine (and playback) follows only when the drag pauses or ends.
        DispatchQueue.main.asyncAfter(deadline: .now() + (tempoDragging ? 0.6 : 0.03), execute: item)
    }

    /// Tells a playing engine about the cycle (debounced so a cycle drag does not restart playback each step).
    private func scheduleLoopUpdate() {
        loopUpdateItem?.cancel()
        if closing { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isPlaying, !self.isRecording, self.auditioning == nil else { return }
            self.engine.setLoop(self.cycleOn ? self.song.cycleBeatRange : nil)
        }
        loopUpdateItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    private func refreshUndoFlags() {
        canUndo = undoStack.canUndo
        canRedo = undoStack.canRedo
    }

    /// Applies an edit that can be undone. An edit that changes nothing records no undo step.
    func edit(_ action: (inout Song) -> Void) {
        commitOpenGesture()
        coalesceKey = nil
        var s = song
        action(&s)
        guard s != song else { return }
        undoStack.record(song)
        song = s
        refreshUndoFlags()
    }

    /// Applies an edit from a continuous control (slider, text field, stepper held down).
    /// Edits with the same key that follow each other within a second become one undo step.
    /// Inside an open gesture they belong to the gesture's undo step.
    func editCoalesced(_ key: String, _ action: (inout Song) -> Void) {
        var s = song
        action(&s)
        guard s != song else { return }
        let now = Date()
        if gestureStart == nil && (coalesceKey != key || now.timeIntervalSince(coalesceTime) > ProjectSession.coalesceWindow) {
            undoStack.record(song)
        }
        coalesceKey = key
        coalesceTime = now
        song = s
        refreshUndoFlags()
    }

    /// Applies an edit without recording undo (used while a gesture is in progress).
    func mutate(_ action: (inout Song) -> Void) {
        var s = song
        action(&s)
        song = s
    }

    /// Starts a drag: the whole gesture becomes one undo step (recorded at endGesture, only if something
    /// changed). A gesture that was left open (its end never arrived) is committed first.
    func beginGesture() {
        commitOpenGesture()
        coalesceKey = nil
        gestureStart = song
    }

    /// Ends the drag and records its undo step.
    func endGesture() {
        commitOpenGesture()
    }

    /// Abandons the drag: the song goes back to how it was at beginGesture, with no undo step.
    func cancelGesture() {
        guard let start = gestureStart else { return }
        gestureStart = nil
        tempoDragging = false
        if song != start { song = start }
        scheduleEngineUpdate()
    }

    private func commitOpenGesture() {
        guard let start = gestureStart else { return }
        gestureStart = nil
        if tempoDragging {
            tempoDragging = false
            scheduleEngineUpdate()
        }
        if song != start {
            undoStack.record(start)
            refreshUndoFlags()
        }
    }

    func undo() {
        commitOpenGesture()
        coalesceKey = nil
        guard let previous = undoStack.undo(current: song) else { return }
        song = previous
        refreshUndoFlags()
        validateSelection()
    }

    func redo() {
        commitOpenGesture()
        coalesceKey = nil
        guard let next = undoStack.redo(current: song) else { return }
        song = next
        refreshUndoFlags()
        validateSelection()
    }

    private func validateSelection() {
        if let t = selectedTrackID, !song.tracks.contains(where: { $0.id == t }) { selectedTrackID = song.tracks.first?.id }
        if let a = armedTrackID, !song.tracks.contains(where: { $0.id == a }) { armedTrackID = nil }
        if selectedRegion == nil { selectedRegionID = nil }
        if selectedFollowTrack == nil { selectedFollowTrackID = nil }
    }

    func updateRegion(trackID: UUID, regionID: UUID, undo: Bool = true, _ action: (inout Region) -> Void) {
        let apply: (inout Song) -> Void = { s in
            guard let ti = s.tracks.firstIndex(where: { $0.id == trackID }),
                  let ri = s.tracks[ti].regions.firstIndex(where: { $0.id == regionID }) else { return }
            action(&s.tracks[ti].regions[ri])
        }
        if undo { edit(apply) } else { mutate(apply) }
    }

    /// - Parameter coalesce: for continuous controls (name typing, volume, pan, reverb sliders): a short key
    ///   such as "volume"; a burst of changes with the same key on this track becomes one undo step.
    func updateTrack(_ id: UUID, undo: Bool = true, coalesce: String? = nil, _ action: (inout Track) -> Void) {
        let apply: (inout Song) -> Void = { s in
            guard let ti = s.tracks.firstIndex(where: { $0.id == id }) else { return }
            action(&s.tracks[ti])
        }
        if let key = coalesce {
            editCoalesced("track-\(id.uuidString)-\(key)", apply)
        } else if undo {
            edit(apply)
        } else {
            mutate(apply)
        }
    }

    /// Renames a section (name and/or letter) as an undoable edit; typing is coalesced into one undo step.
    func renameSection(id: UUID, name: String, letter: String? = nil) {
        editCoalesced("section-\(id.uuidString)") { $0.renameSection(id: id, name: name, letter: letter) }
    }

    // MARK: - Tempo

    static let tempoRange: ClosedRange<Double> = 40...240

    /// One undoable tempo change (text field, stepper). Repeated changes within a second are one undo step.
    /// Playback keeps going at the new tempo. Values outside 40-240 are clamped with a message.
    func setTempo(_ bpm: Double) {
        guard bpm.isFinite else {
            ErrorCenter.post("Tempo must be a number between 40 and 240.", warning: true)
            return
        }
        if isRecording {
            ErrorCenter.post("Stop recording before changing the tempo.", warning: true)
            return
        }
        let t = min(ProjectSession.tempoRange.upperBound, max(ProjectSession.tempoRange.lowerBound, bpm))
        if t != bpm { ErrorCenter.post("Tempo is limited to 40 to 240 bpm.", warning: true) }
        editCoalesced("tempo") { $0.setTempo(t) }
    }

    /// Call when the tempo slider starts moving (Slider onEditingChanged true).
    func beginTempoDrag() {
        if isRecording {
            ErrorCenter.post("Stop recording before changing the tempo.", warning: true)
            return
        }
        beginGesture()
        tempoDragging = true
    }

    /// Call for every slider value. During a drag the song updates at once, playback follows at the end.
    func dragTempo(_ bpm: Double) {
        guard tempoDragging else {
            if !isRecording { setTempo(bpm) }
            return
        }
        guard bpm.isFinite else { return }
        let t = min(ProjectSession.tempoRange.upperBound, max(ProjectSession.tempoRange.lowerBound, bpm))
        mutate { $0.setTempo(t) }
    }

    /// Call when the slider is released (Slider onEditingChanged false): one undo step, playback follows.
    func endTempoDrag() {
        endGesture()
    }

    // MARK: - Tracks

    func addTrack(kind: TrackKind, instrument: InstrumentKind) {
        if song.tracks.count >= 16 {
            ErrorCenter.post("A song can have up to 16 tracks. Delete a track before adding another.")
            return
        }
        var name = kind == .audio ? "Audio" : instrument.displayName
        let existing = song.tracks.filter { $0.name == name || $0.name.hasPrefix(name + " ") }.count
        if existing > 0 { name += " \(existing + 1)" }
        var colorKey: TrackColorKey? = nil
        if kind == .audio {
            colorKey = song.tracks.contains(where: { $0.kind == .audio }) ? .audio2 : .vocal
        }
        let t = Track(name: name, kind: kind, instrument: instrument, colorKey: colorKey,
                      follow: kind == .instrument && instrument != .grandPiano && instrument != .ePiano ? true : false)
        edit { $0.tracks.append(t) }
        selectedTrackID = t.id
    }

    func deleteTrack(_ id: UUID) {
        edit { $0.tracks.removeAll { $0.id == id } }
        validateSelection()
    }

    func toggleMute(_ id: UUID) { updateTrack(id) { $0.muted.toggle() } }
    func toggleSolo(_ id: UUID) { updateTrack(id) { $0.solo.toggle() } }

    func toggleArm(_ id: UUID) {
        guard let t = song.tracks.first(where: { $0.id == id }) else { return }
        if armedTrackID == id {
            armedTrackID = nil
            engine.armInput(false)
            return
        }
        if t.kind == .audio {
            let session = AudioSessionManager.shared
            switch session.micState {
            case .denied:
                showMicDenied = true
                return
            case .undetermined:
                session.requestMic { [weak self] granted in
                    guard let self = self else { return }
                    if granted { self.arm(t) } else { self.showMicDenied = true }
                }
                return
            case .granted:
                break
            }
        }
        arm(t)
    }

    private func arm(_ t: Track) {
        armedTrackID = t.id
        selectedTrackID = t.id
        if t.kind == .audio {
            warnBluetoothOnce()
            engine.armInput(true) { [weak self] message in
                if let m = message {
                    ErrorCenter.post(m)
                    self?.armedTrackID = nil
                }
            }
        } else {
            engine.armInput(false)
        }
    }

    private func warnBluetoothOnce() {
        if AudioSessionManager.shared.isBluetoothOutput && !settings.bluetoothWarningShown {
            settings.bluetoothWarningShown = true
            ErrorCenter.post("Bluetooth headphones add delay. Use wired headphones or your interface for recording.", warning: true)
        }
    }

    private func updateLiveTarget() {
        if let t = selectedTrack, t.kind == .instrument {
            lastLiveInstrumentTrack = t.id
        }
        engine.setLiveTarget(trackID: lastLiveInstrumentTrack)
    }

    // MARK: - Zoom

    static let defaultBarPx: CGFloat = 64
    static let minBarPx: CGFloat = 24
    static let maxBarPx: CGFloat = 400

    var pxPerBar: CGFloat { pxPerBeat * CGFloat(max(1, song.beatsPerBar)) }

    /// Sets the zoom in points per bar (clamped) and remembers it for this project.
    func setZoom(pxPerBar bar: CGFloat) {
        let clamped = min(ProjectSession.maxBarPx, max(ProjectSession.minBarPx, bar))
        pxPerBeat = clamped / CGFloat(max(1, song.beatsPerBar))
        UserDefaults.standard.set(Double(clamped), forKey: "zoomPxPerBar.\(projectID.uuidString)")
    }

    // MARK: - Transport

    func play() {
        if isPlaying || closing { return }
        var from = max(0, stoppedBeat)
        let range: ClosedRange<Double>? = cycleOn ? song.cycleBeatRange : nil
        if let r = range, from < r.lowerBound || from >= r.upperBound { from = r.lowerBound }
        if range == nil && from >= song.lengthBeats - 0.01 { from = 0 }
        var req = PlayRequest(fromBeat: from, cycle: range, countInBeats: 0, clickEnabled: settings.clickOn,
                              clickVolume: Float(settings.metronomeVolume), recordAudioTrack: nil, recordMIDI: false,
                              latencySeconds: 0)
        transportGen += 1
        req.generation = transportGen
        recordStartBeat = from
        followPaused = false
        auditioning = nil
        isPlaying = true
        engine.play(req)
    }

    /// Stops at once: the UI state changes now, so Play right after Stop is never lost.
    /// A take being recorded is committed when the engine has written it.
    func stop() {
        guard isPlaying else { return }
        let wasRecording = isRecording
        let beat = engine.currentBeat()
        transportGen += 1
        isPlaying = false
        isRecording = false
        playingBar = 0
        if wasRecording {
            stoppedBeat = max(0, recordStartBeat)
        } else if auditioning != nil {
            stoppedBeat = auditionReturnBeat
        } else if let b = beat {
            stoppedBeat = max(0, b)
        }
        auditioning = nil
        engine.stop()
    }

    func togglePlay() {
        if isPlaying { stop() } else { play() }
    }

    func rewind() {
        if isPlaying {
            guard !isRecording else { return }
            stop()
        }
        stoppedBeat = cycleOn ? song.cycleBeatRange.lowerBound : 0
    }

    func setPlayhead(_ beat: Double) {
        let b = max(0, beat)
        if isPlaying {
            guard !isRecording else { return }
            let range: ClosedRange<Double>? = cycleOn ? song.cycleBeatRange : nil
            var req = PlayRequest(fromBeat: b, cycle: range, countInBeats: 0, clickEnabled: settings.clickOn,
                                  clickVolume: Float(settings.metronomeVolume), recordAudioTrack: nil, recordMIDI: false,
                                  latencySeconds: 0)
            transportGen += 1
            req.generation = transportGen
            // Moving the playhead during an audition goes back to normal playback from there.
            auditioning = nil
            engine.play(req)
        } else {
            stoppedBeat = b
        }
    }

    func toggleRecord() {
        if isRecording {
            stop()
            return
        }
        if closing { return }
        guard let t = armedTrack else {
            ErrorCenter.post("Arm a track first: tap the circle on a track header, then press Record.", warning: true)
            return
        }
        if isPlaying { stop() }
        if t.kind == .audio {
            switch AudioSessionManager.shared.micState {
            case .denied:
                showMicDenied = true
                return
            case .undetermined:
                AudioSessionManager.shared.requestMic { [weak self] granted in
                    guard let self = self else { return }
                    if granted { self.startRecording(t) } else { self.showMicDenied = true }
                }
                return
            case .granted:
                break
            }
        }
        startRecording(t)
    }

    private func startRecording(_ t: Track) {
        if isPlaying || closing { return }
        warnBluetoothOnce()
        let bpb = song.beatsPerBar
        var from = Double(song.barIndex(atBeat: stoppedBeat + bpb * 0.5 - 0.0001)) * bpb
        if from < 0 { from = 0 }
        let range: ClosedRange<Double>? = cycleOn ? song.cycleBeatRange : nil
        if let r = range { from = r.lowerBound }
        let latency = AudioSessionManager.shared.effectiveLatency(overrideMs: settings.latencyOverrideMs)
        var req = PlayRequest(fromBeat: from, cycle: range, countInBeats: Double(settings.countInBars) * bpb,
                              clickEnabled: settings.clickOn, clickVolume: Float(settings.metronomeVolume),
                              recordAudioTrack: t.kind == .audio ? t.id : nil, recordMIDI: t.kind == .instrument,
                              latencySeconds: latency)
        transportGen += 1
        req.generation = transportGen
        req.recordTrackID = t.id
        recordStartBeat = from
        followPaused = false
        auditioning = nil
        isPlaying = true
        isRecording = true
        engine.play(req)
    }

    private func handleStopped(_ r: StopResult) {
        // Only the result of the latest request changes the transport (end of song, device change, errors).
        if r.generation == transportGen {
            isPlaying = false
            isRecording = false
            playingBar = 0
            if auditioning != nil {
                stoppedBeat = auditionReturnBeat
                auditioning = nil
            } else {
                stoppedBeat = r.hasRecording ? max(0, r.startBeat) : max(0, r.endBeat)
            }
        }
        // A take is always committed, even when the result is stale.
        if r.hasRecording { commitRecording(r) }
    }

    private func commitRecording(_ r: StopResult) {
        guard let trackID = r.recordTrackID ?? r.audioTrackID else { return }
        guard let track = song.tracks.first(where: { $0.id == trackID }) else {
            ErrorCenter.post("The recorded track was deleted, so the take was not kept.", warning: true)
            return
        }
        if r.wasRecordingAudio {
            if let failure = r.audioError {
                ErrorCenter.post("Recording problem: \(failure). The take may be incomplete.")
            }
            guard let audio = r.audio else {
                ErrorCenter.post("Nothing was recorded. Check that your microphone or interface is connected and not muted.")
                return
            }
            commitAudio(r, audio: audio, track: track)
        } else if r.recordedMIDI {
            commitMIDI(r, track: track)
        }
    }

    private func commitAudio(_ r: StopResult, audio: RecordedAudio, track: Track) {
        let spb = r.spb
        let leadIn = r.hostStart - audio.firstSampleHost
        let c = r.countInBeats
        var takes: [Take] = []
        var regionStart = r.startBeat
        var regionLength: Double
        var active = 0
        if let loop = r.loop {
            let length = loop.upperBound - loop.lowerBound
            let lastLen = max(0, r.endBeat - loop.lowerBound)
            let passes = max(1, r.passes)
            for k in 0..<passes {
                let isLast = k == passes - 1
                let passLen = isLast ? min(length, lastLen) : length
                if isLast && k > 0 && passLen < 0.5 { continue }
                let offset = max(0, leadIn + (c + Double(k) * length) * spb + r.latencySeconds)
                let dur = min(max(0, audio.durationSeconds - offset), passLen * spb + 0.5)
                if dur < 0.05 { continue }
                takes.append(Take(name: "Take \(takes.count + 1)", fileName: audio.fileName, offset: offset, duration: dur))
            }
            regionStart = loop.lowerBound
            regionLength = length
            if takes.count == 1 { regionLength = max(0.5, min(length, lastLen == 0 ? length : max(lastLen, 0.5))) }
            active = max(0, takes.count - 1)
            if passes > 1 && takes.count > 1 {
                // Prefer the last complete pass.
                let lastComplete = takes.count - 1 - (lastLen < length - 0.01 ? 1 : 0)
                active = max(0, lastComplete)
            }
        } else {
            var offset = leadIn + c * spb + r.latencySeconds
            regionLength = max(0.25, r.endBeat - r.startBeat)
            if offset < 0 {
                let shift = -offset / spb
                regionStart += shift
                regionLength = max(0.25, regionLength - shift)
                offset = 0
            }
            let dur = max(0.05, audio.durationSeconds - offset)
            takes.append(Take(name: "Take 1", fileName: audio.fileName, offset: offset, duration: dur))
        }
        guard !takes.isEmpty else {
            ErrorCenter.post("The recording was too short to keep.")
            return
        }
        let region = Region(name: track.name, kind: .audio, startBeat: regionStart, lengthBeats: regionLength,
                            takes: takes, activeTake: active, audioOffset: 0)
        edit { s in
            s.clearRange(trackID: track.id, from: region.startBeat, to: region.endBeat)
            if let ti = s.trackIndex(track.id) {
                s.tracks[ti].regions.append(region)
                s.tracks[ti].regions.sort { $0.startBeat < $1.startBeat }
            }
        }
        selectedTrackID = track.id
        selectedRegionID = region.id
        editorOpen = true
        if takes.count > 1 { ErrorCenter.post("\(takes.count) takes were recorded. Pick one in the Takes editor.", warning: true) }
    }

    private func commitMIDI(_ r: StopResult, track: Track) {
        guard !r.midiNotes.isEmpty else {
            ErrorCenter.post("No notes were recorded. Check that your keyboard is connected, or use the on-screen keyboard.", warning: true)
            return
        }
        let bpb = song.beatsPerBar
        var start = r.startBeat
        var end = r.midiNotes.map { $0.start + $0.length }.max() ?? start
        if let loop = r.loop {
            start = loop.lowerBound
            end = loop.upperBound
        } else {
            end = max(end, start + bpb)
            end = ceil(end / bpb - 1e-9) * bpb
        }
        var notes: [Note] = []
        // Notes played in the last half beat of the count-in are pickups for the first beat: snap them to it.
        for n in r.midiNotes where n.start >= start - 0.5 {
            var rel = n.start - start
            var length = n.length
            if rel < 0 {
                length = max(0.05, length + rel)    // keep the release time
                rel = 0
            }
            if rel >= end - start { continue }
            notes.append(Note(pitch: n.pitch, start: rel, length: min(length, end - start - rel), velocity: n.velocity))
        }
        let pedal = r.pedal.filter { $0.beat >= start - 0.5 && $0.beat < end }.map { PedalEvent(beat: max(0, $0.beat - start), down: $0.down) }
        guard !notes.isEmpty else {
            ErrorCenter.post("No notes were recorded inside the recording range.", warning: true)
            return
        }
        let region = Region(name: track.name, kind: .midi, startBeat: start, lengthBeats: end - start, notes: notes, pedal: pedal)
        edit { s in
            if let ti = s.trackIndex(track.id) {
                s.tracks[ti].regions.append(region)
                s.tracks[ti].regions.sort { $0.startBeat < $1.startBeat }
            }
        }
        selectedTrackID = track.id
        selectedRegionID = region.id
        editorOpen = true
    }

    // MARK: - Takes and comping

    /// Plays one take (`takeID`) or the comp (nil) of an audio region with its track soloed, from one bar before
    /// the region to its end. The song is not changed. Pressing it again for the same take stops it.
    func toggleAudition(trackID: UUID, regionID: UUID, takeID: UUID?) {
        let wanted = Audition(trackID: trackID, regionID: regionID, takeID: takeID)
        if auditioning == wanted && isPlaying {
            stop()
            return
        }
        if isRecording {
            ErrorCenter.post("Stop recording before listening to takes.", warning: true)
            return
        }
        if closing { return }
        guard let range = song.auditionRange(trackID: trackID, regionID: regionID) else {
            ErrorCenter.post("This region has no takes to play.", warning: true)
            return
        }
        // stop() leaves the playhead where normal playback was, or where it was before an earlier audition.
        if isPlaying { stop() }
        auditionReturnBeat = stoppedBeat
        var req = PlayRequest(fromBeat: range.from, cycle: nil, countInBeats: 0, clickEnabled: false,
                              clickVolume: Float(settings.metronomeVolume), recordAudioTrack: nil, recordMIDI: false,
                              latencySeconds: 0)
        req.audition = wanted
        req.stopAtBeat = range.to
        transportGen += 1
        req.generation = transportGen
        recordStartBeat = range.from
        followPaused = false
        auditioning = wanted
        isPlaying = true
        engine.play(req)
    }

    /// Renders the region's comp into one new take file (off the main thread), then makes that take the only one
    /// that plays. The old takes are kept, and the change is one undo step.
    func flattenComp(trackID: UUID, regionID: UUID) {
        guard let region = song.region(trackID: trackID, regionID: regionID), region.kind == .audio else { return }
        guard region.hasComp else {
            ErrorCenter.post("There is no comp to flatten: one take already plays throughout.", warning: true)
            return
        }
        if isRecording {
            ErrorCenter.post("Stop recording before flattening the comp.", warning: true)
            return
        }
        if closing || flatteningRegions.contains(regionID) { return }
        let spb = song.secondsPerBeat
        let plan = region.flattenPlan(secondsPerBeat: spb)
        let total = region.lengthBeats * spb
        let dir = audioDir
        let name = "comp-\(UUID().uuidString.prefix(8)).caf"
        flatteningRegions.insert(regionID)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result<Double, Error>(catching: {
                try CompFlattener.render(plan: plan, totalSeconds: total, dir: dir, outputName: name)
            })
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.flatteningRegions.remove(regionID)
                let seconds: Double
                switch outcome {
                case .success(let s):
                    seconds = s
                case .failure(let e):
                    ErrorCenter.report(e, while: "flatten the comp")
                    return
                }
                if self.closing { return }
                // The comp must still be the one that was rendered (a file left unused is cleaned up later).
                guard let now = self.song.region(trackID: trackID, regionID: regionID),
                      now.comp == region.comp, now.takes == region.takes,
                      abs(now.lengthBeats - region.lengthBeats) < 1e-9,
                      abs(now.audioOffset - region.audioOffset) < 1e-9,
                      abs(self.song.secondsPerBeat - spb) < 1e-12 else {
                    ErrorCenter.post("The takes changed while the comp was being flattened, so nothing was replaced. Try again.", warning: true)
                    return
                }
                let take = now.flattenedTake(fileName: name, fileSeconds: seconds)
                self.updateRegion(trackID: trackID, regionID: regionID) { $0.applyFlattened(take) }
                ErrorCenter.post("The comp is now one take, \(take.name). The other takes are kept.", warning: true)
            }
        }
    }

    // MARK: - Chords

    /// Notes used when auditioning a chord on the selected instrument.
    func auditionChord(_ chord: Chord) {
        guard let id = lastLiveInstrumentTrack, let t = song.tracks.first(where: { $0.id == id }) else {
            ErrorCenter.post("Add an instrument track to hear chords.", warning: true)
            return
        }
        if t.instrument.isDrums {
            ErrorCenter.post("Select a pitched instrument track to hear chords.", warning: true)
            return
        }
        var pitches = BandGenerator.voicing(chord, low: 55)
        let bass = BandGenerator.pitch(forPitchClass: chord.bassPitchClass, atOrAbove: 36)
        pitches.insert(bass, at: 0)
        engine.audition(trackID: id, pitches: pitches)
    }

    /// Writes a chord at the playhead, snapped to the half bar.
    func writeChordAtPlayhead(_ chord: Chord) {
        let half = song.beatsPerBar / 2
        let beat = max(0, (displayBeat() / half).rounded(.down) * half)
        edit { $0.setChord(chord, atBeat: beat) }
    }

    /// Adds an empty MIDI region (one bar at the playhead) to an instrument track so notes can be drawn in.
    func addEmptyRegion(trackID: UUID) {
        guard let t = song.tracks.first(where: { $0.id == trackID }), t.kind == .instrument else {
            ErrorCenter.post("Select an instrument track first.", warning: true)
            return
        }
        let bpb = song.beatsPerBar
        let start = Double(song.barIndex(atBeat: max(0, displayBeat()) + 0.0001)) * bpb
        let region = Region(name: t.name, kind: .midi, startBeat: start, lengthBeats: bpb * 2)
        edit { s in
            if let ti = s.trackIndex(trackID) {
                s.tracks[ti].regions.append(region)
                s.tracks[ti].regions.sort { $0.startBeat < $1.startBeat }
            }
        }
        selectedRegionID = region.id
        editorOpen = true
    }

    // MARK: - Cycle

    /// Sets the cycle range. Undoable; a drag across the ruler becomes one undo step. While playing
    /// (not recording) the new loop is picked up live.
    func setCycle(startBar: Int, endBar: Int) {
        let a = max(0, startBar)
        let b = max(a + 1, endBar)
        editCoalesced("cycle") { $0.cycle = CycleRange(startBar: a, endBar: b) }
    }

    // MARK: - Saving

    func saveNow(synchronous: Bool = false) {
        let copy = song
        let store = self.store
        if synchronous {
            saveQueue.sync {
                do { try store.save(copy) } catch { ErrorCenter.report(error, while: "save the project") }
            }
        } else {
            saveQueue.async {
                do { try store.save(copy) } catch { ErrorCenter.report(error, while: "save the project") }
            }
        }
    }

    var audioDir: URL { store.audioDir(projectID) }
}
