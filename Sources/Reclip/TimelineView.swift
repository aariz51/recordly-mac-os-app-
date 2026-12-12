import SwiftUI

/// The editor's timeline: a time axis plus one lane per kind of region.
///
/// Reclip had a single trim bar, which can say "keep this stretch" and nothing else. Zooms,
/// speed changes and annotations are all *time* facts, and a list in the inspector makes the
/// reader rebuild their arrangement in their head. Lanes show the arrangement directly —
/// where a zoom sits relative to a caption is a glance, not a comparison of two timestamps.
///
/// Everything is drawn through `TimelineViewport`, so zooming and panning are one coordinate
/// transform rather than a special case in each lane.
struct TimelineView: View {
    @ObservedObject var model: EditorModel
    let commit: () -> Void
    let scrub: (Double) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduce
    /// A drag in progress: which region, and which part of it is being moved.
    @State private var drag: DragTarget?
    /// Whether the drag in progress has actually moved anything. A press that
    /// never travelled is a selection, and selections don't belong in undo.
    @State private var dragMoved = false
    /// The region under the pointer, so hover can answer before the click does.
    @State private var hovered: DragTarget.Kind?
    /// How far past the clip's end the trim grip has been pushed, in points,
    /// already rubber-banded.
    @State private var trimOvershoot: CGFloat = 0
    /// Width of the lane area, captured at layout so gestures outside a lane can map time.
    @State private var laneWidth: CGFloat = 1

    private let laneHeight: CGFloat = 22
    private let axisHeight: CGFloat = 16

