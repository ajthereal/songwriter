import SwiftUI

enum TimelineMetrics {
    static let rulerHeight: CGFloat = 104
    static let trackHeight: CGFloat = 62
    static let sectionRow: CGFloat = 28
    static let chordRow: CGFloat = 34
    static let numberRow: CGFloat = 22
    static let cycleRow: CGFloat = 20
}

struct TracksScreen: View {
    @ObservedObject var session: ProjectSession
    @Environment(\.horizontalSizeClass) var hSize
    @State var request: ScrollRequest?
    @State var pinchBase: CGFloat?
    @State var pinchAnchorBeat: Double?
    @State var tracker = ScrollTracker()
    private let followTimer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    /// The editor height chosen with the drag bar (kept between launches); clamped to the screen when shown.
    @AppStorage("editorHeight") var storedEditorHeight: Double = EditorSizing.defaultHeight
    /// The height while the drag bar is being dragged (saved when the drag ends).
    @State var liveEditorHeight: Double?

    var leftWidth: CGFloat { hSize == .compact ? 176 : 230 }

    /// Height of the bars between the tracks and the editor that never resize (tools bar 48, chord pad 56, keyboard 130).
    private var fixedBarsHeight: Double {
        48 + (session.showChordPad ? 56 : 0) + (session.showKeyboard ? 130 : 0)
    }

    var body: some View {
        GeometryReader { geo in
            let available = Double(geo.size.height)
            let limits = EditorSizing.limits(available: available, fixed: fixedBarsHeight)
            let editorHeight = EditorSizing.clamp(liveEditorHeight ?? storedEditorHeight, limits)
            VStack(spacing: 0) {
                timeline
                ToolsBar(session: session)
                if session.showChordPad {
                    ChordPadView(session: session)
                }
                if session.showKeyboard {
                    KeyboardView(session: session)
                }
                if session.editorOpen {
                    EditorDragBar(height: editorHeight, limits: limits, available: available,
                                  onDrag: { liveEditorHeight = $0 },
                                  onCommit: { h in
                                      liveEditorHeight = nil
                                      storedEditorHeight = h
                                  })
                }
                EditorView(session: session, height: CGFloat(editorHeight))
            }
        }
    }

    private var contentWidth: CGFloat {
        CGFloat(session.song.totalBars + 2) * CGFloat(session.song.beatsPerBar) * session.pxPerBeat
    }

    private var contentHeight: CGFloat {
        CGFloat(session.song.tracks.count) * TimelineMetrics.trackHeight + 72
    }

    private var timeline: some View {
        let sid = ObjectIdentifier(session)
        let width = contentWidth
        let height = contentHeight
        let left = leftWidth
        return Scroll2D(
            contentSize: CGSize(width: width, height: height),
            leftWidth: left,
            topHeight: TimelineMetrics.rulerHeight,
            request: request,
            tracker: tracker,
            onPinch: { pinch in handlePinch(pinch) },
            // Every hosted part observes the session itself, so it is rebuilt only when its size changes.
            keys: Scroll2DKeys(content: [AnyHashable(sid), AnyHashable(width), AnyHashable(height)],
                               left: [AnyHashable(sid), AnyHashable(left)],
                               top: [AnyHashable(sid), AnyHashable(width)],
                               corner: AnyHashable(sid)),
            content: { TimelineLanes(session: session, width: width, height: height) },
            left: { TrackHeaders(session: session) },
            top: { RulerView(session: session, width: width) },
            corner: { RulerCorner(session: session) }
        )
        .onAppear {
            let s = session
            tracker.onUserScroll = {
                guard s.isPlaying, s.followOn, !s.followPaused else { return }
                DispatchQueue.main.async { s.followPaused = true }
            }
        }
        .onReceive(followTimer) { _ in followTick() }
        .onChange(of: session.stoppedBeat) { _, beat in
            if !session.isPlaying { revealIfNeeded(beat: beat) }
        }
    }

    /// Pinch zoom around the pinch centre: the beat under the fingers stays under the fingers.
    private func handlePinch(_ pinch: PinchInfo) {
        if pinch.ended {
            pinchBase = nil
            pinchAnchorBeat = nil
            return
        }
        if pinchBase == nil {
            pinchBase = session.pxPerBar
            let ppb = max(session.pxPerBeat, 0.0001)
            pinchAnchorBeat = Double(pinch.contentPoint.x / ppb)
        }
        session.setZoom(pxPerBar: (pinchBase ?? session.pxPerBar) * pinch.scale)
        if let beat = pinchAnchorBeat {
            let x = CGFloat(beat) * session.pxPerBeat - pinch.viewportPoint.x
            request = ScrollRequest(token: (request?.token ?? 0) + 1, x: max(0, x), y: nil, animated: false)
        }
    }

    /// Logic-style catch: while playing, keep the playhead inside the visible lanes by scrolling
    /// so it sits about 15% from the left whenever it passes 85% of the width or leaves on the left.
    private func followTick() {
        guard session.isPlaying, session.followOn, !session.followPaused else { return }
        let visible = tracker.size.width - leftWidth
        guard visible > 40 else { return }
        let x = CGFloat(max(0, session.displayBeat())) * session.pxPerBeat
        let scrollX = max(0, -tracker.offset.x)
        let rel = x - scrollX
        let maxScroll = max(0, contentWidth + leftWidth - tracker.size.width)
        if rel < 0 || (rel > visible * 0.85 && scrollX < maxScroll - 1) {
            scroll(toPlayheadX: x, visible: visible)
        }
    }

