import SwiftUI

/// What arrives while Claude makes a video.
enum StreamEvent: Equatable {
    case status(String)
    case thinking(String)
    case text(String)
}

struct Activity {
    struct Step: Identifiable {
        let id = UUID()
        let time = Date()
        let text: String
    }
    var started = Date()
    var ended: Date?
    var heard: Date?
    var steps: [Step] = []
    var thinking = ""
    /// Text received since the last finished scene.
    var draft = ""

    var isThinking: Bool { ended == nil && draft.isEmpty && !thinking.isEmpty }

    /// The unfinished scene in readable form: its sentences so far, and how much drawing has arrived.
    var preview: (title: String, beats: [String], drawing: Int) {
        guard let scene = draft.range(of: "<scene>", options: .backwards) else { return ("", [], 0) }
        let body = draft[scene.upperBound...]
        let visual = body.range(of: "<visual>")
        let words = visual.map { body[..<$0.lowerBound] } ?? body
        func parts(_ tag: String) -> [String] {
            words.components(separatedBy: "<\(tag)>").dropFirst().map {
                LessonParser.unescape(($0.components(separatedBy: "<").first ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
            }.filter { !$0.isEmpty }
        }
        return (parts("title").first ?? "", parts("beat"), visual.map { body[$0.upperBound...].count } ?? 0)
    }
}

/// Kept apart from Player so fast updates redraw only the views that show them.
@MainActor
final class ActivityLog: ObservableObject {
    @Published private(set) var items: [UUID: Activity] = [:]

    func begin(_ id: UUID) {
        items[id] = Activity()
        step(id, "Sending your question")
    }
    func step(_ id: UUID, _ text: String) { items[id]?.steps.append(.init(text: text)) }
    func receive(_ event: StreamEvent, for id: UUID) {
        items[id]?.heard = Date()
        switch event {
        case .status(let s): step(id, s)
        case .thinking(let t):
            if items[id]?.thinking.isEmpty == true { step(id, "Thinking about how to explain it") }
            items[id]?.thinking += t
        case .text(let t):
            items[id]?.draft += t
        }
    }
    func finishedScene(_ id: UUID, _ number: Int, _ title: String) {
        // Keep what follows: the next scene can begin in the same piece of text.
        if let draft = items[id]?.draft, let end = draft.range(of: "</scene>", options: .backwards) {
            items[id]?.draft = String(draft[end.upperBound...])
        }
        step(id, "Finished scene \(number): \(title)")
    }
    func end(_ id: UUID, _ text: String) {
        step(id, text)
        items[id]?.ended = Date()
        items[id]?.draft = ""
    }
    func remove(_ id: UUID) { items[id] = nil }
}

func elapsed(_ from: Date, _ to: Date) -> String {
    let s = max(0, Int(to.timeIntervalSince(from)))
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// Shown over the stage while there's nothing to play yet.
struct WaitingView: View {
    @ObservedObject var log: ActivityLog
    let id: UUID
    let title: String
    let onStop: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(title).font(.title3)
            if let a = log.items[id] {
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    VStack(spacing: 6) {
                        Text("\(a.steps.last?.text ?? "") · \(elapsed(a.started, t.date))").monospacedDigit()
                        if t.date.timeIntervalSince(a.heard ?? a.started) > 60 {
                            Text("Nothing new from Claude for over a minute. You can keep waiting, or stop and try again.")
                                .foregroundStyle(.orange).multilineTextAlignment(.center)
                        }
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            Button("Stop", action: onStop)
        }
    }
}

/// The conversation with Claude behind the current video.
struct ActivityPanel: View {
    @ObservedObject var player: Player
    @ObservedObject var store: LessonStore
    @ObservedObject var log: ActivityLog

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(player.stack, id: \.lessonID) { frame in
                        if let lesson = store[frame.lessonID] { exchange(lesson) }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .onChange(of: scrollKey) { proxy.scrollTo("end", anchor: .bottom) }
        }
        .textSelection(.enabled)
    }

    /// Changes when a step or sentence is added, but not on every character.
    private var scrollKey: String {
        guard let id = player.frame?.lessonID, let a = log.items[id] else { return "" }
        return "\(id)\(a.steps.count)-\(a.preview.beats.count)-\(a.thinking.count / 80)"
    }

    @ViewBuilder private func exchange(_ lesson: Lesson) -> some View {
        Text(lesson.question).padding(10)
            .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: .infinity, alignment: .trailing)
        let a = log.items[lesson.id]
        if let a {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(a.steps) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(elapsed(a.started, step.time)).monospacedDigit().foregroundStyle(.tertiary)
                        Text(step.text).foregroundStyle(.secondary)
                    }
                }
            }.font(.callout)
            if !a.thinking.isEmpty {
                DisclosureGroup("Claude's thinking") {
                    Text(a.thinking).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                }.font(.callout)
            }
        }
        ForEach(Array(lesson.scenes.enumerated()), id: \.element.id) { i, scene in
            script("\(i + 1). \(scene.title)", scene.beats)
        }
        if let sources = lesson.sources, !sources.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Sources").fontWeight(.semibold)
                ForEach(sources, id: \.url) { source in
                    if let url = source.link { Link(source.title, destination: url).lineLimit(1) }
                }
            }.font(.callout)
        }
        if let a, a.ended == nil {
            let p = a.preview
            if !p.title.isEmpty || !p.beats.isEmpty { script("\(lesson.scenes.count + 1). \(p.title)", p.beats) }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    Text("\(p.drawing > 0 ? "Drawing (\(p.drawing.formatted()) characters)" : a.isThinking ? "Thinking" : a.draft.isEmpty ? "Waiting for Claude" : "Writing") · \(elapsed(a.started, t.date))")
                        .monospacedDigit()
                }
            }.font(.callout).foregroundStyle(.secondary)
        }
    }

    private func script(_ title: String, _ beats: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.semibold)
            Text(beats.joined(separator: " "))
        }
    }
}
