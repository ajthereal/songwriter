import SwiftUI

struct TrackHeaderView: View {
    @ObservedObject var session: ProjectSession
    var track: Track
    @State var confirmDelete = false

    var body: some View {
        let palette = Theme.palette(track.colorKey)
        let armed = session.armedTrackID == track.id
        let selected = session.selectedTrackID == track.id
        HStack(spacing: 0) {
            Rectangle().fill(palette.caption).frame(width: 5)
            VStack(alignment: .leading, spacing: 1) {
                Text(track.name)
                    .font(Theme.uiSemibold(15))
                    .foregroundColor(Theme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(subtitle)
                    .font(Theme.serifItalic(12))
                    .foregroundColor(Theme.ink2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.leading, 10)
            Spacer(minLength: 2)
            HStack(spacing: 0) {
                CircleToggle(label: "M", isOn: track.muted, onColor: Theme.muteOn) {
                    session.toggleMute(track.id)
                }
                CircleToggle(label: "S", isOn: track.solo, onColor: Theme.soloOn) {
                    session.toggleSolo(track.id)
                }
                ArmButton(isOn: armed) { session.toggleArm(track.id) }
            }
            .padding(.trailing, 4)
        }
        .overlay(alignment: .bottomLeading) {
            if armed && track.kind == .audio {
                LevelMeter(meter: session.meter).frame(width: 80).padding(.leading, 16).padding(.bottom, 3)
            }
        }
        .frame(height: TimelineMetrics.trackHeight)
        .background(armed || selected ? Theme.armed : Theme.paper)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture { session.selectedTrackID = track.id }
        // Long-press opens this menu (no separate long-press gesture, which fought with it).
        .contextMenu {
            Button("Track settings") { session.sheet = .track(track.id) }
            Button("Delete track", role: .destructive) { confirmDelete = true }
        }
        .confirmationDialog("Delete \(track.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete track", role: .destructive) { session.deleteTrack(track.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The track and its regions will be removed. You can undo this.")
        }
    }

    private var subtitle: String {
        if track.kind == .instrument && track.follow {
            return "\(track.instrument.displayName) \u{2022} follows"
        }
        return track.instrumentLabel
    }
}
