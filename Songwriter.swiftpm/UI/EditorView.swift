import SwiftUI

struct EditorView: View {
    @ObservedObject var session: ProjectSession
    /// Height of the open editor (set with the drag bar above it).
    var height: CGFloat = CGFloat(EditorSizing.defaultHeight)

    var body: some View {
        Group {
            if !session.editorOpen {
                HStack {
                    Text(!hasSelection
                         ? "Editor \u{2014} tap a region to edit its notes or takes"
                         : "Editor")
                        .font(Theme.serifItalic(14)).foregroundColor(Theme.ink2)
                        .lineLimit(1)
                    Spacer()
                    IconButton(systemName: "chevron.up", label: "Open editor") { session.editorOpen = true }
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(Theme.panel)
                .contentShape(Rectangle())
                .onTapGesture { session.editorOpen = true }
                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
            } else {
                VStack(spacing: 0) {
                    if let sel = session.selectedRegion {
                        if sel.region.kind == .midi {
                            PianoRollView(session: session, trackID: sel.track.id, regionID: sel.region.id)
                        } else {
                            TakesView(session: session, trackID: sel.track.id, regionID: sel.region.id)
                        }
                    } else if let ft = session.selectedFollowTrack {
                        PianoRollView(session: session, trackID: ft.id, regionID: ft.id, readOnly: true)
                    } else {
                        placeholder
                    }
                }
                .frame(height: height)
                .background(Theme.panel)
                .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
            }
        }
        .onChange(of: session.selectedRegionID) { _, new in
            if new != nil { session.editorOpen = true } else if session.selectedFollowTrackID == nil { session.editorOpen = false }
        }
        .onChange(of: session.selectedFollowTrackID) { _, new in
            if new != nil { session.editorOpen = true } else if session.selectedRegionID == nil { session.editorOpen = false }
        }
        .onAppear {
            if !hasSelection { session.editorOpen = false }
        }
    }

    private var hasSelection: Bool {
        session.selectedRegion != nil || session.selectedFollowTrack != nil
    }

    private var placeholder: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Editor").font(Theme.serifItalic(14)).foregroundColor(Theme.ink2)
                Spacer()
                IconButton(systemName: "chevron.down", label: "Collapse editor") { session.editorOpen = false }
            }
            .padding(.horizontal, 14)
            Spacer()
            Text("Tap a region to edit its notes or takes.")
                .font(Theme.serifItalic(17))
                .foregroundColor(Theme.ink2)
            if let t = session.selectedTrack, t.kind == .instrument {
                TextActionButton(title: "Add an empty region to \(t.name)", systemName: "plus") {
                    session.addEmptyRegion(trackID: t.id)
                }
            }
            Spacer()
        }
    }
}

// MARK: - Piano roll

struct PianoRollView: View {
    @ObservedObject var session: ProjectSession
    var trackID: UUID
    var regionID: UUID
    /// True for a generated (follow chords) part: notes are shown dimmed and cannot be changed.
    var readOnly: Bool = false
    @State var gridIndex = 1
    @State var selectedNote: UUID?
    @State var request: ScrollRequest?

    /// The note (or velocity) being dragged as it was when the drag began, and where the drag began.
    /// A drag whose start differs is a new drag: SwiftUI drops onEnded when a gesture is interrupted.
    @State var origin: Note?
    @State var dragStart: CGPoint?
    @State var velocityTarget: UUID?
    @State var velocityStart: CGPoint?
    /// True while a drag is active; reset by SwiftUI when the gesture ends or is interrupted.
    @GestureState var dragging = false

    static let lowPitch = 24
    static let highPitch = 108
    static let rowHeights: [CGFloat] = [14, 18, 24]
    static let keysWidth: CGFloat = 56
    static let rulerHeight: CGFloat = 20
    static let velocityHeight: CGFloat = 52
    static let grids: [(String, Double)] = [("1/4", 1.0), ("1/8", 0.5), ("1/16", 0.25), ("1/8T", 1.0 / 3.0)]

    var grid: Double { PianoRollView.grids[min(gridIndex, PianoRollView.grids.count - 1)].1 }
    var rowCount: Int { PianoRollView.highPitch - PianoRollView.lowPitch + 1 }
    var rowHeight: CGFloat { max(10, session.rollRowHeight) }

    var body: some View {
        if let region = currentRegion() {
            VStack(spacing: 0) {
                toolbar(region)
                roll(region)
            }
            .onAppear { scrollToNotes(region) }
            .onChange(of: regionID) { _, _ in
                abandonDrag()
                selectedNote = nil
                if let r = currentRegion() { scrollToNotes(r) }
            }
            .onChange(of: session.rollRowHeight) { _, _ in
                if let r = currentRegion() { scrollToNotes(r) }
            }
            .onChange(of: dragging) { _, active in
                if !active { abandonDrag() }
            }
            .onDisappear { abandonDrag() }
        } else {
            Color.clear
        }
    }

    /// The region being shown: the real one, or a read-only stand-in for a generated part.
    private func currentRegion() -> Region? {
        if !readOnly { return session.song.region(trackID: trackID, regionID: regionID) }
        guard let t = session.song.tracks.first(where: { $0.id == trackID }), t.follow else { return nil }
        let notes = session.followNotes(for: t)
            .map { Note(pitch: $0.pitch, start: $0.start, length: $0.length, velocity: $0.velocity) }
        return Region(id: t.id, name: t.name, kind: .midi, startBeat: 0,
                      lengthBeats: max(1, session.song.lengthBeats), notes: notes)
    }

