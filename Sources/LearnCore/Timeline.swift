import SwiftUI

/// Maps positions in a video to sentences. Sentence length stands in for time, since the audio is made as it's needed.
struct Timeline {
    struct Spot: Equatable { var scene: Int, beat: Int, within: Double }
    private var starts: [[Double]] = []
    private let scenes: [LessonScene]
    private(set) var total = 0.0

    init(_ scenes: [LessonScene]) {
        self.scenes = scenes
        for scene in scenes {
            var row: [Double] = []
            for beat in scene.beats { row.append(total); total += Self.length(beat) }
            starts.append(row)
        }
    }
    private static func length(_ s: String) -> Double { Double(s.utf16.count) + 8 } // Plus the pause after it.

    /// Rough length at normal speed.
    var seconds: Double { total / 15 }

    func spot(at fraction: Double) -> Spot? {
        let x = min(max(fraction, 0), 1) * total
        for s in starts.indices.reversed() {
            for b in starts[s].indices.reversed() where starts[s][b] <= x {
                return Spot(scene: s, beat: b, within: min((x - starts[s][b]) / Self.length(scenes[s].beats[b]), 0.99))
            }
        }
        return nil
    }
    func fraction(scene: Int, beat: Int, within: Double = 0) -> Double {
        guard total > 0, starts.indices.contains(scene) else { return total > 0 ? 1 : 0 }
        guard starts[scene].indices.contains(beat) else { return starts[scene].first.map { $0 / total } ?? 0 }
        return (starts[scene][beat] + within * Self.length(scenes[scene].beats[beat])) / total
    }
    /// Where a scene begins and ends.
    func span(_ scene: Int) -> ClosedRange<Double> {
        let a = fraction(scene: scene, beat: 0)
        return a...max(a, scene + 1 < scenes.count ? fraction(scene: scene + 1, beat: 0) : 1)
    }
}

/// The bar under the video: click or drag to go anywhere.
struct Scrubber: View {
    @ObservedObject var player: Player
    @ObservedObject var speech: Speech
    let speed: Double
    @State private var drag: Double?
    @State private var hover: Double?

    var body: some View {
        let scenes = player.lesson?.scenes ?? [], line = Timeline(scenes)
        let now = drag ?? player.progress
        HStack(spacing: 8) {
            time(now * line.seconds)
            GeometryReader { geo in
                let w = max(geo.size.width, 1)
                ZStack(alignment: .leading) {
                    ForEach(Array(scenes.enumerated()), id: \.element.id) { i, _ in
                        let span = line.span(i), width = max((span.upperBound - span.lowerBound) * w - 3, 1)
                        let filled = min(max((now - span.lowerBound) * w, 0), width)
                        Capsule().fill(.secondary.opacity(0.35))
                            .overlay(alignment: .leading) { Rectangle().fill(Color.accentColor).frame(width: filled) }
                            .clipShape(Capsule())
                            .frame(width: width, height: 6).offset(x: span.lowerBound * w)
                    }
                    if !scenes.isEmpty {
                        Circle().fill(Color.accentColor).frame(width: 14, height: 14).offset(x: now * w - 7)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .overlay {
                    MouseTrack { event, x in
                        switch event {
                        case .move: hover = x
                        case .leave: hover = nil
                        case .drag: drag = x
                        case .drop: drag = nil; player.seek(to: x)
                        }
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let at = drag ?? hover, let spot = line.spot(at: at) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(spot.scene + 1). \(scenes[spot.scene].title)").fontWeight(.semibold).lineLimit(1)
                            Text(scenes[spot.scene].beats[spot.beat]).lineLimit(2)
                        }
                        .font(.callout).padding(8).frame(width: 260, alignment: .leading)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .offset(x: min(max(at * w - 130, 0), max(w - 260, 0)), y: -30)
                        .allowsHitTesting(false)
                    }
                }
            }
            .frame(height: 24)
            time(line.seconds)
            if let id = player.lesson?.id, player.generating.contains(id) {
                ProgressView().controlSize(.small).help("More sections are being made")
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement()
        .accessibilityLabel("Position in video")
        .accessibilityValue("\(Int(now * 100)) percent")
        .accessibilityAdjustableAction { player.stepSentence($0 == .increment ? 1 : -1) }
    }

    private func time(_ seconds: Double) -> some View {
        let s = Int(seconds / speed)
        return Text(String(format: "%d:%02d", s / 60, s % 60)).font(.callout).monospacedDigit()
            .foregroundStyle(.secondary).fixedSize().help("Approximate")
    }
}

/// Reports mouse positions across its width as 0 to 1.
private struct MouseTrack: NSViewRepresentable {
    enum Event { case move, leave, drag, drop }
    let report: (Event, Double) -> Void

    final class Track: NSView {
        var report: ((Event, Double) -> Void)?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }
        private func send(_ kind: Event, _ event: NSEvent) {
            report?(kind, min(max(convert(event.locationInWindow, from: nil).x / max(bounds.width, 1), 0), 1))
        }
        override func mouseMoved(with event: NSEvent) { send(.move, event) }
        override func mouseExited(with event: NSEvent) { send(.leave, event) }
        override func mouseDown(with event: NSEvent) { send(.drag, event) }
        override func mouseDragged(with event: NSEvent) { send(.drag, event) }
        override func mouseUp(with event: NSEvent) { send(.drop, event) }
    }
    func makeNSView(context: Context) -> Track { Track() }
    func updateNSView(_ view: Track, context: Context) { view.report = report }
}