    enum Handle { case body, start, end }
    struct DragTarget: Equatable {
        enum Kind: Equatable { case zoom(UUID), speed(Int), annotation(UUID), trimStart, trimEnd }
        var kind: Kind
        var handle: Handle
        /// Offset from the grabbed point to the region's start, so the region doesn't jump.
        var grabOffset: Double
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            header
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                VStack(alignment: .leading, spacing: 3) {
                    axis(width: width)
                    lane(title: "Clip", width: width) { clipLane(width: width) }
                    lane(title: "Zoom", width: width) { zoomLane(width: width) }
                    lane(title: "Speed", width: width) { speedLane(width: width) }
                    lane(title: "Notes", width: width) { annotationLane(width: width) }
                }
                .overlay(alignment: .topLeading) { playhead(width: width) }
                .contentShape(Rectangle())
                .gesture(scrubGesture(width: width))
                .onAppear { laneWidth = width }
                .onChange(of: width) { _, w in laneWidth = w }
                // Trackpad scroll pans; ⌘-scroll and pinch zoom about the pointer.
                .onContinuousHover { phase in
                    if case .active(let p) = phase { hoverFraction = p.x / width }
                }
                .modifier(TimelineScrollZoom(
                    onZoom: { factor in
                        model.viewport = model.viewport.zoomed(by: factor,
                                                               anchorFraction: hoverFraction,
                                                               duration: model.duration)
                    },
                    onPan: { dx in
                        model.viewport = model.viewport.panned(byFractionOfSpan: dx / Double(width),
                                                               duration: model.duration)
                    }))
            }
            .frame(height: axisHeight + (laneHeight + 3) * 4 + 6)
        }
        .onChange(of: model.duration) { _, d in
            model.viewport = model.viewport.clamped(duration: d)
        }
    }

    /// Where the pointer sits across the lane, so a zoom keeps that instant under it.
    @State private var hoverFraction: Double = 0.5

    // MARK: - Header

    private var header: some View {
        HStack(spacing: Space.s) {
            Text(TimelineModel.formatPlayheadTime(ms: model.playhead * 1000))
                .captionType()
                .monospacedDigit()
                .foregroundStyle(Palette.accent)
                .frame(width: 54, alignment: .leading)

            Text(L("%@ kept of %@", TrimBar.timeLabel(model.trimEnd - model.trimStart),
                        TrimBar.timeLabel(model.duration)))
                .captionType()
                .foregroundStyle(.secondary)

            Spacer(minLength: Space.s)

            Button {
                _ = model.addZoom(at: model.playhead)
                commit()
            } label: { Label(L("Zoom"), systemImage: "plus.magnifyingglass") }
                .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
                .help(L("Add a zoom region at the playhead (Z)"))

            Button {
                _ = model.addSpeedRegion(at: model.playhead)
                commit()
            } label: { Label(L("Speed"), systemImage: "speedometer") }
                .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
                .help(L("Add a speed region at the playhead (S)"))

            Button {
                model.addAnnotation(kind: .text, at: model.playhead)
                commit()
            } label: { Label(L("Note"), systemImage: "textformat") }
                .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
                .help(L("Add a text annotation at the playhead (A)"))

            Button {
                model.splitAtPlayhead()
                commit()
            } label: { Label(L("Split"), systemImage: "scissors") }
                .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
                .help(L("Trim to the playhead (C)"))

            zoomControls
        }
    }

    /// Timeline magnification. The readout doubles as the reset — at 1× there is nothing to
    /// reset to, so it simply reads "Fit".
    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button {
                withAnimation(Motion.move(reduce)) {
                    model.viewport = model.viewport.zoomed(by: 1 / 1.6, anchorFraction: 0.5,
                                                           duration: model.duration)
                }
            } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
                .disabled(model.viewport.zoom <= TimelineViewport.minZoom + 0.001)
                .help(L("Zoom out"))

            Button {
                withAnimation(Motion.move(reduce)) {
                    model.viewport = TimelineViewport()
                }
            } label: {
                Text(model.viewport.zoom <= 1.001 ? L("Fit")
                                                  : String(format: "%.0f×", model.viewport.zoom))
                    .captionType()
                    .monospacedDigit()
                    .frame(width: 28)
            }
            .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
            .disabled(model.viewport.zoom <= 1.001)
            .help(L("Fit the whole clip"))

            Button {
                withAnimation(Motion.move(reduce)) {
                    model.viewport = model.viewport.zoomed(by: 1.6, anchorFraction: 0.5,
                                                           duration: model.duration)
                }
            } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
                .disabled(model.viewport.zoom >= TimelineViewport.maxZoom - 0.001)
                .help(L("Zoom in"))
        }
    }

    // MARK: - Lanes

    private func lane<Content: View>(title: String, width: CGFloat,
                                     @ViewBuilder content: () -> Content) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .frame(height: laneHeight)
            content()
            // The title is drawn over the lane, and a region that starts at t=0 —
            // or the waveform, which spans the whole clip lane — lands directly
            // underneath it. Sitting the label on a scrim of the window's own
            // colour keeps it readable without moving any of the geometry the
            // region positions are computed from.
            Text(title)
                .microType(.semibold)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 3)
                .padding(.vertical, 1)
                .background(Color(nsColor: .windowBackgroundColor).opacity(0.72),
                            in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                .padding(.leading, 3)
                .allowsHitTesting(false)
        }
        .frame(height: laneHeight)
        // Regions are positioned by absolute offset, so anything scrolled out of the
        // viewport has to be clipped rather than drawn over its neighbours.
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    /// The kept range, over the audio waveform, with draggable trim handles at each end.
    private func clipLane(width: CGFloat) -> some View {
        let x0 = x(model.trimStart, width), x1 = x(model.trimEnd, width)
        return ZStack(alignment: .leading) {
            if !model.audioPeaks.isEmpty {
                WaveformShape(peaks: model.audioPeaks,
                              viewport: model.viewport,
                              duration: model.duration)
                    .fill(Color.primary.opacity(0.28))
                    .frame(height: laneHeight)
                    .allowsHitTesting(false)
                    // The peaks are decoded off the preview's critical path, so they
                    // land a beat after the window opens. Snapping into an already-
                    // settled lane reads as a glitch; a fade says "this arrived".
                    .transition(.opacity)
            }
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Palette.success.opacity(0.24))
                .frame(width: max(x1 - x0, 2), height: laneHeight)
                .offset(x: x0)
            handleBar(at: x0, kind: .trimStart, label: "Trim start", width: width)
            handleBar(at: x1, kind: .trimEnd, label: "Trim end", width: width)
        }
        .animation(Motion.enter(reduce), value: model.audioPeaks.isEmpty)
    }

    private func zoomLane(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            ForEach(model.zoom.regions) { r in
                regionBlock(start: r.start, end: r.end, width: width,
                            color: Palette.accent,
                            selected: model.selectedZoomID == r.id,
                            label: String(format: "%.2g×", r.scale),
                            kind: .zoom(r.id)) {
                    model.selectedZoomID = r.id
                    model.section = .zoom
                }
            }
        }
        // A region added at the playhead used to blink into existence, and a
        // deleted one blinked out. The bridge is keyed on the *count* on purpose:
        // blocks also enter and leave as the viewport pans over them, and fading
        // those in and out would turn scrolling into a light show.
        .animation(Motion.enter(reduce), value: model.zoom.regions.count)
    }

    private func speedLane(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            ForEach(model.speedRegions.indices, id: \.self) { i in
                let s = model.speedRegions[i]
                regionBlock(start: s.start, end: s.end, width: width,
                            color: Palette.warning,
                            selected: model.selectedSpeedIndex == i,
                            label: String(format: "%.2g×", s.speed),
                            kind: .speed(i)) {
                    model.selectedSpeedIndex = i
                    model.section = .clip
                }
            }
        }
        .animation(Motion.enter(reduce), value: model.speedRegions.count)
    }

    private func annotationLane(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            ForEach(model.annotations) { a in
                regionBlock(start: a.start, end: a.end, width: width,
                            color: Color(red: 0.36, green: 0.62, blue: 0.98),
                            selected: model.selectedAnnotationID == a.id,
                            label: a.kind == .text ? a.text : a.kind.rawValue,
                            kind: .annotation(a.id)) {
                    model.selectedAnnotationID = a.id
                    model.section = .annotations
                }
            }
        }
        .animation(Motion.enter(reduce), value: model.annotations.count)
    }

    /// One draggable region block: the body moves it, the edges resize it.
    private func regionBlock(start: Double, end: Double, width: CGFloat,
                             color: Color, selected: Bool, label: String,
                             kind: DragTarget.Kind, select: @escaping () -> Void) -> some View {
        let x0 = x(start, width), x1 = x(end, width)
        let w = max(x1 - x0, 6)
        // Skip anything fully outside the viewport — at high zoom most regions are.
        let visible = x1 >= -8 && x0 <= width + 8
        let active = drag?.kind == kind
        let lit = hovered == kind || active
        return Group {
            if visible {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(color.opacity(selected ? 0.85 : (lit ? 0.70 : 0.55)))
                    .frame(width: w, height: laneHeight - 4)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(.white.opacity(selected ? 0.9 : (lit ? 0.35 : 0)),
                                          lineWidth: 1))
                    .overlay(
                        Text(label)
                            .microType(.semibold)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 3))
                    // The outer eighth of a block resizes it and the middle moves
                    // it, and nothing said so — the two behaved differently and
                    // looked identical. These strips carry the resize cursor, and
                    // surface a grip on hover, so the split is discoverable
                    // without a label explaining it. They take no gesture of their
                    // own: the drag is attached to the composed block below, so
                    // events still land there.
                    .overlay(alignment: .leading) { edgeGrip(lit: lit) }
                    .overlay(alignment: .trailing) { edgeGrip(lit: lit) }
                    // Feedback on pointer-*down*: the block lifts the instant it
                    // is grabbed, before a single pixel of movement has happened.
                    .scaleEffect(y: active ? 1.12 : 1, anchor: .center)
                    .animation(Motion.hover, value: lit)
                    .animation(Motion.hover, value: selected)
                    .animation(Motion.press, value: active)
                    .offset(x: x0)
                    .onHover { inside in
                        hovered = inside ? kind : (hovered == kind ? nil : hovered)
                    }
                    // A region drag must beat the container's scrub gesture, or
                    // grabbing a block also throws the playhead to the pointer.
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { v in
                                if drag == nil {
                                    // Selection lands on pointer-down, not on the
                                    // release: `minimumDistance: 2` meant a click
                                    // only registered once the pointer had already
                                    // travelled, which reads as the timeline
                                    // ignoring the first press.
                                    select()
                                    // The grabbed third decides move vs resize.
                                    let local = v.startLocation.x - x0
                                    let handle: Handle = local < 8 ? .start : (local > w - 8 ? .end : .body)
                                    drag = DragTarget(kind: kind, handle: handle,
                                                      grabOffset: time(v.startLocation.x, width) - start)
                                }
                                // Answering on pointer-down means a plain click now
                                // opens a drag too. Only a drag that actually moved
                                // something is worth an undo entry and a rebuild.
                                if abs(v.translation.width) > 0.5 {
                                    dragMoved = true
                                    applyDrag(v.location.x, width: width)
                                }
                            }
                            .onEnded { _ in
                                drag = nil
                                if dragMoved { commit() }
                                dragMoved = false
                            }
                    )
                    .help(label)
                    .accessibilityElement()
                    .accessibilityLabel(label)
                    .accessibilityHint(L("Drag to move, or drag an edge to resize"))
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
    }

    /// The resize zone at one end of a region block.
    private func edgeGrip(lit: Bool) -> some View {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(.white.opacity(lit ? 0.5 : 0))
            .frame(width: 2)
            .padding(.horizontal, 3)
            .padding(.vertical, 3)
            .contentShape(Rectangle().inset(by: -3))
            .resizeCursor()
    }

    /// A trim grip. The timeline replaced the old `TrimBar`, and the craft that
    /// bar had earned — a grip that stays where you took it, a target wider than
    /// the thing drawn, a cursor that says "resize", a boundary you can lean on —
    /// did not come across with it. This is that behaviour, on the live control.
    private func handleBar(at px: CGFloat, kind: DragTarget.Kind, label: String,
                           width: CGFloat) -> some View {
        let active = drag?.kind == kind
        return RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(Palette.success)
            .frame(width: 5, height: laneHeight)
            .overlay(
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(.white.opacity(0.75))
                    .frame(width: 1, height: 9))
            .shadow(color: .black.opacity(active ? 0.35 : 0.2), radius: active ? 4 : 2)
            // Feedback on pointer-down: the grip thickens the instant it is taken.
            .scaleEffect(x: active ? 1.5 : 1, y: 1)
            .animation(Motion.press, value: active)
            // A 5pt grip is a 5pt target. The hit area runs well past what is
            // drawn — the difference between a handle you aim at and one you hunt.
            .contentShape(Rectangle().inset(by: -7))
            .resizeCursor()
            .offset(x: px - 2.5 + (active ? trimOvershoot : 0))
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        if drag == nil {
                            // The handle keeps the offset it was grabbed at.
                            // Snapping its centre under the pointer moves the trim
                            // by however far off-centre the click landed, which is
                            // a cut the user did not ask for.
                            let current = kind == .trimStart ? model.trimStart : model.trimEnd
                            drag = DragTarget(kind: kind, handle: .body,
                                              grabOffset: time(v.startLocation.x, width) - current)
                        }
                        if abs(v.translation.width) > 0.5 {
                            dragMoved = true
                            applyTrim(kind: kind, px: v.location.x, width: width,
                                      grabOffset: drag?.grabOffset ?? 0)
                        }
                    }
                    .onEnded { _ in
                        drag = nil
                        withAnimation(Motion.recoil(reduce)) { trimOvershoot = 0 }
                        if dragMoved { commit() }
                        dragMoved = false
                    }
            )
            .help(label)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(TrimBar.timeLabel(kind == .trimStart ? model.trimStart : model.trimEnd))
            .accessibilityAdjustableAction { direction in
                let step = max(model.duration / 100, 0.1)
                let delta = direction == .increment ? step : -step
                switch kind {
                case .trimStart:
                    model.trimStart = min(max(0, model.trimStart + delta), model.trimEnd - 0.1)
                case .trimEnd:
                    model.trimEnd = max(min(model.duration, model.trimEnd + delta), model.trimStart + 0.1)
                default:
                    break
                }
                commit()
            }
    }

    // MARK: - Axis and playhead

    private func axis(width: CGFloat) -> some View {
        // Tick spacing follows the *visible* span, so zooming in reveals finer ticks
        // instead of stretching the same handful of labels apart.
        let span = model.viewport.span(duration: model.duration)
        let target = Double(width / 70)
        let raw = span / max(target, 1)
        let steps: [Double] = [0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300]
        let step = steps.first { $0 >= raw } ?? 600
        let first = (model.viewport.start / step).rounded(.down) * step
        let count = Int(span / step) + 2
        return ZStack(alignment: .topLeading) {
            ForEach(0...max(count, 0), id: \.self) { i in
                let t = first + Double(i) * step
                if t >= 0, t <= model.duration {
                    Text(TimelineModel.formatTimeLabel(ms: t * 1000, intervalMs: step * 1000))
                        .microType(.regular)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .offset(x: x(t, width) + 2)
                }
            }
        }
        .frame(height: axisHeight, alignment: .topLeading)
        .clipped()
    }

    private func playhead(width: CGFloat) -> some View {
        let px = x(model.playhead, width)
        return Group {
            if px >= -1, px <= width + 1 {
                // Hard-coded white vanished against the light-mode lane fill: the
                // playhead was drawn, just invisible in half the app's runs — the
                // same bug the trim bar's own playhead was already fixed for.
                // `.primary` inverts with the scheme, and a backing stripe in the
                // window's own colour keeps the line legible where it crosses a
                // saturated zoom or speed block instead of dissolving into it.
                ZStack {
                    Rectangle()
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(0.85))
                        .frame(width: 3.5)
                    Rectangle()
                        .fill(Color.primary)
                        .frame(width: 1.5)
                }
                .offset(x: px - 1)
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Geometry

    private func x(_ t: Double, _ width: CGFloat) -> CGFloat {
        guard model.duration > 0 else { return 0 }
        return CGFloat(model.viewport.fraction(ofTime: t, duration: model.duration)) * width
    }

    private func time(_ px: CGFloat, _ width: CGFloat) -> Double {
        guard width > 0, model.duration > 0 else { return 0 }
        let t = model.viewport.time(atFraction: Double(px / width), duration: model.duration)
        return min(max(t, 0), model.duration)
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                guard drag == nil else { return }
                scrub(time(v.location.x, width))
            }
    }

    // MARK: - Drag application

    /// Moves one trim handle to the pointer, keeping the offset it was grabbed at,
    /// and records how far past the boundary the pointer has pushed.
    private func applyTrim(kind: DragTarget.Kind, px: CGFloat, width: CGFloat,
                           grabOffset: Double = 0) {
        guard model.duration > 0, width > 0 else { return }
        // Deliberately *not* `time(_:_:)`: that clamps to the clip, and the whole
        // point here is to know how far outside the clip the pointer went.
        let raw = model.viewport.time(atFraction: Double(px / width),
                                      duration: model.duration) - grabOffset
        let clamped: Double
        switch kind {
        case .trimStart:
            clamped = min(max(0, raw), model.trimEnd - 0.1)
            model.trimStart = clamped
        case .trimEnd:
            clamped = max(min(model.duration, raw), model.trimStart + 0.1)
            model.trimEnd = clamped
        default:
            return
        }
        // Past the boundary the grip still follows the pointer, just less and
        // less — a wall you can lean on rather than one you hit.
        let span = max(model.viewport.span(duration: model.duration), 0.001)
        let excess = CGFloat((raw - clamped) / span) * width
        trimOvershoot = reduce ? 0 : rubberband(excess, dimension: width * 0.5)
    }

    private func applyDrag(_ px: CGFloat, width: CGFloat) {
        guard let d = drag else { return }
        let t = time(px, width)
        switch d.kind {
        case .zoom(let id):
            guard let i = model.zoom.regions.firstIndex(where: { $0.id == id }) else { return }
            move(&model.zoom.regions[i].start, &model.zoom.regions[i].end, to: t, drag: d)
        case .speed(let i):
            guard model.speedRegions.indices.contains(i) else { return }
            move(&model.speedRegions[i].start, &model.speedRegions[i].end, to: t, drag: d)
        case .annotation(let id):
            guard let i = model.annotations.firstIndex(where: { $0.id == id }) else { return }
            move(&model.annotations[i].start, &model.annotations[i].end, to: t, drag: d)
        case .trimStart, .trimEnd:
            applyTrim(kind: d.kind, px: px, width: width, grabOffset: d.grabOffset)
        }
    }

    /// Moves or resizes a [start, end] pair, keeping it inside the clip and non-degenerate.
    private func move(_ start: inout Double, _ end: inout Double, to t: Double, drag d: DragTarget) {
        let minLen = 0.2
        switch d.handle {
        case .body:
            let length = end - start
            let newStart = min(max(0, t - d.grabOffset), max(0, model.duration - length))
            start = newStart
            end = newStart + length
        case .start:
            start = min(max(0, t), end - minLen)
        case .end:
            end = max(min(model.duration, t), start + minLen)
        }
    }
}

