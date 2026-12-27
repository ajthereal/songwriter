import SwiftUI

/// One region on a lane. Gets plain values from its lane and never observes the session, so it renders
/// again only when its lane's content changed.
struct RegionView: View {
    /// Used for actions only.
    let session: ProjectSession
    var trackID: UUID
    var isDrums: Bool
    var region: Region
    var palette: TrackPalette
    var ppb: CGFloat
    var secondsPerBeat: Double
    var selected: Bool
    var audioDir: URL

    /// The region as it was when the current drag began (nil when no drag is open).
    @State var original: Region?
    /// Where the current drag began (global). A drag whose start differs is a new drag: the old one
    /// never ended (SwiftUI drops onEnded when a gesture is interrupted, for example by a sheet).
    @State var dragStart: CGPoint?
    /// True while a drag is active; SwiftUI resets it by itself when the gesture ends or is interrupted.
    @GestureState var dragging = false

    var body: some View {
        let w = max(8, CGFloat(region.lengthBeats) * ppb)
        let h = TimelineMetrics.trackHeight - 8
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5).fill(palette.body)
            regionContent(width: w)
            caption
            RoundedRectangle(cornerRadius: 5)
                .stroke(selected ? Theme.ink : palette.caption.opacity(0.55), lineWidth: selected ? 2 : 1)
            if selected && w >= 30 {
                handles(width: w)
            }
        }
        .frame(width: w, height: h)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .offset(x: CGFloat(region.startBeat) * ppb, y: 4)
        .gesture(moveGesture)
        .onChange(of: dragging) { _, active in
            if !active { abandonDragIfOpen() }
        }
        .onDisappear { abandonDragIfOpen() }
    }

    private var caption: some View {
        HStack {
            Text(captionText)
                .font(Theme.uiSemibold(11))
                .foregroundColor(.white)
                .lineLimit(1)
                .padding(.horizontal, 6)
            Spacer(minLength: 0)
        }
        .frame(height: 16)
        .background(palette.caption)
    }

    private var captionText: String {
        if region.hasComp { return "\(region.name) \u{2022} Comp" }
        if region.kind == .audio, region.takes.count > 1, region.takes.indices.contains(region.activeTake) {
            return "\(region.name) \u{2022} \(region.takes[region.activeTake].name)"
        }
        return region.name
    }

    @ViewBuilder
    private func regionContent(width: CGFloat) -> some View {
        if region.kind == .midi {
            MiniNotes(notes: region.notes.map { MiniNote(start: $0.start, length: $0.length, pitch: $0.pitch) },
                      ppb: ppb, color: palette.content, isDrums: isDrums, width: width)
                .padding(.top, 16)
        } else {
            AudioRegionWave(region: region, ppb: ppb, spb: secondsPerBeat, dir: audioDir,
                            color: palette.content, width: width)
                .padding(.top, 16)
        }
    }

    // MARK: Gestures

    /// Starts tracking a drag. Local state left from a drag whose end never arrived is replaced;
    /// beginGesture commits a gesture the session still has open.
    private func beginDrag(at start: CGPoint) {
        original = region
        dragStart = start
        session.beginGesture()
    }

    private func needsBegin(_ start: CGPoint) -> Bool {
        original == nil || dragStart != start
    }

    /// The gesture ended without onEnded (interrupted): put the region back and record nothing.
    private func abandonDragIfOpen() {
        guard original != nil else { return }
        original = nil
        dragStart = nil
        session.cancelGesture()
    }

    /// The drag ended normally: on an audio track the moved or trimmed region wins over regions under it,
    /// inside the same undo step.
    private func finishDrag() {
        guard original != nil else { return }
        original = nil
        dragStart = nil
        if region.kind == .audio {
            let tid = trackID
            let rid = region.id
            session.mutate { $0.resolveAudioOverlaps(trackID: tid, keeping: rid) }
        }
        session.endGesture()
    }

    private var grid: Double? {
        session.snap.grid(beatsPerBar: session.song.beatsPerBar)
    }

    private var moveGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.22, maximumDistance: 14)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .updating($dragging) { value, state, _ in
                if case .second(true, _?) = value { state = true }
            }
            .onChanged { value in
                guard case .second(true, let drag?) = value else { return }
                if needsBegin(drag.startLocation) {
                    beginDrag(at: drag.startLocation)
                    session.selectRegion(trackID: trackID, regionID: region.id)
                }
                guard let o = original else { return }
                let p = session.pxPerBeat
                guard p > 0 else { return }
                let delta = Double(drag.translation.width / p)
                let start = Snap.position(o.startBeat + delta, grid: grid)
                session.updateRegion(trackID: trackID, regionID: o.id, undo: false) { $0.startBeat = start }
            }
            .onEnded { _ in finishDrag() }
    }

    private func handles(width: CGFloat) -> some View {
        // Each handle takes at most a quarter of the region, so its middle always stays movable.
        let hw = max(10, min(22, width / 4))
        return HStack(spacing: 0) {
            handle(isLeft: true, width: hw)
            Spacer(minLength: 0)
            handle(isLeft: false, width: hw)
        }
    }

    private func handle(isLeft: Bool, width hw: CGFloat) -> some View {
        Rectangle()
            .fill(Color.white.opacity(0.001))
            .frame(width: hw)
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .fill(Theme.ink.opacity(0.65))
                    .frame(width: 4, height: 22)
                    .padding(isLeft ? .leading : .trailing, min(3, hw / 4)),
                alignment: isLeft ? .leading : .trailing
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .updating($dragging) { _, state, _ in state = true }
                    .onChanged { value in
                        if needsBegin(value.startLocation) { beginDrag(at: value.startLocation) }
                        guard let o = original else { return }
                        let p = session.pxPerBeat
                        guard p > 0 else { return }
                        let spb = session.song.secondsPerBeat
                        let delta = Double(value.translation.width / p)
                        if isLeft {
                            let target = Snap.position(o.startBeat + delta, grid: grid)
                            session.updateRegion(trackID: trackID, regionID: o.id, undo: false) { r in
                                r = o
                                r.trimStart(by: target - o.startBeat, secondsPerBeat: spb)
                            }
                        } else {
                            var end = Snap.end(o.endBeat + delta, start: o.startBeat, grid: grid)
                            if o.kind == .audio, let take = o.activeTakeValue {
                                let available = (take.duration - o.audioOffset) / spb
                                end = min(end, o.startBeat + max(0.25, available))
                            }
                            session.updateRegion(trackID: trackID, regionID: o.id, undo: false) { r in
                                r = o
                                r.trimEnd(toLength: end - o.startBeat)
                            }
                        }
                    }
                    .onEnded { _ in finishDrag() }
            )
    }
}

