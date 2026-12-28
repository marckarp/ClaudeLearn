import Foundation

@MainActor
final class Speech: ObservableObject {
    @Published fileprivate(set) var word: NSRange?
}

/// Plays videos and manages the stack of follow-ups: asking pushes a new video,
/// going back resumes the one underneath at the sentence where it was paused.
@MainActor
final class Player: ObservableObject {
    enum Status { case idle, waiting, playing, paused, finished, failed }
    struct Frame: Equatable {
        var lessonID: UUID
        var scene = 0
        var beat = 0
    }
    typealias Generator = (GenerationRequest) throws -> AsyncThrowingStream<StreamEvent, Error>

    @Published private(set) var stack: [Frame] = []
    @Published private(set) var status = Status.idle
    /// The word being spoken. Kept apart so it redraws only the caption and timeline, not the whole window.
    let speech = Speech()
    private(set) var word: NSRange? {
        get { speech.word }
        set { if speech.word != newValue { speech.word = newValue } }
    }
    @Published private(set) var notice: String?
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var generating: Set<UUID> = []

    let store: LessonStore
    let log = ActivityLog()
    let stage: StageController
    private let narrator: Narrating
    private let generate: Generator
    private let find: Research.Finder?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var gap: Task<Void, Never>?
    /// Where each video was left, so switching between them keeps your place.
    private var places: [UUID: Frame] = [:]
    private let sceneGap: Duration

    init(store: LessonStore, stage: StageController, narrator: Narrating,
         sceneGap: Duration = .milliseconds(600), find: Research.Finder? = nil, generate: @escaping Generator) {
        self.store = store
        self.stage = stage
        self.narrator = narrator
        self.sceneGap = sceneGap
        self.generate = generate
        self.find = find
        narrator.onWord = { [weak self] in if self?.word != $0 { self?.word = $0 } }
        narrator.onNotice = { [weak self] in if self?.notice != $0 { self?.notice = $0 } }
    }

    var frame: Frame? { stack.last }
    var lesson: Lesson? { frame.flatMap { store[$0.lessonID] } }
    var scene: LessonScene? {
        guard let frame, let lesson, lesson.scenes.indices.contains(frame.scene) else { return nil }
        return lesson.scenes[frame.scene]
    }
    var caption: String {
        guard let scene, let frame, scene.beats.indices.contains(frame.beat) else { return "" }
        return scene.beats[frame.beat]
    }
    var error: String? { frame.flatMap { errors[$0.lessonID] } }
    var isFollowUp: Bool { stack.count > 1 }

    // MARK: Starting videos

    /// `context` and `short` come with requests from the terminal.
    func create(_ question: String, context: String = "", short: Bool = false, session: String? = nil, folder: String? = nil) {
        var lesson = Lesson(title: question, question: question)
        if !context.isEmpty { lesson.context = context }
        if short { lesson.short = true }
        lesson.session = session
        lesson.folder = folder
        store.add(lesson)
        // Claude Code has already done the looking for videos it asks for.
        run(lesson.id, topic: context.isEmpty && session == nil ? question : nil) {
            Prompts.lesson(question, context: context, notes: $0, short: short)
        }
        open(lesson.id)
    }

    /// Opens a lesson, rebuilding the path from its original video if it's a follow-up.
    func open(_ id: UUID) {
        guard store[id] != nil else { return }
        silence()
        var frames = [places[id] ?? Frame(lessonID: id)]
        var branch = store[id]?.branch
        while let b = branch, let parent = store[b.parentID] {
            frames.insert(Frame(lessonID: b.parentID, scene: b.scene, beat: b.beat), at: 0)
            branch = parent.branch
        }
        stack = frames
        speak()
    }

    /// Moves to any saved video. One already on the path resumes where it was paused.
    func go(to id: UUID) {
        guard id != frame?.lessonID else { return }
        if let depth = stack.firstIndex(where: { $0.lessonID == id }) { goBack(to: depth) } else { open(id) }
    }

    func ask(_ question: String) {
        guard let frame, let lesson else { return }
        silence()
        let path = stack.compactMap { f in store[f.lessonID].map { (lesson: $0, scene: f.scene, beat: f.beat) } }
        let child = Lesson(title: question, question: question,
                           branch: Branch(parentID: lesson.id, scene: frame.scene, beat: frame.beat))
        store.add(child)
        stack.append(Frame(lessonID: child.id))
        run(child.id, topic: topic(question, path)) { Prompts.followUp(question, path: path, notes: $0) }
        speak()
    }

