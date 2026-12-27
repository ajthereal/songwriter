import SwiftUI

/// All the timeline lanes plus the playhead. Hosted on its own inside the timeline's scroll view, it
/// observes the session itself; each lane gets plain values and is compared, so only lanes whose
/// content changed render again (a drag in one lane does not redraw the others).
struct TimelineLanes: View {
    @ObservedObject var session: ProjectSession
    var width: CGFloat
    var height: CGFloat

    var body: some View {
        let song = session.song
        let ppb = session.pxPerBeat
        let spb = song.secondsPerBeat
        let bpb = song.beatsPerBar
        let length = song.lengthBeats
        let dir = session.audioDir
        let selectedRegion = session.selectedRegionID
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ForEach(song.tracks) { track in
                    LaneView(session: session,
                             track: track,
                             width: width,
                             ppb: ppb,
                             beatsPerBar: bpb,
                             secondsPerBeat: spb,
                             songLengthBeats: length,
                             selected: session.selectedTrackID == track.id,
                             selectedRegionID: track.regions.contains(where: { $0.id == selectedRegion }) ? selectedRegion : nil,
                             followSelected: session.selectedFollowTrackID == track.id,
                             followNotes: track.kind == .instrument && track.follow ? session.followNotes(for: track) : nil,
                             audioDir: dir)
                        .equatable()
                }
                Color.clear.frame(height: 72)
            }
            PlayheadLine(session: session, height: height)
        }
        .frame(width: width, height: height, alignment: .topLeading)
    }
}

struct LaneView: View, Equatable {
    /// Used for actions only; the lane never observes the session.
    let session: ProjectSession
    var track: Track
    var width: CGFloat
    var ppb: CGFloat
    var beatsPerBar: Double
    var secondsPerBeat: Double
    var songLengthBeats: Double
    var selected: Bool
    var selectedRegionID: UUID?
    var followSelected: Bool
    var followNotes: [AbsNote]?
    var audioDir: URL

    static func == (a: LaneView, b: LaneView) -> Bool {
        a.session === b.session && a.track == b.track && a.width == b.width && a.ppb == b.ppb
            && a.beatsPerBar == b.beatsPerBar && a.secondsPerBeat == b.secondsPerBeat
            && a.songLengthBeats == b.songLengthBeats && a.selected == b.selected
            && a.selectedRegionID == b.selectedRegionID && a.followSelected == b.followSelected
            && a.followNotes == b.followNotes && a.audioDir == b.audioDir
    }

    var body: some View {
        let palette = Theme.palette(track.colorKey)
        ZStack(alignment: .topLeading) {
            LaneGrid(beatsPerBar: beatsPerBar, ppb: ppb, highlighted: selected, width: width)
            if let notes = followNotes {
                FollowRegionView(track: track, notes: notes, palette: palette, ppb: ppb,
                                 lengthBeats: songLengthBeats, selected: followSelected)
            }
            ForEach(track.regions) { region in
                RegionView(session: session, trackID: track.id, isDrums: track.instrument.isDrums,
                           region: region, palette: palette, ppb: ppb, secondsPerBeat: secondsPerBeat,
                           selected: selectedRegionID == region.id, audioDir: audioDir)
            }
        }
        .frame(width: width, height: TimelineMetrics.trackHeight, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(
            SpatialTapGesture().onEnded { value in handleTap(at: value.location.x) }
        )
    }
}

extension LaneView {
    /// One tap handler for the whole lane: picks the topmost region under the pointer, then a generated
    /// follow-chords part, otherwise deselects. Taps never depend on child views receiving them.
    func handleTap(at x: CGFloat) {
        guard ppb > 0 else { return }
        let beat = Double(x / ppb)
        // Read the live track: the lane's copy may be a moment old.
        let t = session.song.tracks.first(where: { $0.id == track.id }) ?? track
        if let r = t.regions.last(where: { beat >= $0.startBeat && beat <= $0.endBeat }) {
            session.selectRegion(trackID: t.id, regionID: r.id)
        } else if t.kind == .instrument && t.follow && beat >= 0 && beat <= session.song.lengthBeats {
            session.selectFollowPart(trackID: t.id)
        } else {
            session.clearRegionSelection(trackID: t.id)
        }
    }
}

struct LaneGrid: View {
    var beatsPerBar: Double
    var ppb: CGFloat
    var highlighted: Bool
    var width: CGFloat

