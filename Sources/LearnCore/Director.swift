import Foundation

struct Plan: Equatable {
    struct Section: Equatable { var title: String, brief: String }
    var title: String
    var shared: String
    var sections: [Section]

    init?(_ text: String) {
        guard let head = text.firstMatch(of: #/<plan title="([^"]*)"\s*>/#) else { return nil }
        title = LessonParser.unescape(String(head.1))
        shared = LessonParser.unescape(String(text.firstMatch(of: #/<shared>([\s\S]*?)</shared>/#)?.1 ?? ""))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        sections = text.matches(of: #/<section title="([^"]*)"\s*>([\s\S]*?)</section>/#).map {
            Section(title: LessonParser.unescape(String($0.1)),
                    brief: LessonParser.unescape(String($0.2)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if sections.count < 2 { return nil }
    }
}

/// Makes a full video as a quick plan followed by sections written in parallel. The sections come out
/// in order, so the first can play while the others are still being made.
enum Director {
    typealias Source = (GenerationRequest) -> AsyncThrowingStream<StreamEvent, Error>
    static let atOnce = 3

    static func stream(_ request: GenerationRequest, from source: @escaping Source) -> AsyncThrowingStream<StreamEvent, Error> {
        guard let question = request.question else { return source(request) }
        return AsyncThrowingStream { out in
            let task = Task {
                do {
                    out.yield(.status("Planning the sections"))
                    var text = ""
                    for try await event in source(Prompts.plan(question)) {
                        if case .text(let t) = event { text += t } else { out.yield(event) }
                    }
                    try Task.checkCancellation()
                    guard let plan = Plan(text) else {
                        out.yield(.status("Making it in one piece instead"))
                        for try await event in source(request) { out.yield(event) }
                        out.finish()
                        return
                    }
                    let escape: (String) -> String = {
                        $0.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
                            .replacingOccurrences(of: "<", with: "&lt;")
                    }
                    out.yield(.status("Planned \(plan.sections.count) sections, making \(atOnce) at a time"))
                    out.yield(.text("<lesson title=\"\(escape(plan.title))\">\n"))
                    try await sections(plan, question, source, out)
                    out.yield(.text("</lesson>"))
                    out.finish()
                } catch {
                    out.finish(throwing: error)
                }
            }
            out.onTermination = { _ in task.cancel() }
        }
    }

    private static func sections(_ plan: Plan, _ question: String, _ source: @escaping Source,
                                 _ out: AsyncThrowingStream<StreamEvent, Error>.Continuation) async throws {
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var next = 0, playing = 0
            var ready: [Int: String] = [:]
            func start() {
                guard next < plan.sections.count else { return }
                let i = next
                next += 1
                group.addTask { (i, try await section(i, plan, question, source, out)) }
            }
            for _ in 0..<atOnce { start() }
            while let (i, scene) = try await group.next() {
                ready[i] = scene
                if i > playing { out.yield(.status("Section \(i + 1) is ready early")) }
                while let scene = ready.removeValue(forKey: playing) {
                    out.yield(.text(scene + "\n"))
                    playing += 1
                }
                start()
            }
        }
    }

    /// One section's `<scene>`, with a second try if the first fails or comes back unusable.
    private static func section(_ i: Int, _ plan: Plan, _ question: String, _ source: Source,
                                _ out: AsyncThrowingStream<StreamEvent, Error>.Continuation) async throws -> String {
        var attempt = 0
        while true {
            attempt += 1
            do {
                out.yield(.status("Making section \(i + 1): \(plan.sections[i].title)"))
                var text = ""
                for try await event in source(Prompts.section(i, of: plan, question: question)) {
                    if case .text(let t) = event { text += t }
                }
                try Task.checkCancellation()
                var parser = LessonParser()
                let usable = parser.feed(text).contains { if case .scene = $0 { return true } else { return false } }
                guard usable, let a = text.range(of: "<scene>"), let b = text.range(of: "</scene>") else { throw ClaudeError.empty }
                return String(text[a.lowerBound..<b.upperBound])
            } catch {
                try Task.checkCancellation()
                if attempt > 1 { throw error }
                out.yield(.status("Section \(i + 1) failed. Trying it again"))
            }
        }
    }
}