    func retry() {
        guard let frame, let lesson else { return }
        silence()
        let path = stack.dropLast().compactMap { f in store[f.lessonID].map { (lesson: $0, scene: f.scene, beat: f.beat) } }
        store.update(lesson.id) { $0.scenes = [] }
        stack[stack.count - 1] = Frame(lessonID: frame.lessonID)
        if path.isEmpty {
            run(lesson.id, topic: lesson.context == nil && lesson.session == nil ? lesson.question : nil) {
                Prompts.lesson(lesson.question, context: lesson.context ?? "", notes: $0, short: lesson.short ?? false)
            }
        } else {
            run(lesson.id, topic: topic(lesson.question, path)) { Prompts.followUp(lesson.question, path: path, notes: $0) }
        }
        speak()
    }

    /// What to look up for a follow-up. Nothing if it's about the viewer's own work, which stays out of web searches.
    private func topic(_ question: String, _ path: [(lesson: Lesson, scene: Int, beat: Int)]) -> String? {
        guard let first = path.first?.lesson, !path.contains(where: { $0.lesson.context != nil || $0.lesson.session != nil }) else { return nil }
        let last = path.last.map { $0.lesson.scenes.indices.contains($0.scene) ? $0.lesson.scenes[$0.scene].beats.joined(separator: " ") : "" } ?? ""
        return "\(question)\n\nThis is a follow-up question about a video on: \(first.question)\nThe viewer had just heard: \(last)"
    }

    /// Looks things up if there's a `topic` and that's turned on, then makes the video.
    private func run(_ id: UUID, topic: String?, _ request: @escaping (String) -> GenerationRequest) {
        errors[id] = nil
        generating.insert(id)
        log.begin(id)
        tasks[id]?.cancel()
        let find = Research.isOn ? find : nil, saved = store[id]?.notes
        tasks[id] = Task { [weak self, generate, log] in
            var parser = LessonParser()
            do {
                var notes = saved ?? ""
                if saved == nil, let topic, let find {
                    log.step(id, "Checking what to look up")
                    do {
                        let found = try await find(topic) { text in Task { @MainActor in log.step(id, text) } }
                        try Task.checkCancellation()
                        if let found {
                            notes = found.notes
                            self?.store.update(id) { $0.notes = found.notes; $0.sources = found.sources }
                        }
                        log.step(id, found == nil ? "Nothing needed looking up" : "Finished looking things up")
                    } catch {
                        if Task.isCancelled { return }
                        log.step(id, "Couldn't look things up. Using what Claude knows")
                    }
                }
                for try await event in try generate(request(notes)) {
                    guard let self, !Task.isCancelled else { return }
                    self.log.receive(event, for: id)
                    guard case .text(let text) = event else { continue }
                    for event in parser.feed(text) {
                        switch event {
                        case .title(let title): self.store.update(id) { $0.title = title }
                        case .scene(let scene):
                            self.store.update(id) { $0.scenes.append(scene) }
                            self.log.finishedScene(id, self.store[id]?.scenes.count ?? 0, scene.title)
                            self.wake(id)
                        }
                    }
                }
                guard let self, !Task.isCancelled else { return }
                if self.store[id]?.scenes.isEmpty != false { throw ClaudeError.empty }
                self.store.update(id) { $0.isComplete = true }
                self.log.end(id, "Video finished")
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.errors[id] = error.localizedDescription
                self.log.end(id, error.localizedDescription)
            }
            guard let self else { return }
            self.generating.remove(id)
            self.tasks[id] = nil
            self.wake(id)
        }
    }

    /// Gives up on the video being made. Finished scenes are kept.
    func stopMaking() {
        guard let id = frame?.lessonID, generating.contains(id) else { return }
        tasks[id]?.cancel()
        tasks[id] = nil
        generating.remove(id)
        errors[id] = "Stopped."
        log.end(id, "Stopped")
        wake(id)
    }

    private func wake(_ id: UUID) {
        if frame?.lessonID == id, status == .waiting { speak() }
    }

    // MARK: Playback