/// The waveform of an audio region; the only part of a lane that watches the waveform cache.
struct AudioRegionWave: View {
    var region: Region
    var ppb: CGFloat
    var spb: Double
    var dir: URL
    var color: Color
    var width: CGFloat
    @ObservedObject var waves = WaveformStore.shared

    var body: some View {
        WaveformShape(region: region, ppb: ppb, spb: spb, peaks: peaks, color: color, width: width)
    }

    /// One source per comp part (one covering the region when there is no comp), each with its take's peaks.
    private var peaks: [WaveSource] {
        _ = waves.version
        return region.playbackPieces().map { p in
            WaveSource(start: p.start, end: p.end, base: p.take.offset + region.audioOffset,
                       peaks: waves.peaks(dir: dir, fileName: p.take.fileName))
        }
    }
}

/// The stretch of an audio region (beats from its start) drawn from one take; `base` is the file second at the region start.
struct WaveSource {
    var start: Double
    var end: Double
    var base: Double
    var peaks: [Float]?
}

/// Waveform drawn from cached peaks.
struct WaveformShape: View {
    var region: Region
    var ppb: CGFloat
    var spb: Double
    var peaks: [WaveSource]
    var color: Color
    var width: CGFloat

    var body: some View {
        let sources = self.peaks
        let ppb = max(self.ppb, 0.0001)
        let spb = self.spb
        let color = self.color
        return TiledCanvas(width: width) { ctx, size, range in
            guard sources.contains(where: { !($0.peaks?.isEmpty ?? true) }) else {
                var mid = Path()
                mid.move(to: CGPoint(x: range.lowerBound, y: size.height / 2))
                mid.addLine(to: CGPoint(x: range.upperBound, y: size.height / 2))
                ctx.stroke(mid, with: .color(color.opacity(0.4)), lineWidth: 1)
                return
            }
            let bucket = WaveformStore.bucketSeconds
            let midY = size.height / 2
            let step: CGFloat = 2
            var x = floor(range.lowerBound / step) * step
            var path = Path()
            var si = 0
            while x < min(range.upperBound, size.width) {
                let beat = Double(x / ppb)
                while si + 1 < sources.count && beat >= sources[si].end { si += 1 }
                guard si < sources.count, let peaks = sources[si].peaks, !peaks.isEmpty else {
                    x += step
                    continue
                }
                let base = sources[si].base
                let t0 = base + beat * spb
                let t1 = base + Double((x + step) / ppb) * spb
                let i0 = max(0, Int(t0 / bucket))
                let i1 = min(peaks.count - 1, max(i0, Int(t1 / bucket)))
                if i0 < peaks.count && t0 >= 0 {
                    var m: Float = 0
                    var i = i0
                    while i <= i1 {
                        m = max(m, peaks[i])
                        i += 1
                    }
                    let amp = CGFloat(min(1, m)) * (size.height / 2 - 2)
                    path.move(to: CGPoint(x: x + 0.5, y: midY - max(0.5, amp)))
                    path.addLine(to: CGPoint(x: x + 0.5, y: midY + max(0.5, amp)))
                }
                x += step
            }
            ctx.stroke(path, with: .color(color), lineWidth: 1.2)
        }
        .allowsHitTesting(false)
    }
}
