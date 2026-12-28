import Foundation

/// One screen of a video: a drawing plus the sentences spoken over it.
struct LessonScene: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var beats: [String]
    var visual: String
}

/// Where in a parent video the viewer got confused.
struct Branch: Codable, Equatable {
    var parentID: UUID
    var scene: Int
    var beat: Int
}

struct Lesson: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var question: String
    var createdAt = Date()
    var branch: Branch?
    var scenes: [LessonScene] = []
    var isComplete = false
    /// Source material sent with the question from the terminal, kept so "Try again" can reuse it.
    var context: String?
    /// What Claude looked up before making this video, and where.
    var notes: String?
    var sources: [Source]?
    /// Asked for as a single scene.
    var short: Bool?
    /// The Claude Code conversation that asked for this video, and the folder it ran in.
    var session: String?
    var folder: String?
}

/// Turns the model's streamed text into scenes as soon as each one is complete.
struct LessonParser {
    enum Event: Equatable {
        case title(String)
        case scene(LessonScene)
    }

    private var buffer = ""
    private var sentTitle = false

    mutating func feed(_ text: String) -> [Event] {
        buffer += text
        var events: [Event] = []
        if !sentTitle, let t = Self.between("<lesson title=\"", "\">", in: buffer) {
            sentTitle = true
            events.append(.title(Self.unescape(t)))
        }
        while let end = buffer.range(of: "</scene>") {
            let chunk = String(buffer[..<end.lowerBound])
            buffer = String(buffer[end.upperBound...])
            if let scene = Self.scene(from: chunk) { events.append(.scene(scene)) }
        }
        return events
    }

    private static func scene(from chunk: String) -> LessonScene? {
        guard let start = chunk.range(of: "<scene>") else { return nil }
        let body = String(chunk[start.upperBound...])
        guard let visual = between("<visual>", "</visual>", in: body) else { return nil }
        // Read narration outside the drawing: an SVG may have its own <title>.
        let open = body.range(of: "<visual>")!, close = body.range(of: "</visual>")!
        var rest = String(body[..<open.lowerBound] + body[close.upperBound...])
        let title = between("<title>", "</title>", in: rest).map(unescape) ?? ""
        var beats: [String] = []
        while let beat = between("<beat>", "</beat>", in: rest) {
            let clean = unescape(beat).trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { beats.append(clean) }
            rest = String(rest[rest.range(of: "</beat>")!.upperBound...])
        }
        guard !beats.isEmpty else { return nil }
        return LessonScene(title: title, beats: beats,
                           visual: visual.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func between(_ a: String, _ b: String, in s: String) -> String? {
        guard let i = s.range(of: a),
              let j = s.range(of: b, range: i.upperBound..<s.endIndex) else { return nil }
        return String(s[i.upperBound..<j.lowerBound])
    }

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// Saves each lesson as a JSON file in Application Support.
@MainActor
final class LessonStore: ObservableObject {
    @Published private(set) var lessons: [Lesson] = []
    private let folder: URL

    nonisolated static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Learn/Lessons", isDirectory: true)
    }

    init(folder: URL = LessonStore.defaultFolder) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        lessons = files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(Lesson.self, from: Data(contentsOf: $0)) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    subscript(id: UUID) -> Lesson? { lessons.first { $0.id == id } }
    var topLevel: [Lesson] { lessons.filter { $0.branch == nil } }
    func followUps(of id: UUID) -> [Lesson] {
        lessons.filter { $0.branch?.parentID == id }.sorted { $0.createdAt < $1.createdAt }
    }

    func add(_ lesson: Lesson) {
        lessons.insert(lesson, at: 0)
        save(lesson)
    }

    func update(_ id: UUID, _ change: (inout Lesson) -> Void) {
        guard let i = lessons.firstIndex(where: { $0.id == id }) else { return }
        change(&lessons[i])
        save(lessons[i])
    }

    /// Deletes a lesson and its follow-ups. Returns every removed id.
    @discardableResult
    func delete(_ id: UUID) -> [UUID] {
        var removed = followUps(of: id).flatMap { delete($0.id) }
        lessons.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: file(id))
        removed.append(id)
        return removed
    }

    private func file(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).json") }
    private func save(_ lesson: Lesson) {
        do { try JSONEncoder().encode(lesson).write(to: file(lesson.id), options: .atomic) }
        catch { NSLog("Could not save lesson: \(error.localizedDescription)") }
    }
}