    var body: some View {
        let beatPx = max(ppb, 1)
        let bpb = beatsPerBar
        let showBeats = beatPx >= 22
        let highlighted = self.highlighted
        TiledCanvas(width: width) { ctx, size, range in
            if highlighted {
                ctx.fill(Path(CGRect(x: range.lowerBound, y: 0, width: range.upperBound - range.lowerBound, height: size.height)),
                         with: .color(Theme.armed.opacity(0.6)))
            }
            let first = max(0, Int(floor(range.lowerBound / beatPx)))
            let last = Int(ceil(range.upperBound / beatPx))
            if last >= first {
                for i in first...last {
                    let x = CGFloat(i) * beatPx
                    let isBar = abs(Double(i) / bpb - (Double(i) / bpb).rounded()) < 1e-6
                    if !isBar && !showBeats { continue }
                    var p = Path()
                    p.move(to: CGPoint(x: x, y: 0))
                    p.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(p, with: .color(isBar ? Theme.line : Theme.grid), lineWidth: isBar ? 1 : 0.7)
                }
            }
            var base = Path()
            base.move(to: CGPoint(x: range.lowerBound, y: size.height - 0.5))
            base.addLine(to: CGPoint(x: range.upperBound, y: size.height - 0.5))
            ctx.stroke(base, with: .color(Theme.line), lineWidth: 1)
        }
        .frame(height: TimelineMetrics.trackHeight)
        .allowsHitTesting(false)
    }
}

/// A read-only region showing the part generated from the chord track.
struct FollowRegionView: View {
    var track: Track
    var notes: [AbsNote]
    var palette: TrackPalette
    var ppb: CGFloat
    var lengthBeats: Double
    var selected: Bool

    var body: some View {
        let w = max(6, CGFloat(lengthBeats) * ppb)
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5).fill(palette.body.opacity(0.75))
            MiniNotes(notes: notes.map { MiniNote(start: $0.start, length: $0.length, pitch: $0.pitch) },
                      ppb: ppb, color: palette.content, isDrums: track.instrument.isDrums, width: w)
                .padding(.top, 16)
            HStack {
                Text("Follows chords \u{2022} \(track.style.displayName)")
                    .font(Theme.uiSemibold(11))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                Spacer()
            }
            .frame(height: 16)
            .background(palette.caption)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 5, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 5))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(Theme.ink, lineWidth: selected ? 2 : 0)
        )
        .frame(width: w, height: TimelineMetrics.trackHeight - 8)
        .offset(x: 0, y: 4)
        .allowsHitTesting(false)
    }
}

struct MiniNote {
    var start: Double
    var length: Double
    var pitch: Int
}

/// Tiny note bars inside a region (not notation).
struct MiniNotes: View {
    var notes: [MiniNote]
    var ppb: CGFloat
    var color: Color
    var isDrums: Bool = false
    /// Width of the region the notes sit in.
    var width: CGFloat

    var body: some View {
        let notes = self.notes
        let ppb = self.ppb
        let color = self.color
        let isDrums = self.isDrums
        var lo = 127
        var hi = 0
        for n in notes {
            lo = min(lo, n.pitch)
            hi = max(hi, n.pitch)
        }
        let span = max(12, hi - lo + 1)
        return TiledCanvas(width: width) { ctx, size, range in
            guard !notes.isEmpty else { return }
            let rowH = max(1.5, min(4, (size.height - 4) / CGFloat(span)))
            for n in notes {
                let x = CGFloat(n.start) * ppb
                let w = max(1.5, CGFloat(n.length) * ppb - 0.5)
                if x > range.upperBound || x + (isDrums ? 2 : w) < range.lowerBound { continue }
                let y = size.height - 2 - CGFloat(n.pitch - lo + 1) * ((size.height - 4) / CGFloat(span))
                let h = isDrums ? 2.0 : rowH
                ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: isDrums ? 2 : w, height: h), cornerRadius: 0.8), with: .color(color))
            }
        }
        .allowsHitTesting(false)
    }
}