    private func makeEditable() {
        session.edit { $0.makeEditable(trackID: trackID) }
        session.selectedFollowTrackID = nil
        if let t = session.song.tracks.first(where: { $0.id == trackID }),
           let first = t.regions.first(where: { $0.kind == .midi }) {
            session.selectRegion(trackID: trackID, regionID: first.id)
        }
    }

    private func scrollToNotes(_ region: Region) {
        let pitches = region.notes.map { $0.pitch }.sorted()
        let center = pitches.isEmpty ? 64 : pitches[pitches.count / 2]
        let y = yFor(pitch: center) - 50
        request = ScrollRequest(token: (request?.token ?? 0) + 1, x: nil, y: max(0, y))
    }

    private func yFor(pitch: Int) -> CGFloat {
        CGFloat(PianoRollView.highPitch - pitch) * rowHeight
    }

    private func pitchAt(y: CGFloat) -> Int {
        PianoRollView.highPitch - Int(floor(y / rowHeight))
    }

    // MARK: Toolbar

    private func toolbar(_ region: Region) -> some View {
        HStack(spacing: 10) {
            if readOnly {
                Text("This part follows the chord track. Make it editable to change notes.")
                    .font(Theme.serifItalic(14)).foregroundColor(Theme.ink)
                    .lineLimit(2).minimumScaleFactor(0.85)
                Spacer(minLength: 6)
                TextActionButton(title: "Make editable", systemName: "pencil", prominent: true) { makeEditable() }
            } else {
                Text(region.name).font(Theme.serifMediumItalic(16)).foregroundColor(Theme.ink).lineLimit(1)
                Text("Piano roll").font(Theme.serifItalic(13)).foregroundColor(Theme.ink2)
                Spacer(minLength: 6)
                Picker("Grid", selection: $gridIndex) {
                    ForEach(0..<PianoRollView.grids.count, id: \.self) { i in Text(PianoRollView.grids[i].0).tag(i) }
                }
                .pickerStyle(.segmented)
                .frame(width: 190)
                quantizeMenu
            }
            IconButton(systemName: "arrow.up.and.down", label: "Row height") { cycleRowHeight() }
            IconButton(systemName: "minus.magnifyingglass", label: "Zoom out") {
                session.rollPxPerBeat = max(24, session.rollPxPerBeat / 1.25)
            }
            IconButton(systemName: "plus.magnifyingglass", label: "Zoom in") {
                session.rollPxPerBeat = min(260, session.rollPxPerBeat * 1.25)
            }
            if !readOnly {
                IconButton(systemName: "trash", label: "Delete note", enabled: selectedNote != nil) { deleteSelected() }
            }
            IconButton(systemName: "chevron.down", label: "Collapse editor") { session.editorOpen = false }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    private func cycleRowHeight() {
        let all = PianoRollView.rowHeights
        let i = all.firstIndex(where: { $0 > session.rollRowHeight + 0.5 }) ?? 0
        session.rollRowHeight = all[i]
    }

    private var quantizeMenu: some View {
        Group {
            Menu {
                ForEach(0..<PianoRollView.grids.count, id: \.self) { i in
                    Button("Quantize to \(PianoRollView.grids[i].0)") { quantize(PianoRollView.grids[i].1) }
                }
            } label: {
                Text("Quantize").font(Theme.uiMedium(14)).foregroundColor(Theme.ink)
                    .padding(.horizontal, 10).frame(minHeight: 32)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.line, lineWidth: 1.2))
                    .frame(minHeight: 44)
            }
        }
    }

    // MARK: Roll

    private func roll(_ region: Region) -> some View {
        let ppb = session.rollPxPerBeat
        let width = max(200, CGFloat(region.lengthBeats) * ppb + 40)
        let height = CGFloat(rowCount) * rowHeight
        return Scroll2D(
            contentSize: CGSize(width: width, height: height),
            leftWidth: PianoRollView.keysWidth,
            topHeight: PianoRollView.rulerHeight,
            bottomHeight: PianoRollView.velocityHeight,
            request: request,
            content: { gridContent(region: region, ppb: ppb, width: width, height: height) },
            left: { keys(height: height) },
            top: { beatRuler(region: region, ppb: ppb, width: width) },
            corner: { Theme.panel },
            bottom: { velocityLane(region: region, ppb: ppb, width: width) }
        )
    }