    private func scroll(toPlayheadX x: CGFloat, visible: CGFloat) {
        let target = max(0, x - visible * 0.15)
        request = ScrollRequest(token: (request?.token ?? 0) + 1, x: target, y: nil)
    }

    private func revealIfNeeded(beat: Double) {
        let visible = tracker.size.width - leftWidth
        if visible <= 0 { return }
        let x = CGFloat(max(0, beat)) * session.pxPerBeat
        let scrollX = max(0, -tracker.offset.x)
        if x < scrollX || x > scrollX + visible {
            scroll(toPlayheadX: x, visible: visible)
        }
    }
}

/// The fixed column of track headers; observes the session itself (hosted on its own).
struct TrackHeaders: View {
    @ObservedObject var session: ProjectSession

    var body: some View {
        VStack(spacing: 0) {
            ForEach(session.song.tracks) { track in
                TrackHeaderView(session: session, track: track)
            }
            Button(action: { session.sheet = .addTrack }) {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                    Text("New track").font(Theme.uiMedium(15))
                }
                .foregroundColor(Theme.ink2)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.leading, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(height: 72, alignment: .top)
        }
    }
}

struct RulerCorner: View {
    @ObservedObject var session: ProjectSession

    var body: some View {
        ZStack(alignment: .topLeading) {
            Theme.panel
            VStack(alignment: .leading, spacing: 2) {
                Text(session.song.timeSignature.label)
                    .font(Theme.condensedBold(30))
                    .foregroundColor(Theme.ink)
                Text(session.song.key.displayName)
                    .font(Theme.serifItalic(16))
                    .foregroundColor(Theme.ink2)
            }
            .padding(.leading, 16)
            .padding(.top, 14)
        }
        .contentShape(Rectangle())
        .onTapGesture { session.sheet = .tempo }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1) }
    }
}

/// The red pencil line that follows playback.
struct PlayheadLine: View {
    @ObservedObject var session: ProjectSession
    var height: CGFloat

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !session.isPlaying)) { _ in
            let beat = max(0, session.displayBeat())
            Rectangle()
                .fill(Theme.red)
                .frame(width: 1.5, height: height)
                .offset(x: CGFloat(beat) * session.pxPerBeat - 0.75)
        }
        .allowsHitTesting(false)
    }
}

/// Playhead marker in the ruler: a pencil tip pointing down.
struct PlayheadTip: View {
    @ObservedObject var session: ProjectSession

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !session.isPlaying)) { _ in
            let beat = max(0, session.displayBeat())
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Theme.red).frame(width: 1.5, height: TimelineMetrics.rulerHeight)
                    .offset(x: CGFloat(beat) * session.pxPerBeat - 0.75)
                PencilTip()
                    .fill(Theme.red)
                    .frame(width: 14, height: 14)
                    .offset(x: CGFloat(beat) * session.pxPerBeat - 7,
                            y: TimelineMetrics.sectionRow + TimelineMetrics.chordRow + TimelineMetrics.numberRow - 12)
            }
        }
        .allowsHitTesting(false)
    }
}

struct PencilTip: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        p.closeSubpath()
        return p
    }
}

/// The bar above the editor: drag it to resize the editor, double-tap it to switch between small and half screen.
struct EditorDragBar: View {
    var height: Double
    var limits: ClosedRange<Double>
    var available: Double
    /// Called with the live height while dragging.
    var onDrag: (Double) -> Void
    /// Called with the height to keep (drag end, double-tap, VoiceOver).
    var onCommit: (Double) -> Void

    @State var dragBase: Double?
    /// True while a drag is active; reset by SwiftUI when the gesture ends or is interrupted.
    @GestureState var dragging = false

    var body: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            Capsule()
                .fill(Theme.ink2.opacity(0.55))
                .frame(width: 36, height: 5)
            Text("Drag to resize \u{00B7} double-tap to switch between small and half screen")
                .font(Theme.serifItalic(12))
                .foregroundColor(Theme.ink2)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: CGFloat(EditorSizing.dragBarHeight))
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        .contentShape(Rectangle())
        .gesture(dragGesture)
        .onTapGesture(count: 2) { onCommit(toggledHeight) }
        .onChange(of: dragging) { _, active in
            // A drag that ended without onEnded keeps the height it reached.
            if !active && dragBase != nil {
                dragBase = nil
                onCommit(height)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Editor height")
        .accessibilityValue("\(Int(height.rounded())) points")
        .accessibilityHint("Swipe up or down to make the editor taller or smaller.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                onCommit(EditorSizing.adjusted(height, increment: true, limits: limits))
            case .decrement:
                onCommit(EditorSizing.adjusted(height, increment: false, limits: limits))
            default:
                break
            }
        }
        .accessibilityAction(named: "Switch between small and half screen") { onCommit(toggledHeight) }
    }

    private var toggledHeight: Double {
        EditorSizing.toggled(current: height, available: available, limits: limits)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { value in
                if dragBase == nil { dragBase = height }
                let base = dragBase ?? height
                onDrag(EditorSizing.clamp(base - Double(value.translation.height), limits))
            }
            .onEnded { value in
                let base = dragBase ?? height
                dragBase = nil
                onCommit(EditorSizing.clamp(base - Double(value.translation.height), limits))
            }
    }
}
