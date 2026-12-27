import SwiftUI

/// Every video, with the follow-ups asked during it nested underneath.
struct Sidebar: View {
    @ObservedObject var store: LessonStore
    @ObservedObject var player: Player
    @State private var folded: Set<UUID> = []

    struct Row: Identifiable, Equatable {
        var id: UUID
        var depth: Int
        /// How many follow-ups are underneath, at any depth.
        var inside: Int
    }

    /// The visible rows, top to bottom.
    static func rows(_ store: LessonStore, folded: Set<UUID>) -> [Row] {
        let children = Dictionary(grouping: store.lessons.filter { $0.branch != nil }) { $0.branch!.parentID }
        func count(_ id: UUID) -> Int { (children[id] ?? []).reduce(0) { $0 + 1 + count($1.id) } }
        func list(_ lesson: Lesson, _ depth: Int) -> [Row] {
            let below = (children[lesson.id] ?? []).sorted { $0.createdAt < $1.createdAt }
            return [Row(id: lesson.id, depth: depth, inside: count(lesson.id))]
                + (folded.contains(lesson.id) ? [] : below.flatMap { list($0, depth + 1) })
        }
        return store.topLevel.flatMap { list($0, 0) }
    }

    var body: some View {
        let rows = Self.rows(store, folded: folded)
        let path = player.stack.map(\.lessonID)
        let groups = Set(store.lessons.compactMap { $0.branch?.parentID })
        List(selection: Binding(
            get: { player.frame?.lessonID },
            // Folding away the highlighted row clears the selection; that shouldn't change the video.
            set: { if let id = $0 { player.go(to: id) } }
        )) {
            Section {
                ForEach(rows) { row in
                    if let lesson = store[row.id] {
                        self.row(row, lesson, holdsCurrent: folded.contains(row.id) && path.dropLast().contains(row.id))
                            .tag(row.id)
                    }
                }
            } header: {
                HStack {
                    Text("Your videos")
                    Spacer()
                    if !groups.isEmpty {
                        let allFolded = groups.isSubset(of: folded)
                        let label = allFolded ? "Unfold all" : "Fold all"
                        Text(label).font(.caption).foregroundStyle(Color.accentColor).padding(.vertical, 4)
                            .overlay {
                                ClickArea(label: label) {
                                    withAnimation(.easeOut(duration: 0.15)) { folded = allFolded ? [] : groups }
                                }
                            }
                    }
                }
            }
        }
        // Moving to a follow-up reveals it.
        .onChange(of: path) { _, path in folded.subtract(path.dropLast()) }
        .overlay {
            if store.topLevel.isEmpty {
                Text("Videos you make will appear here.").font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding()
            }
        }
    }

    private func toggle(_ id: UUID) {
        withAnimation(.easeOut(duration: 0.15)) {
            if folded.contains(id) { folded.remove(id) } else { folded.insert(id) }
        }
    }

    private func row(_ row: Row, _ lesson: Lesson, holdsCurrent: Bool) -> some View {
        let isFolded = folded.contains(row.id)
        return HStack(spacing: 4) {
            if row.inside > 0 {
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isFolded ? 0 : 90))
                    .frame(width: 26, height: 32)
                    .overlay {
                        ClickArea(label: "\(isFolded ? "Show" : "Hide") follow-ups of \(lesson.title)") { toggle(row.id) }
                    }
            } else {
                Color.clear.frame(width: 26, height: 1)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(lesson.title).lineLimit(2)
                HStack(spacing: 4) {
                    if let branch = lesson.branch { Text("Asked in scene \(branch.scene + 1)") }
                    else { Text(lesson.createdAt, format: .dateTime.month().day()) }
                    // The project it was asked from, for videos made from the terminal.
                    if lesson.branch == nil, let folder = lesson.folder {
                        Text("· \(URL(fileURLWithPath: folder).lastPathComponent)").lineLimit(1).truncationMode(.middle)
                    }
                    if isFolded, row.inside > 0 { Text("· \(row.inside) follow-up\(row.inside == 1 ? "" : "s")") }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if player.generating.contains(lesson.id) { ProgressView().controlSize(.mini) }
            else if holdsCurrent { Image(systemName: "play.circle.fill").foregroundStyle(Color.accentColor).help("The open video is in here") }
        }
        .padding(.leading, CGFloat(row.depth) * 16)
        .help(lesson.question)
        .contextMenu {
            if row.inside > 0 { Button(isFolded ? "Show follow-ups" : "Hide follow-ups") { toggle(row.id) } }
            Button(row.inside > 0 ? "Delete with its follow-ups" : "Delete", role: .destructive) { player.delete(lesson.id) }
        }
    }
}

/// Reacts the moment it's clicked, and keeps the click from also selecting the row underneath.
struct ClickArea: NSViewRepresentable {
    let label: String
    let action: () -> Void

    final class Area: NSView {
        var action: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { action?() }
        override func mouseUp(with event: NSEvent) {}
        override func accessibilityPerformPress() -> Bool { action?(); return true }
    }
    func makeNSView(context: Context) -> Area {
        let view = Area()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        return view
    }
    func updateNSView(_ view: Area, context: Context) {
        view.action = action
        view.toolTip = label
        view.setAccessibilityLabel(label)
    }
}