    private func gridContent(region: Region, ppb: CGFloat, width: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            RollGrid(region: region, ppb: ppb, grid: grid, beatsPerBar: session.song.beatsPerBar,
                     rowHeight: rowHeight, lowPitch: PianoRollView.lowPitch, highPitch: PianoRollView.highPitch,
                     width: width)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture().onEnded { value in
                        addNote(at: value.location, region: region, ppb: ppb)
                    }
                )
            ForEach(region.notes) { note in
                noteView(note: note, region: region, ppb: ppb)
            }
            RollPlayhead(session: session, regionStart: region.startBeat, regionLength: region.lengthBeats,
                         ppb: ppb, height: height)
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }

    private func noteView(note: Note, region: Region, ppb: CGFloat) -> some View {
        let palette = Theme.palette(session.song.tracks.first(where: { $0.id == trackID })?.colorKey ?? .piano)
        let x = CGFloat(note.start) * ppb
        let y = yFor(pitch: note.pitch)
        let w = max(8, CGFloat(note.length) * ppb - 1)
        let selected = selectedNote == note.id
        return ZStack(alignment: .trailing) {
            RoundedRectangle(cornerRadius: 3)
                .fill(palette.caption.opacity((0.55 + 0.45 * Double(note.velocity) / 127.0) * (readOnly ? 0.55 : 1)))
            RoundedRectangle(cornerRadius: 3)
                .stroke(selected ? Theme.ink : palette.content, lineWidth: selected ? 2 : 1)
            if !readOnly {
                // The resize strip takes at most a third of the note, so the rest of it can still be moved.
                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .frame(width: min(14, w / 3))
                    .contentShape(Rectangle())
                    .gesture(resizeGesture(note: note, region: region))
            }
        }
        .frame(width: w, height: rowHeight - 1)
        .contentShape(Rectangle())
        .offset(x: x, y: y)
        .onTapGesture(count: 2) { deleteNote(note.id) }
        .onTapGesture {
            selectedNote = note.id
            session.engine.audition(trackID: trackID, pitches: [note.pitch], velocity: note.velocity, duration: 0.3)
        }
        .gesture(moveGesture(note: note, region: region))
    }

    // MARK: Gestures

    /// Snaps a position inside the region (beats from the region start) to the song's grid, which is
    /// the grid the lines are drawn on, so notes land on the lines even when the region starts off the grid.
    private func snapToSongGrid(_ rel: Double, regionStart: Double, grid g: Double) -> Double {
        Snap.nearest(regionStart + rel, grid: g) - regionStart
    }

    private func beginDrag(_ note: Note, at start: CGPoint) {
        origin = note
        dragStart = start
        selectedNote = note.id
        session.beginGesture()
    }

    private func endDrag() {
        guard origin != nil || velocityTarget != nil else { return }
        origin = nil
        dragStart = nil
        velocityTarget = nil
        velocityStart = nil
        session.endGesture()
    }

    /// A drag ended without onEnded (interrupted): undo what it changed and record nothing.
    private func abandonDrag() {
        guard origin != nil || velocityTarget != nil else { return }
        origin = nil
        dragStart = nil
        velocityTarget = nil
        velocityStart = nil
        session.cancelGesture()
    }

    private func moveGesture(note: Note, region: Region) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { value in
                if readOnly { return }
                if origin == nil || dragStart != value.startLocation { beginDrag(note, at: value.startLocation) }
                guard let o = origin else { return }
                let ppb = session.rollPxPerBeat
                guard ppb > 0 else { return }
                let g = grid
                let regionStart = region.startBeat
                let start = max(0, snapToSongGrid(o.start + Double(value.translation.width / ppb), regionStart: regionStart, grid: g))
                let dp = Int((-value.translation.height / rowHeight).rounded())
                let pitch = max(PianoRollView.lowPitch, min(PianoRollView.highPitch, o.pitch + dp))
                session.updateRegion(trackID: trackID, regionID: regionID, undo: false) { r in
                    if let i = r.notes.firstIndex(where: { $0.id == o.id }) {
                        r.notes[i].start = start
                        r.notes[i].pitch = pitch
                        if start + r.notes[i].length > r.lengthBeats { r.lengthBeats = ceil(start + r.notes[i].length) }
                    }
                }
            }
            .onEnded { _ in endDrag() }
    }

    private func resizeGesture(note: Note, region: Region) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { value in
                if readOnly { return }
                if origin == nil || dragStart != value.startLocation { beginDrag(note, at: value.startLocation) }
                guard let o = origin else { return }
                let ppb = session.rollPxPerBeat
                guard ppb > 0 else { return }
                let g = grid
                let end = snapToSongGrid(o.start + o.length + Double(value.translation.width / ppb),
                                         regionStart: region.startBeat, grid: g)
                let length = max(g, end - o.start)
                session.updateRegion(trackID: trackID, regionID: regionID, undo: false) { r in
                    if let i = r.notes.firstIndex(where: { $0.id == o.id }) {
                        r.notes[i].length = length
                        if o.start + length > r.lengthBeats { r.lengthBeats = ceil(o.start + length) }
                    }
                }
            }
            .onEnded { _ in endDrag() }
    }

    // MARK: Edits

    private func addNote(at location: CGPoint, region: Region, ppb: CGFloat) {
        if readOnly { return }
        let pitch = pitchAt(y: location.y)
        guard pitch >= PianoRollView.lowPitch, pitch <= PianoRollView.highPitch, ppb > 0 else { return }
        let g = grid
        // The grid cell under the finger, on the song's grid.
        let start = max(0, Snap.down(region.startBeat + Double(location.x / ppb), grid: g) - region.startBeat)
        let note = Note(pitch: pitch, start: start, length: g, velocity: 90)
        session.updateRegion(trackID: trackID, regionID: regionID) { r in
            r.notes.append(note)
            if start + g > r.lengthBeats { r.lengthBeats = ceil(start + g) }
        }
        selectedNote = note.id
        session.engine.audition(trackID: trackID, pitches: [pitch], velocity: 90, duration: 0.3)
    }

    private func deleteNote(_ id: UUID) {
        if readOnly { return }
        session.updateRegion(trackID: trackID, regionID: regionID) { r in
            r.notes.removeAll { $0.id == id }
        }
        if selectedNote == id { selectedNote = nil }
    }

    private func deleteSelected() {
        if let id = selectedNote { deleteNote(id) }
    }

    /// Quantizes on the song's grid (the drawn lines), not on a grid that starts at the region start.
    private func quantize(_ g: Double) {
        if readOnly { return }
        session.updateRegion(trackID: trackID, regionID: regionID) { r in
            let offset = r.startBeat
            let shifted = r.notes.map { n -> Note in
                var m = n
                m.start += offset
                return m
            }
            r.notes = Quantizer.quantize(shifted, grid: g).map { n -> Note in
                var m = n
                m.start = max(0, n.start - offset)
                return m
            }
        }
    }

    // MARK: Keys, ruler, velocity

    private func keys(height: CGFloat) -> some View {
        RollKeys(rowHeight: rowHeight, lowPitch: PianoRollView.lowPitch, highPitch: PianoRollView.highPitch)
            .frame(width: PianoRollView.keysWidth, height: height)
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture().onEnded { value in
                    let pitch = pitchAt(y: value.location.y)
                    if pitch >= PianoRollView.lowPitch && pitch <= PianoRollView.highPitch {
                        session.engine.audition(trackID: trackID, pitches: [pitch], velocity: 90, duration: 0.4)
                    }
                }
            )
    }

    private func beatRuler(region: Region, ppb: CGFloat, width: CGFloat) -> some View {
        let bpb = session.song.beatsPerBar
        let startBeat = region.startBeat
        let p = max(ppb, 0.0001)
        return TiledCanvas(width: width) { ctx, size, range in
            let first = Int(floor(startBeat + Double(range.lowerBound / p))) - 1
            let last = Int(ceil(startBeat + Double(range.upperBound / p))) + 1
            guard last >= first else { return }
            for b in first...last {
                let x = CGFloat(Double(b) - startBeat) * p
                if x < 0 { continue }
                let isBar = abs(Double(b) / bpb - (Double(b) / bpb).rounded()) < 1e-6
                var path = Path()
                path.move(to: CGPoint(x: x, y: isBar ? 2 : size.height - 6))
                path.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(path, with: .color(Theme.line), lineWidth: 1)
                if isBar {
                    let bar = Int((Double(b) / bpb).rounded()) + 1
                    ctx.draw(Text("\(bar)").font(Theme.condensed(11)).foregroundColor(Theme.ink2), at: CGPoint(x: x + 3, y: 9), anchor: .leading)
                }
            }
        }
        .frame(width: width, height: PianoRollView.rulerHeight)
        .background(Theme.panel)
    }

    private func velocityLane(region: Region, ppb: CGFloat, width: CGFloat) -> some View {
        let h = PianoRollView.velocityHeight
        let notes = region.notes
        let selected = selectedNote
        return ZStack(alignment: .topLeading) {
            Theme.panel
            TiledCanvas(width: width) { ctx, size, range in
                for n in notes {
                    let x = CGFloat(n.start) * ppb
                    if x > range.upperBound || x + 5 < range.lowerBound { continue }
                    let bh = CGFloat(n.velocity) / 127.0 * (size.height - 8)
                    let rect = CGRect(x: x, y: size.height - bh - 2, width: 5, height: bh)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(n.id == selected ? Theme.red : Theme.ink2))
                }
                var top = Path()
                top.move(to: CGPoint(x: range.lowerBound, y: 0.5))
                top.addLine(to: CGPoint(x: range.upperBound, y: 0.5))
                ctx.stroke(top, with: .color(Theme.line), lineWidth: 1)
            }
            .frame(width: width, height: h)
        }
        .frame(width: width, height: h)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($dragging) { _, state, _ in state = true }
                .onChanged { value in
                    if readOnly { return }
                    if velocityTarget == nil || velocityStart != value.startLocation {
                        velocityTarget = nil
                        let x = Double(value.startLocation.x / max(ppb, 0.0001))
                        let nearest = region.notes.min { abs($0.start - x) < abs($1.start - x) }
                        if let n = nearest, abs(n.start - x) * Double(ppb) < 18 {
                            velocityTarget = n.id
                            velocityStart = value.startLocation
                            selectedNote = n.id
                            session.beginGesture()
                        } else {
                            return
                        }
                    }
                    guard let id = velocityTarget else { return }
                    let v = Int(((1 - value.location.y / h) * 127).rounded())
                    let vel = max(1, min(127, v))
                    session.updateRegion(trackID: trackID, regionID: regionID, undo: false) { r in
                        if let i = r.notes.firstIndex(where: { $0.id == id }) { r.notes[i].velocity = vel }
                    }
                }
                .onEnded { _ in endDrag() }
        )
    }
}