    private func speak() {
        guard let frame, let lesson else { return }
        word = nil
        guard let scene else {
            if generating.contains(lesson.id) {
                status = .waiting
                if lesson.scenes.isEmpty { stage.clear() }
            } else if errors[lesson.id] != nil || !lesson.isComplete {
                if errors[lesson.id] == nil { errors[lesson.id] = "This video wasn't finished." }
                status = .failed
            } else {
                // Step back onto the last sentence so questions asked now have a place.
                let last = max(lesson.scenes.count - 1, 0)
                stack[stack.count - 1].scene = last
                stack[stack.count - 1].beat = max((lesson.scenes.last?.beats.count ?? 1) - 1, 0)
                status = .finished
            }
            return
        }
        status = .playing
        stage.show(scene, beat: frame.beat)
        stage.setPaused(false)
        let text = scene.beats[frame.beat]
        narrator.speak(text, after: frame.beat > 0 ? scene.beats[frame.beat - 1] : nil) { [weak self] in self?.advance() }
        if frame.beat + 1 < scene.beats.count {
            narrator.prepare(scene.beats[frame.beat + 1], after: text)
        } else if lesson.scenes.indices.contains(frame.scene + 1) {
            narrator.prepare(lesson.scenes[frame.scene + 1].beats[0], after: nil)
        }
    }

    private func advance() {
        guard status == .playing, let frame, let scene else { return }
        if frame.beat + 1 < scene.beats.count {
            stack[stack.count - 1].beat += 1
            speak()
        } else {
            gap = Task { [weak self, sceneGap] in
                try? await Task.sleep(for: sceneGap)
                guard let self, !Task.isCancelled, self.status == .playing else { return }
                self.gap = nil
                self.stack[self.stack.count - 1].scene += 1
                self.stack[self.stack.count - 1].beat = 0
                self.speak()
            }
        }
    }

    func pause() {
        guard status == .playing else { return }
        gap?.cancel()
        gap = nil
        narrator.pause()
        stage.setPaused(true)
        status = .paused
    }

    func resume() {
        guard status == .paused else { return }
        if narrator.resume() {
            stage.setPaused(false)
            status = .playing
        } else {
            speak()
        }
    }

    func toggle() { status == .playing ? pause() : resume() }

    func seek(scene index: Int) {
        guard let lesson, lesson.scenes.indices.contains(index) else { return }
        silence()
        stack[stack.count - 1].scene = index
        stack[stack.count - 1].beat = 0
        speak()
    }

    /// How far through the finished scenes playback is, from 0 to 1.
    var progress: Double {
        guard let frame, let lesson else { return 0 }
        if status == .finished { return 1 }
        let length = max(caption.utf16.count, 1)
        return Timeline(lesson.scenes).fraction(scene: frame.scene, beat: frame.beat,
                                                within: Double(word?.location ?? 0) / Double(length))
    }

    /// Jumps to any position, from 0 to 1.
    func seek(to fraction: Double) {
        guard let lesson, let spot = Timeline(lesson.scenes).spot(at: fraction) else { return }
        jump(scene: spot.scene, beat: spot.beat, within: spot.within)
    }

    func stepSentence(_ delta: Int) {
        guard let frame, let lesson else { return }
        let all = lesson.scenes.indices.flatMap { s in lesson.scenes[s].beats.indices.map { (s, $0) } }
        guard let i = all.firstIndex(where: { $0 == (frame.scene, frame.beat) }), all.indices.contains(i + delta) else { return }
        jump(scene: all[i + delta].0, beat: all[i + delta].1)
    }

    private func jump(scene: Int, beat: Int, within: Double = 0) {
        silence()
        stack[stack.count - 1].scene = scene
        stack[stack.count - 1].beat = beat
        speak()
        if within > 0 { narrator.skip(to: within) }
    }

    func step(_ delta: Int) { if let frame { seek(scene: frame.scene + delta) } }

    /// Returns to an earlier video in the path, at the sentence where it was paused.
    func goBack(to depth: Int) {
        guard stack.indices.contains(depth), depth < stack.count - 1 else { return }
        silence()
        stack = Array(stack.prefix(depth + 1))
        speak()
    }
    func goBack() { goBack(to: stack.count - 2) }

    func close() {
        silence()
        stack = []
        status = .idle
    }

    func delete(_ id: UUID) {
        let removed = store.delete(id)
        for r in removed {
            tasks[r]?.cancel()
            tasks[r] = nil
            generating.remove(r)
            errors[r] = nil
            places[r] = nil
            log.remove(r)
        }
        if stack.contains(where: { removed.contains($0.lessonID) }) { close() }
    }

    private func silence() {
        for f in stack { places[f.lessonID] = f }
        if let frame, scene == nil || status == .finished { places[frame.lessonID] = nil }
        gap?.cancel()
        gap = nil
        narrator.stop()
        word = nil
    }
}