// MARK: - Waveform

/// The audio envelope for the currently visible span, mirrored about the lane's centre.
struct WaveformShape: Shape {
    let peaks: AudioPeaks
    let viewport: TimelineViewport
    let duration: Double

    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard !peaks.isEmpty, duration > 0, rect.width > 1 else { return p }
        // One bar per ~1.5pt keeps the shape cheap at any window width.
        let bars = max(Int(rect.width / 1.5), 1)
        let mid = rect.midY
        let maxH = rect.height / 2 - 1
        for i in 0..<bars {
            let f = Double(i) / Double(bars)
            let t = viewport.time(atFraction: f, duration: duration)
            guard t >= 0, t <= duration else { continue }
            let v = Double(peaks.value(atFraction: t / duration))
            let h = max(CGFloat(v) * maxH, 0.5)
            let x = rect.minX + CGFloat(f) * rect.width
            p.addRect(CGRect(x: x, y: mid - h, width: 1, height: h * 2))
        }
        return p
    }
}

// MARK: - Scroll and pinch

/// Bridges trackpad scroll and pinch into the timeline's viewport. SwiftUI has no scroll-
/// wheel event, and `MagnifyGesture` alone can't tell zoom from pan, so this taps AppKit.
struct TimelineScrollZoom: ViewModifier {
    var onZoom: (Double) -> Void
    var onPan: (Double) -> Void

    func body(content: Content) -> some View {
        content.background(ScrollZoomCatcher(onZoom: onZoom, onPan: onPan))
    }
}

private struct ScrollZoomCatcher: NSViewRepresentable {
    var onZoom: (Double) -> Void
    var onPan: (Double) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onZoom = onZoom
        v.onPan = onPan
        return v
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onZoom = onZoom
        nsView.onPan = onPan
    }

    final class CatcherView: NSView {
        var onZoom: ((Double) -> Void)?
        var onPan: ((Double) -> Void)?

        // The catcher sits behind the lanes purely to receive scroll and magnify; it must
        // never take clicks away from the region blocks in front of it.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func scrollWheel(with event: NSEvent) {
            // ⌘-scroll is the conventional "zoom" on macOS; plain scroll pans. Horizontal
            // scroll (a two-finger swipe) pans too, which is what the gesture already means.
            if event.modifierFlags.contains(.command) {
                let factor = 1 + event.scrollingDeltaY * 0.01
                if factor > 0.05 { onZoom?(factor) }
            } else {
                let dx = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY
                onPan?(-Double(dx))
            }
        }

        override func magnify(with event: NSEvent) {
            onZoom?(1 + Double(event.magnification))
        }
    }
}