/// The playhead in the piano roll while playing.
struct RollPlayhead: View {
    @ObservedObject var session: ProjectSession
    var regionStart: Double
    var regionLength: Double
    var ppb: CGFloat
    var height: CGFloat

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !session.isPlaying)) { _ in
            let rel = session.displayBeat() - regionStart
            if session.isPlaying && rel >= 0 && rel <= regionLength {
                Rectangle()
                    .fill(Theme.red)
                    .frame(width: 1.5, height: height)
                    .offset(x: CGFloat(rel) * ppb - 0.75)
            }
        }
        .allowsHitTesting(false)
    }
}

struct RollGrid: View {
    var region: Region
    var ppb: CGFloat
    var grid: Double
    var beatsPerBar: Double
    var rowHeight: CGFloat
    var lowPitch: Int
    var highPitch: Int
    var width: CGFloat

    var body: some View {
        let lowPitch = self.lowPitch
        let highPitch = self.highPitch
        let rowHeight = self.rowHeight
        let startBeat = region.startBeat
        let lengthBeats = region.lengthBeats
        let grid = max(self.grid, 1e-3)
        let ppb = max(self.ppb, 0.0001)
        let bpb = beatsPerBar
        return TiledCanvas(width: width) { ctx, size, range in
            let black: Set<Int> = [1, 3, 6, 8, 10]
            let x0 = range.lowerBound
            let tw = range.upperBound - range.lowerBound
            for p in lowPitch...highPitch {
                let y = CGFloat(highPitch - p) * rowHeight
                let isBlack = black.contains(p % 12)
                let rect = CGRect(x: x0, y: y, width: tw, height: rowHeight)
                ctx.fill(Path(rect), with: .color(isBlack ? Theme.grid.opacity(0.9) : Theme.paper))
                if p % 12 == 0 {
                    var line = Path()
                    line.move(to: CGPoint(x: x0, y: y + rowHeight))
                    line.addLine(to: CGPoint(x: range.upperBound, y: y + rowHeight))
                    ctx.stroke(line, with: .color(Theme.line), lineWidth: 1)
                }
            }
            // Time lines follow the song's beat grid (absolute beats), like the quantize and snapping.
            let fromBeat = startBeat + Double(x0 / ppb)
            let toBeat = startBeat + Double(range.upperBound / ppb)
            var b = floor(fromBeat / grid) * grid
            while b <= toBeat + grid {
                let x = CGFloat(b - startBeat) * ppb
                if x >= 0 {
                    let onBeat = abs(b - b.rounded()) < 1e-6
                    let onBar = onBeat && abs(b / bpb - (b / bpb).rounded()) < 1e-6
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: 0))
                    line.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(line, with: .color(onBar ? Theme.ink2.opacity(0.5) : (onBeat ? Theme.line : Theme.grid)),
                               lineWidth: onBar ? 1.2 : 0.7)
                }
                b += grid
            }
            // End of region
            let endX = CGFloat(lengthBeats) * ppb
            if endX <= range.upperBound + 2 {
                var endLine = Path()
                endLine.move(to: CGPoint(x: endX, y: 0))
                endLine.addLine(to: CGPoint(x: endX, y: size.height))
                ctx.stroke(endLine, with: .color(Theme.red.opacity(0.6)), lineWidth: 1.5)
            }
            let shadeFrom = max(endX, x0)
            if shadeFrom < range.upperBound {
                ctx.fill(Path(CGRect(x: shadeFrom, y: 0, width: range.upperBound - shadeFrom, height: size.height)),
                         with: .color(Theme.panel.opacity(0.55)))
            }
        }
    }
}

struct RollKeys: View {
    var rowHeight: CGFloat
    var lowPitch: Int
    var highPitch: Int

    var body: some View {
        Canvas { ctx, size in
            let black: Set<Int> = [1, 3, 6, 8, 10]
            for p in lowPitch...highPitch {
                let y = CGFloat(highPitch - p) * rowHeight
                let isBlack = black.contains(p % 12)
                let rect = CGRect(x: 0, y: y, width: isBlack ? size.width * 0.62 : size.width, height: rowHeight)
                ctx.fill(Path(rect), with: .color(isBlack ? Theme.ink : Color.white))
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y + rowHeight))
                line.addLine(to: CGPoint(x: size.width, y: y + rowHeight))
                ctx.stroke(line, with: .color(Theme.line), lineWidth: 0.6)
                if p % 12 == 0 {
                    let label = Text("C\(p / 12 - 1)").font(Theme.condensedBold(10)).foregroundColor(Color(red: 0.3, green: 0.34, blue: 0.4))
                    ctx.draw(label, at: CGPoint(x: size.width - 4, y: y + rowHeight / 2), anchor: .trailing)
                }
            }
        }
    }
}

// MARK: - Takes

/// Colours that tell takes apart in the comp row: the track's own colour first, then the other track colours.
enum TakeColors {
    static func colors(for key: TrackColorKey) -> [Color] {
        let order: [TrackColorKey] = [.drums, .piano, .bass, .ePiano, .vocal, .audio2]
        return [Theme.palette(key).content] + order.filter { $0 != key }.map { Theme.palette($0).content }
    }
}

/// The takes editor: a comp row on top (what plays) and one row per take, newest first.
/// Swiping across a take's waveform makes that part of the region play from that take (quick swipe comping).
struct TakesView: View {
    @ObservedObject var session: ProjectSession
    var trackID: UUID
    var regionID: UUID
    @ObservedObject var waves = WaveformStore.shared

    /// The take the buttons act on (nil: the active take).
    @State var selectedTakeID: UUID?
    @State var confirmDelete: Take?
    /// The region as it was when the swipe began, the take being swiped, and where the swipe began.
    /// A drag whose start differs is a new swipe: SwiftUI drops onEnded when a gesture is interrupted.
    @State var swipeOrigin: Region?
    @State var swipeTake: UUID?
    @State var swipeStart: CGPoint?
    /// True while a swipe is active; reset by SwiftUI when the gesture ends or is interrupted.
    @GestureState var swiping = false

    static let labelWidth: CGFloat = 116
    static let rowHeight: CGFloat = 52
    static let compRowHeight: CGFloat = 56

    var body: some View {
        if let region = session.song.region(trackID: trackID, regionID: regionID),
           let track = session.song.tracks.first(where: { $0.id == trackID }) {
            content(region: region, track: track)
                .onChange(of: regionID) { _, _ in
                    abandonSwipe()
                    selectedTakeID = nil
                }
                .onChange(of: swiping) { _, active in
                    if !active { abandonSwipe() }
                }
                .onDisappear { abandonSwipe() }
                .alert("Delete this take?",
                       isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                       presenting: confirmDelete) { take in
                    Button("Delete \(take.name)", role: .destructive) { deleteTake(take.id) }
                    Button("Cancel", role: .cancel) {}
                } message: { take in
                    Text("\(take.name) is removed from this region. Any part of the comp that used it switches to another take. You can undo this.")
                }
        } else {
            Color.clear
        }
    }

    private func content(region: Region, track: Track) -> some View {
        let palette = Theme.palette(track.colorKey)
        let colors = TakeColors.colors(for: track.colorKey)
        let selected = currentSelection(region)
        let segs = region.segments()
        return VStack(spacing: 0) {
            header(region: region, track: track, selected: selected)
            Text("Swipe across a take to use that part. Tap the speaker to hear one take alone.")
                .font(Theme.serifItalic(12))
                .foregroundColor(Theme.ink2)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .frame(height: 22)
            if region.takes.isEmpty {
                Spacer()
                Text("This region has no takes.").font(Theme.serifItalic(16)).foregroundColor(Theme.ink2)
                Spacer()
            } else {
                compRow(region: region, segs: segs, palette: palette, colors: colors)
                Rectangle().fill(Theme.line).frame(height: 1)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(region.takes.enumerated().reversed()), id: \.element.id) { index, take in
                            takeRow(region: region, index: index, take: take, segs: segs, palette: palette,
                                    colors: colors, selected: selected)
                            Rectangle().fill(Theme.line).frame(height: 1)
                        }
                    }
                }
            }
        }
    }

    // MARK: Header

    private func header(region: Region, track: Track, selected: Take?) -> some View {
        HStack(spacing: 8) {
            Text(title(region: region, track: track))
                .font(Theme.serifMediumItalic(16))
                .foregroundColor(Theme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 6)
            ViewThatFits(in: .horizontal) {
                actionButtons(region: region, selected: selected, showTitles: true)
                actionButtons(region: region, selected: selected, showTitles: false)
            }
            .layoutPriority(1)
            IconButton(systemName: "chevron.down", label: "Collapse editor") { session.editorOpen = false }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    private func title(region: Region, track: Track) -> String {
        let song = session.song
        var parts = ["Takes", track.name]
        if let si = song.sectionIndex(atBeat: region.startBeat + 1e-6) { parts.append(song.sections[si].name) }
        let first = song.barIndex(atBeat: region.startBeat + 1e-6) + 1
        let last = max(first, song.barIndex(atBeat: region.endBeat - 1e-6) + 1)
        parts.append(first == last ? "bar \(first)" : "bars \(first)\u{2013}\(last)")
        return parts.joined(separator: " \u{00B7} ")
    }

    private func actionButtons(region: Region, selected: Take?, showTitles: Bool) -> some View {
        let flattening = session.flatteningRegions.contains(regionID)
        let canUseWhole = selected != nil && (region.hasComp || selected?.id != region.activeTakeID)
        return HStack(spacing: 6) {
            TextActionButton(title: "Use whole take", systemName: "checkmark.circle",
                             enabled: canUseWhole, showTitle: showTitles) {
                if let t = selected { useWholeTake(t.id) }
            }
            TextActionButton(title: flattening ? "Flattening\u{2026}" : "Flatten comp to one take",
                             systemName: "square.stack.3d.down.right",
                             enabled: region.hasComp && !flattening && !session.isRecording, showTitle: showTitles) {
                session.flattenComp(trackID: trackID, regionID: regionID)
            }
            TextActionButton(title: "Delete take", systemName: "trash",
                             enabled: selected != nil && region.takes.count > 1, showTitle: showTitles) {
                confirmDelete = selected
            }
        }
    }

    // MARK: Rows

    private func compRow(region: Region, segs: [CompSegment], palette: TrackPalette, colors: [Color]) -> some View {
        let playing = session.auditioning == Audition(trackID: trackID, regionID: regionID, takeID: nil)
        let subtitle = region.hasComp ? "\(segs.count) parts" : "\(region.activeTakeValue?.name ?? "No take") throughout"
        let parts: [WavePart] = segs.compactMap { s in
            guard let idx = region.takeIndex(id: s.takeID) else { return nil }
            let t = region.takes[idx]
            let color = colors[idx % colors.count]
            return WavePart(start: s.start, end: s.end, base: t.offset + region.audioOffset, peaks: peaks(t),
                            color: color, label: region.hasComp ? t.name : nil, fill: color.opacity(0.12))
        }
        let description = segs.compactMap { s -> String? in
            guard let idx = region.takeIndex(id: s.takeID) else { return nil }
            return region.takes[idx].name
        }.joined(separator: ", then ")
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Comp").font(Theme.uiSemibold(15)).foregroundColor(Theme.ink)
                Text(subtitle).font(Theme.serifItalic(12)).foregroundColor(Theme.ink2).lineLimit(1)
            }
            .frame(width: TakesView.labelWidth, alignment: .leading)
            IconButton(systemName: playing ? "stop.fill" : "play.fill",
                       label: playing ? "Stop" : "Hear the comp",
                       enabled: !session.isRecording,
                       color: playing ? Theme.red : Theme.ink) {
                session.toggleAudition(trackID: trackID, regionID: regionID, takeID: nil)
            }
            PartsWave(lengthBeats: region.lengthBeats, secondsPerBeat: session.song.secondsPerBeat, parts: parts)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 4).fill(palette.body.opacity(0.5)))
                .overlay(TakePlayhead(session: session, regionStart: region.startBeat, regionLength: region.lengthBeats))
                .accessibilityElement()
                .accessibilityLabel("Comp waveform")
                .accessibilityValue(description)
        }
        .padding(.horizontal, 12)
        .frame(height: TakesView.compRowHeight)
    }

    private func takeRow(region: Region, index: Int, take: Take, segs: [CompSegment], palette: TrackPalette,
                         colors: [Color], selected: Take?) -> some View {
        let isSelected = selected?.id == take.id
        let used = segs.contains { $0.takeID == take.id }
        let playing = session.auditioning == Audition(trackID: trackID, regionID: regionID, takeID: take.id)
        let takePeaks = peaks(take)
        let base = take.offset + region.audioOffset
        let parts: [WavePart] = segs.map { s in
            let mine = s.takeID == take.id
            return WavePart(start: s.start, end: s.end, base: base, peaks: takePeaks,
                            color: mine ? palette.content : Theme.ink2.opacity(0.35),
                            label: nil, fill: mine ? palette.body : nil)
        }
        var detail = String(format: "%.1f s", take.duration)
        if used { detail += region.hasComp ? " \u{00B7} in comp" : " \u{00B7} playing" }
        return HStack(spacing: 8) {
            Button {
                selectedTakeID = take.id
            } label: {
                HStack(spacing: 8) {
                    Circle().fill(colors[index % colors.count]).frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(take.name).font(Theme.uiSemibold(15)).foregroundColor(Theme.ink).lineLimit(1)
                        Text(detail).font(Theme.serifItalic(12)).foregroundColor(Theme.ink2).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: TakesView.labelWidth, height: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(take.name), \(detail)")
            .accessibilityHint("Selects this take for Use whole take and Delete take.")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            IconButton(systemName: playing ? "stop.fill" : "speaker.wave.2",
                       label: playing ? "Stop" : "Hear \(take.name) alone",
                       enabled: !session.isRecording,
                       color: playing ? Theme.red : Theme.ink) {
                session.toggleAudition(trackID: trackID, regionID: regionID, takeID: take.id)
            }
            GeometryReader { geo in
                PartsWave(lengthBeats: region.lengthBeats, secondsPerBeat: session.song.secondsPerBeat, parts: parts)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Theme.grid.opacity(0.7)))
                    .overlay(TakePlayhead(session: session, regionStart: region.startBeat, regionLength: region.lengthBeats))
                    .contentShape(Rectangle())
                    .gesture(swipeGesture(take: take, width: geo.size.width))
            }
            .frame(height: 40)
            .accessibilityElement()
            .accessibilityLabel("\(take.name) waveform")
            .accessibilityHint("Swipe across it to use that part of \(take.name).")
            .accessibilityAction(named: "Use whole take") { useWholeTake(take.id) }
        }
        .padding(.horizontal, 12)
        .frame(height: TakesView.rowHeight)
        .background(isSelected ? Theme.armed : Color.clear)
    }

    // MARK: Swipe comping

    private func swipeGesture(take: Take, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .local)
            .updating($swiping) { _, state, _ in state = true }
            .onChanged { value in
                if swipeOrigin == nil || swipeStart != value.startLocation || swipeTake != take.id {
                    // A mostly vertical drag is not a swipe.
                    if abs(value.translation.height) > abs(value.translation.width) { return }
                    guard let region = session.song.region(trackID: trackID, regionID: regionID) else { return }
                    beginSwipe(region: region, take: take.id, at: value.startLocation)
                }
                guard let o = swipeOrigin, let tid = swipeTake, width > 0, o.lengthBeats > 0 else { return }
                let len = o.lengthBeats
                let a = Double(min(value.startLocation.x, value.location.x) / width) * len
                let b = Double(max(value.startLocation.x, value.location.x) / width) * len
                guard let range = snappedRange(a, b, region: o) else { return }
                session.updateRegion(trackID: trackID, regionID: regionID, undo: false) { r in
                    r = o
                    r.assign(range: range, to: tid)
                }
            }
            .onEnded { _ in endSwipe() }
    }

    /// The swiped range in beats from the region start, widened to the snap grid lines around it (the song's grid).
    private func snappedRange(_ a: Double, _ b: Double, region: Region) -> ClosedRange<Double>? {
        let len = region.lengthBeats
        let lo0 = min(max(0, a), len)
        let hi0 = min(max(0, b), len)
        let grid = session.snap.grid(beatsPerBar: session.song.beatsPerBar)
        let lo = max(0, Snap.down(region.startBeat + lo0, grid: grid) - region.startBeat)
        let hi = min(len, Snap.up(region.startBeat + hi0, grid: grid) - region.startBeat)
        guard hi - lo > 1e-6 else { return nil }
        return lo...hi
    }

    private func beginSwipe(region: Region, take: UUID, at start: CGPoint) {
        swipeOrigin = region
        swipeTake = take
        swipeStart = start
        selectedTakeID = take
        session.beginGesture()
    }

    private func endSwipe() {
        guard swipeOrigin != nil else { return }
        swipeOrigin = nil
        swipeTake = nil
        swipeStart = nil
        session.endGesture()
    }

    /// A swipe ended without onEnded (interrupted): undo what it changed and record nothing.
    private func abandonSwipe() {
        guard swipeOrigin != nil else { return }
        swipeOrigin = nil
        swipeTake = nil
        swipeStart = nil
        session.cancelGesture()
    }

    // MARK: Actions

    private func currentSelection(_ region: Region) -> Take? {
        if let id = selectedTakeID, let t = region.takes.first(where: { $0.id == id }) { return t }
        return region.activeTakeValue
    }

    private func peaks(_ take: Take) -> [Float]? {
        _ = waves.version
        return waves.peaks(dir: session.audioDir, fileName: take.fileName)
    }

    private func useWholeTake(_ id: UUID) {
        session.updateRegion(trackID: trackID, regionID: regionID) { $0.useWholeTake(id) }
    }

    private func deleteTake(_ id: UUID) {
        if session.auditioning?.regionID == regionID && session.auditioning?.takeID == id { session.stop() }
        session.updateRegion(trackID: trackID, regionID: regionID) { _ = $0.deleteTake(id: id) }
        if selectedTakeID == id { selectedTakeID = nil }
    }
}

/// One stretch of a waveform drawn by `PartsWave`.
struct WavePart {
    /// Beats from the region start.
    var start: Double
    var end: Double
    /// Seconds into the take's file at the region start.
    var base: Double
    var peaks: [Float]?
    var color: Color
    var label: String?
    var fill: Color?
}

/// A region-wide waveform made of parts, each drawn from its own take's peaks in its own colour.
struct PartsWave: View {
    var lengthBeats: Double
    var secondsPerBeat: Double
    var parts: [WavePart]

    var body: some View {
        let parts = self.parts
        let lengthBeats = self.lengthBeats
        let spb = self.secondsPerBeat
        return Canvas { ctx, size in
            guard lengthBeats > 0, size.width > 0 else { return }
            let bucket = WaveformStore.bucketSeconds
            let midY = size.height / 2
            let pxPerBeat = size.width / CGFloat(lengthBeats)
            for (pi, part) in parts.enumerated() {
                let x0 = CGFloat(part.start) * pxPerBeat
                let x1 = min(size.width, CGFloat(part.end) * pxPerBeat)
                if x1 <= x0 { continue }
                if let fill = part.fill {
                    ctx.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)), with: .color(fill))
                }
                if pi > 0 {
                    var edge = Path()
                    edge.move(to: CGPoint(x: x0, y: 0))
                    edge.addLine(to: CGPoint(x: x0, y: size.height))
                    ctx.stroke(edge, with: .color(Theme.ink2.opacity(0.5)), lineWidth: 1)
                }
                if let peaks = part.peaks, !peaks.isEmpty {
                    var path = Path()
                    var x = x0
                    while x < x1 {
                        let t0 = part.base + Double(x / pxPerBeat) * spb
                        let t1 = part.base + Double(min(x + 2, x1) / pxPerBeat) * spb
                        if t1 > 0 {
                            let i0 = max(0, Int(t0 / bucket))
                            let i1 = min(peaks.count - 1, max(i0, Int(t1 / bucket)))
                            if i0 < peaks.count {
                                var m: Float = 0
                                var k = i0
                                while k <= i1 {
                                    m = max(m, peaks[k])
                                    k += 1
                                }
                                let amp = CGFloat(min(1, m)) * (size.height / 2 - 2)
                                path.move(to: CGPoint(x: x + 0.5, y: midY - max(0.5, amp)))
                                path.addLine(to: CGPoint(x: x + 0.5, y: midY + max(0.5, amp)))
                            }
                        }
                        x += 2
                    }
                    ctx.stroke(path, with: .color(part.color), lineWidth: 1.2)
                } else {
                    var mid = Path()
                    mid.move(to: CGPoint(x: x0, y: midY))
                    mid.addLine(to: CGPoint(x: x1, y: midY))
                    ctx.stroke(mid, with: .color(part.color.opacity(0.5)), lineWidth: 1)
                }
                if let label = part.label, x1 - x0 > 44 {
                    ctx.draw(Text(label).font(Theme.condensedBold(11)).foregroundColor(part.color),
                             at: CGPoint(x: x0 + 4, y: 8), anchor: .leading)
                }
            }
        }
    }
}

/// The playhead over a take's waveform while playing (the waveform spans the region).
struct TakePlayhead: View {
    @ObservedObject var session: ProjectSession
    var regionStart: Double
    var regionLength: Double

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !session.isPlaying)) { _ in
                let rel = session.displayBeat() - regionStart
                if session.isPlaying && regionLength > 0 && rel >= 0 && rel <= regionLength {
                    Rectangle()
                        .fill(Theme.red)
                        .frame(width: 1.5, height: geo.size.height)
                        .offset(x: CGFloat(rel / regionLength) * geo.size.width - 0.75)
                }
            }
        }
        .allowsHitTesting(false)
    }
}
