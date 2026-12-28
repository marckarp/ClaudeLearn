import ScreenCaptureKit
import WebKit
import AVFoundation
// Headless checks: no network, Keychain, microphone or sound.
// Usage: selfcheck logic | selfcheck visual <folder for screenshots>
import AppKit
import SwiftUI
@testable import LearnCore

var failures = 0
func check(_ ok: Bool, _ name: String) {
    print(ok ? "  ok   \(name)" : "  FAIL \(name)")
    if !ok { failures += 1 }
}

@MainActor final class FakeNarrator: Narrating {
    var onWord: ((NSRange) -> Void)?
    var spoken: [String] = []
    private var done: (() -> Void)?
    private var paused = false
    var onNotice: ((String?) -> Void)?
    func prepare(_ text: String, after previous: String?) {}
    func speak(_ text: String, after previous: String?, done: @escaping () -> Void) { spoken.append(text); self.done = done; paused = false }
    func pause() { paused = true }
    func resume() -> Bool { defer { paused = false }; return done != nil }
    func stop() { done = nil }
    func finishSentence() { let d = done; done = nil; d?() }
}

func chunks(_ s: String, _ n: Int) -> [String] {
    var out: [String] = [], rest = Substring(s)
    while !rest.isEmpty { out.append(String(rest.prefix(n))); rest = rest.dropFirst(n) }
    return out
}
func settle(_ ms: Int = 60) async { try? await Task.sleep(for: .milliseconds(ms)) }

@MainActor func logic() async throws {
    print("Parser")
    var parser = LessonParser(), scenes = 0, title = ""
    for c in chunks(Demo.text, 7) {
        for e in parser.feed(c) {
            switch e { case .title(let t): title = t; case .scene: scenes += 1 }
        }
    }
    check(scenes == 3 && title == "Why the sky is blue", "reads scenes from small chunks")
    var p2 = LessonParser()
    let odd = p2.feed("<lesson title=\"a\"><scene><title>T</title><beat>x &lt; y &amp; z</beat><visual><svg><title>inner</title></svg></visual></scene>")
    if case .scene(let s)? = odd.last { check(s.title == "T" && s.beats == ["x < y & z"], "unescapes narration, ignores SVG title") }
    else { check(false, "unescapes narration, ignores SVG title") }

    print("Stream decoder")
    var d = StreamDecoder()
    check(try d.event(from: #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"hi"}}"#) == .text("hi"), "text")
    check(try d.event(from: #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"x"}}"#) == .thinking("x"), "keeps thinking separate")
    _ = try d.event(from: #"data: {"type":"message_stop"}"#)
    check(d.finished, "end of message")
    do { _ = try d.event(from: #"data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}"#); check(false, "refusal") }
    catch { check(error as? ClaudeError == .refused, "refusal") }

    print("Services")
    let ask = GenerationRequest(prompt: "p", effort: "low")
    func body(_ r: URLRequest) -> [String: Any] { (try? JSONSerialization.jsonObject(with: r.httpBody!)) as? [String: Any] ?? [:] }
    let other = try Claude.urlRequest(ask, key: "sk-abc", server: Server(typed: "claude.example.com/v1/"), model: "m")
    check(other.url?.host() == "claude.example.com" && other.url?.path() == "/v1/messages" && other.value(forHTTPHeaderField: "Authorization") == "Bearer sk-abc"
        && other.value(forHTTPHeaderField: "x-api-key") == nil && body(other)["fallbacks"] == nil && body(other)["model"] as? String == "m", "another server's key goes only to that server")
    let direct = try Claude.urlRequest(ask, key: "sk-ant-abc", server: .anthropic, model: Claude.model)
    check(direct.url?.host() == "api.anthropic.com" && direct.value(forHTTPHeaderField: "x-api-key") == "sk-ant-abc"
        && direct.value(forHTTPHeaderField: "Authorization") == nil && body(direct)["fallbacks"] as? String == "default", "Anthropic key goes only to Anthropic")
    let said = Claude.describe("Bad key sk-abc123 or tok-9 given", status: 401, host: "claude.example.com", key: "tok-9")
    check(said == "claude.example.com: Bad key [key] or [key] given", "errors name the service and hide the key")
    let ranked = Claude.rank(["example/claude-haiku-4-5-v1", "example/claude-opus-4-20250514", "meta/llama", "example/claude-sonnet-5",
                              "example/bedrock-claude-opus-4-7", "example/claude-opus-5", "example/claude-fable-5"])
    check(ranked.first == "example/claude-opus-5" && ranked[1].hasSuffix("opus-4-7") && ranked.count == 6, "picks the newest Opus (\(ranked.first ?? "none"))")

    do { _ = try Claude.urlRequest(ask, key: "sk-abc", server: .anthropic, model: "m"); check(false, "another service's key is never sent to Anthropic") }
    catch { check(error as? ClaudeError == .needsServer, "another service's key is never sent to Anthropic") }
    func server(_ t: String) -> String? { (try? Server(typed: t))?.base }
    check(server(" ") == "https://api.anthropic.com" && server("https://a.example.com/v1/messages") == "https://a.example.com"
        && server("https://a.example.com/team/") == "https://a.example.com/team" && server("http://localhost:4000") == "http://localhost:4000", "reads server addresses")
    check(server("http://a.example.com") == nil && server("https://") == nil && server("ftp://a.example.com") == nil, "refuses addresses that would expose a key")

    let oldServer = UserDefaults.standard.string(forKey: Server.setting)
    defer { UserDefaults.standard.set(oldServer, forKey: Server.setting) }
    UserDefaults.standard.set("https://claude.example.com", forKey: Server.setting)
    try await fakeServer()
    try await research()
    try await sections()
    print("Playback and follow-ups")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("learn-check-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = LessonStore(folder: folder), narrator = FakeNarrator()
    var requests: [GenerationRequest] = []
    var feeds: [AsyncThrowingStream<StreamEvent, Error>.Continuation] = []
    let player = Player(store: store, stage: StageController(), narrator: narrator, sceneGap: .milliseconds(1)) { r in
        requests.append(r)
        return AsyncThrowingStream { feeds.append($0) }
    }
    player.create("Why is the sky blue?")
    await settle()
    check(player.status == .waiting, "waits while the first scene is made")
    let cut = Demo.text.range(of: "</scene>")!.upperBound
    feeds[0].yield(.thinking("Start with a puzzle."))
    feeds[0].yield(.text(String(Demo.text[..<cut])))
    await settle()
    check(player.status == .playing && player.generating.count == 1, "starts playing before the rest is ready")
    for _ in 0..<3 { narrator.finishSentence(); await settle() }
    check(player.status == .waiting && player.frame?.scene == 1, "waits for the next scene")
    feeds[0].yield(.text(String(Demo.text[cut...]))); feeds[0].finish()
    await settle()
    check(player.status == .playing && player.lesson?.isComplete == true, "continues when it arrives")
    narrator.finishSentence()
    player.pause()
    check(player.status == .paused && player.frame?.beat == 1, "pauses mid-scene")
    player.ask("What is a wave?")
    await settle()
    check(player.isFollowUp && player.status == .waiting, "question starts a follow-up")
    check(requests[1].prompt.contains("Sentence being spoken: Blue light's waves are much shorter."), "follow-up knows the exact sentence")
    feeds[1].yield(.text(Demo.text)); feeds[1].finish()
    await settle()
    player.pause(); player.ask("Deeper?"); await settle()
    check(player.stack.count == 3, "follow-ups can be nested")
    feeds[2].finish(throwing: ClaudeError.api(401, "bad key")); await settle()
    check(player.status == .failed && player.error?.contains("rejected") == true, "shows errors")
    player.retry(); await settle()
    check(player.status == .waiting && requests.count == 4 && requests[3].prompt.contains("Deeper?"), "can retry")
    player.stopMaking()
    check(player.status == .failed && player.generating.isEmpty && player.error == "Stopped.", "can stop a video being made")
    let first = player.log.items[player.stack[0].lessonID]
    check(first?.thinking == "Start with a puzzle." && first?.ended != nil
        && first?.steps.contains { $0.text == "Finished scene 3: Blue from every direction" } == true, "records what Claude did")
    var half = Activity()
    half.draft = "<scene>\n<title>A &amp; B</title><beat>One.</beat><beat>Tw"
    check(half.preview.title == "A & B" && half.preview.beats == ["One.", "Tw"] && half.preview.drawing == 0, "shows a scene as it is written")
    player.goBack(to: 0)
    check(player.frame?.scene == 1 && player.frame?.beat == 1 && narrator.spoken.last == "Blue light's waves are much shorter.", "returns to the paused sentence")
    player.seek(scene: 2)
    for _ in 0..<3 { narrator.finishSentence(); await settle() }
    check(player.status == .finished, "finishes")
    let root = player.stack[0].lessonID
    check(LessonStore(folder: folder).lessons.count == 3, "lessons are saved")
    player.delete(root)
    check(store.lessons.isEmpty && player.stack.isEmpty && LessonStore(folder: folder).lessons.isEmpty, "delete removes follow-ups too")

    try await clipVoice()
    try await terminalRequests(folder)
}

/// Checks the path from the `learn-video` command to a video in the window that asked.
@MainActor func terminalRequests(_ folder: URL) async throws {
    print("Videos asked for from the terminal")
    let asked = try VideoCommand.parse(["--length", "full", "--question", " Why 0.176? ", "--context", "-"], window: "w1") { "tolerance = 0.176\n" }
    check(asked == VideoRequest(window: "w1", question: "Why 0.176?", context: "tolerance = 0.176", short: false), "reads the command's options and piped context")
    check((try? VideoCommand.parse(["--question", "q"], window: "w1") { "" })?.short == true, "a short video unless told otherwise")
    check((try? VideoCommand.parse(["--question", "q"], window: nil) { "" }) == nil
          && (try? VideoCommand.parse(["--length", "long", "--question", "q"], window: "w") { "" }) == nil
          && (try? VideoCommand.parse(["--context", "c"], window: "w") { "" }) == nil, "refuses a request with no window, length or question")
    let long = try VideoCommand.parse(["--question", "q", "--context", String(repeating: "x", count: 20_000)], window: "w") { "" }
    check(long.context.count == VideoCommand.contextLimit, "trims very long context")

    let inbox = folder.appendingPathComponent("requests")
    var arrived: [VideoRequest] = []
    let watcher = InboxWatcher(folder: inbox) { arrived += VideoInbox.take(from: inbox) }
    try VideoInbox.send(asked, to: inbox)
    try VideoInbox.send(VideoRequest(window: "w2", question: "second"), to: inbox)
    for _ in 0..<40 where arrived.count < 2 { await settle(25) }
    check(arrived.count == 2 && arrived.contains(asked) && VideoInbox.take(from: inbox).isEmpty, "requests reach the app once")
    _ = watcher

    let short = Prompts.lesson("Why 0.176?", context: "tolerance = 0.176", short: true)
    check(short.question == nil && short.prompt.contains("exactly 1 scene") && short.prompt.contains("<material>\ntolerance = 0.176"), "a short video is one scene, made from the context")
    let full = Prompts.lesson("Why 0.176?", context: "tolerance = 0.176")
    check(full.question?.contains("tolerance = 0.176") == true && Prompts.plan(full.question!).prompt.contains("<material>"), "a full video plans with the context")
    check(Prompts.lesson("Why?").question == "Why?", "no context leaves the question as it was")

    var sent: [GenerationRequest] = []
    let store = LessonStore(folder: folder.appendingPathComponent("terminal"))
    let player = Player(store: store, stage: StageController(), narrator: FakeNarrator()) { request in
        sent.append(request)
        return AsyncThrowingStream { $0.finish(throwing: ClaudeError.interrupted) }
    }
    player.create("Why 0.176?", context: "tolerance = 0.176", short: true)
    await settle()
    player.retry()
    await settle()
    check(sent.count == 2 && sent[1].prompt == sent[0].prompt && store.lessons.first?.short == true, "trying again keeps the context and length")
    let old = try JSONDecoder().decode(Lesson.self, from: Data(#"{"id":"\#(UUID().uuidString)","title":"t","question":"q","createdAt":0,"scenes":[],"isComplete":true}"#.utf8))
    check(old.context == nil && old.short == nil, "opens videos saved before this")

    player.create("From a session", session: "abc", folder: "/tmp")
    await settle()
    let saved = LessonStore(folder: folder.appendingPathComponent("terminal")).lessons.first { $0.question == "From a session" }
    check(saved?.session == "abc" && saved?.folder == "/tmp", "a video remembers the conversation that asked for it")

    let deck = TerminalDeck(standIn: "sleep 5")
    let fresh = deck.current
    deck.show(session: "s1", folder: "/tmp")
    let one = deck.current
    check(one !== fresh && one.claudeID == "s1" && one.folder.path == "/tmp" && one.window == deck.id, "opening a video brings back its conversation, in its folder")
    deck.show(session: "s1", folder: nil)
    check(deck.current === one && deck.runningCount == 2, "the conversation already showing is left alone")
    deck.show(session: fresh.claudeID, folder: nil)
    check(deck.current === fresh && deck.runningCount == 2, "going back finds the earlier terminal still running")
    let project = folder.appendingPathComponent("project"), other = folder.appendingPathComponent("other")
    for f in [project, other] { try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
    deck.open(project)
    let inProject = deck.current
    check(inProject.folder.path == project.standardizedFileURL.path && deck.runningCount == 3, "picking a project starts a conversation there and keeps the others")
    deck.open(other)
    deck.open(project)
    check(deck.current === inProject, "picking a project again returns to its conversation")
    let prefs = UserDefaults(suiteName: "learn-selfcheck-\(UUID().uuidString)")!
    for f in [project, other, project, folder.appendingPathComponent("gone")] { RecentFolders.note(f, in: prefs) }
    check(RecentFolders.list(prefs).map(\.lastPathComponent) == ["project", "other"], "recent projects: newest first, once each, missing ones left out")
    for n in 2...5 { deck.show(session: "s\(n)", folder: nil) }
    check(deck.runningCount == TerminalDeck.keep, "only a few conversations are kept running")

    let app = AppModel(store: store, narrator: FakeNarrator(), key: nil, spare: { FakeNarrator() })
    let first = app.claimPlayer(), second = app.claimPlayer()
    check(first === app.player && second !== first, "each new window gets its own player")
}

/// Checks that a full video is planned, made in parallel, and handed over in order.
@MainActor func sections() async throws {
    print("Parallel sections")
    let plan = """
    <plan title="A &amp; B"><shared>Blue is data.</shared>
    <section title="One">First</section><section title="Two">Second</section>
    <section title="Three">Third</section><section title="Four">Fourth</section></plan>
    """
    final class Tally: @unchecked Sendable { let lock = NSLock(); var running = 0, most = 0, failedOnce = false, asked = 0 }
    let tally = Tally()
    let source: Director.Source = { request in
        AsyncThrowingStream { out in
            Task {
                guard let m = request.prompt.firstMatch(of: #/Make only scene (\d)/#), let n = Int(m.1) else {
                    out.yield(.text(plan)); out.finish(); return
                }
                tally.lock.withLock { tally.asked += 1; tally.running += 1; tally.most = max(tally.most, tally.running) }
                // Later sections finish sooner, and section 3 fails the first time.
                try await Task.sleep(for: .milliseconds(n == 1 ? 300 : 60))
                let fail = tally.lock.withLock { () -> Bool in
                    tally.running -= 1
                    if n == 3, !tally.failedOnce { tally.failedOnce = true; return true }
                    return false
                }
                if fail { out.finish(throwing: ClaudeError.interrupted); return }
                out.yield(.text("<lesson title=\"x\"><scene><title>S\(n)</title><beat>Hi.</beat><visual><svg></svg></visual></scene></lesson>"))
                out.finish()
            }
        }
    }
    var parser = LessonParser(), found: [String] = []
    for try await event in Director.stream(Prompts.lesson("q"), from: source) {
        guard case .text(let t) = event else { continue }
        for e in parser.feed(t) {
            switch e {
            case .title(let t): found.append(t)
            case .scene(let s): found.append(s.title)
            }
        }
    }
    check(found == ["A & B", "S1", "S2", "S3", "S4"], "sections arrive in order")
    check(tally.most == 3, "three are made at once")
    check(tally.asked == 5, "a failed section is tried again")
}

/// Uses the real voice model, so it downloads it the first time.
@MainActor func kokoro() async throws {
    print("Kokoro")
    let voice = KokoroVoice(), text = "A GPU draws 60 pictures every second."
    let started = Date()
    await voice.begin()
    var clip: SpeechClip?
    for _ in 0..<8 where clip == nil { clip = try? await voice.clip(text, voice: "af_heart") }
    guard let clip else { check(false, "speaks"); return }
    print("  ready after \(Date().timeIntervalSince(started)) s")
    let audio = try AVAudioPlayer(data: clip.audio)
    let words = clip.words
    check(audio.duration > 1.5 && audio.duration < 6, "speaks (\(audio.duration) s)")
    check(words.count == 7 && zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start } && words.last!.start < audio.duration, "times each word")
    print("  " + words.map { "\((text as NSString).substring(with: $0.range)) \(String(format: "%.2f", $0.start))" }.joined(separator: ", "))
    for v in KokoroVoice.voices { let c = try? await voice.clip("Hello.", voice: v.id); check(c != nil, v.name) }
    check(KokoroVoice.speaks(text) && !KokoroVoice.speaks("La lumière du soleil contient toutes les couleurs."), "leaves other languages to the Mac voice")
}

@MainActor func timeline() async throws {
    print("Timeline")
    let store = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let demo = Demo.lesson(), line = Timeline(demo.scenes)
    var exact = true
    for (s, scene) in demo.scenes.enumerated() { for b in scene.beats.indices {
        let spot = line.spot(at: line.fraction(scene: s, beat: b, within: 0.5))
        if spot?.scene != s || spot?.beat != b || abs((spot?.within ?? 0) - 0.5) > 0.01 { exact = false }
    } }
    check(exact, "every position maps to its sentence")
    store.add(demo)
    let player = Player(store: store, stage: StageController(), narrator: FakeNarrator()) { _ in AsyncThrowingStream { $0.finish() } }
    player.open(demo.id)
    let host = NSHostingView(rootView: Scrubber(player: player, speech: player.speech, speed: 1).frame(width: 600, height: 40).padding(.top, 90))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 130), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host
    // Clicks only register in a visible window.
    window.setFrameOrigin(NSPoint(x: 40, y: 120))
    window.level = .floating
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    await settle(500)
    func snap(_ name: String) throws {
        let r = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: r)
        try png(r, URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent(name + ".png"))
    }
    var target: NSView?
    func mouse(_ type: NSEvent.EventType, _ x: Double) {
        // This process can't become active, so macOS drops its clicks. Find the view under the pointer and tell it directly.
        let at = NSPoint(x: x, y: 20)
        let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        if type == .leftMouseDown { target = host.hitTest(host.superview!.convert(at, from: nil)) }
        switch type {
        case .leftMouseDown: target?.mouseDown(with: event)
        case .leftMouseDragged: target?.mouseDragged(with: event)
        default: target?.mouseUp(with: event)
        }
    }
    mouse(.leftMouseDown, 300); await settle(50); mouse(.leftMouseUp, 300); await settle(100)
    let middle = line.spot(at: 0.5)!
    check(player.frame?.scene == middle.scene && player.frame?.beat == middle.beat || abs(player.progress - 0.5) < 0.05, "clicking the middle goes to the middle")
    player.seek(to: 0.9)
    mouse(.leftMouseDown, 300); mouse(.leftMouseDragged, 200); await settle(100)
    try snap("timeline-drag")
    mouse(.leftMouseDragged, 60); await settle(50); mouse(.leftMouseUp, 60); await settle(100)
    check(player.frame?.scene == 0 && player.progress < 0.15, "dragging back goes near the start")
    mouse(.leftMouseDown, 555); mouse(.leftMouseUp, 555); await settle(100)
    check(player.frame?.scene == demo.scenes.count - 1, "clicking near the end works too")
    player.seek(to: 0)
    player.stepSentence(1); let after = player.frame
    player.stepSentence(-1)
    check(after != player.frame && player.status == .playing, "arrow keys move by sentence")
    player.pause(); player.seek(to: 1)
    check(player.frame?.scene == demo.scenes.count - 1 && player.status == .playing, "can jump to the end while paused")
    player.seek(to: 0.55)
    await settle(200)
    try png({ let r = host.bitmapImageRepForCachingDisplay(in: host.bounds)!; host.cacheDisplay(in: host.bounds, to: r); return r }(),
            URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("timeline.png"))
}

/// Clicks a control by its label: finds where it is, asks the window what's at that spot, and clicks that.
@MainActor func press(_ label: String, in window: NSWindow) async -> Bool {
    func find(_ v: NSView) -> ClickArea.Area? {
        if let a = v as? ClickArea.Area, a.accessibilityLabel() == label, a.window != nil { return a }
        return v.subviews.lazy.compactMap(find).first
    }
    let root = window.contentView!.superview!
    guard let area = find(root) else { print("  can't find \(label)"); return false }
    let at = area.convert(NSPoint(x: area.bounds.midX, y: area.bounds.midY), to: nil)
    let hit = root.hitTest(root.superview?.convert(at, from: nil) ?? at)
    guard hit === area else { print("  \(label) is covered by \(hit.map { String(describing: type(of: $0)) } ?? "nothing")"); return false }
    hit?.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
    await settle(600)
    return true
}

/// The window with its terminal, at a few widths, in the dark appearance. A stand-in program fills the terminal.
@MainActor func terminalWindow() async throws {
    print("Window with a terminal")
    let out = URL(fileURLWithPath: CommandLine.arguments[2])
    let store = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var demo = Demo.lesson(); demo.title = "How SSRIs Work"; store.add(demo)
    let app = AppModel(store: store, narrator: FakeNarrator(), key: "sk-fake")
    let filler = #"printf '\033[1mClaude Code\033[0m v2.1\n/Users/you/project\n\n> explain the tolerance rule with a quick video\n\n'; "#
        + #"for i in 1 2 3 4 5 6 7 8; do echo "  $i  The router scores both models and keeps the cheaper one when it is close enough to the best."; done; printf '\n> '; sleep 20"#
    let deck = TerminalDeck(standIn: filler)
    let terminal = deck.current
    UserDefaults.standard.set(true, forKey: "showClaude")
    UserDefaults.standard.set("terminal", forKey: "sideTab")
    let host = NSHostingController(rootView: RootView(app: app, store: store, player: app.player, terminals: deck))
    let window = NSWindow(contentViewController: host)
    window.appearance = NSAppearance(named: .darkAqua)
    window.styleMask = [.titled, .resizable, .closable, .fullSizeContentView]
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    for (name, width, playing) in [("home-1400", 1400.0, false), ("home-1120", 1120.0, false), ("playing-1260", 1260.0, true)] {
        if playing { app.player.open(demo.id); app.player.pause() }
        window.setFrame(NSRect(x: 40, y: 80, width: width, height: 800), display: true)
        await settle(1500)
        let frame = window.contentView!.superview!
        let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try png(rep, out.appendingPathComponent("terminal-\(name).png"))
        let side = terminal.view.window == nil ? NSRect.zero : terminal.view.convert(terminal.view.bounds, to: nil)
        check(side.minX >= 0 && side.maxX <= frame.bounds.width + 0.5 && side.width > 300, "\(name): the terminal fits inside the window (\(Int(side.minX))…\(Int(side.maxX)) of \(Int(frame.bounds.width)))")
    }
    func width() -> CGFloat { terminal.view.window == nil ? 0 : terminal.view.convert(terminal.view.bounds, to: nil).width }
    let beside = width()
    deck.videoHidden = true
    await settle(1200)
    let alone = width()
    check(alone > beside + 300 && alone < window.frame.width, "hiding the video gives the terminal its room (\(Int(beside)) to \(Int(alone)))")
    deck.videoHidden = false
    await settle(1200)
    check(abs(width() - beside) < 2, "showing the video puts the terminal back beside it (\(Int(width())))")
    app.player.close()
    deck.videoHidden = true
    await settle(600)
    app.player.open(demo.id)
    await settle(1200)
    check(!deck.videoHidden && abs(width() - beside) < 2, "opening a video brings the video back")
}

/// The whole window with a video playing, as in the real app: words are highlighted many times a second.
/// Everything must stay inside the window, whatever sizes the side panels were dragged to.
@MainActor func fit() async throws {
    print("Panels fit the window")
    let store = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var demo = Demo.lesson(); demo.title = "Inside Learn: Two Claudes, One Command"; store.add(demo)
    let app = AppModel(store: store, narrator: FakeNarrator(), key: "sk-fake")
    let deck = TerminalDeck(standIn: "sleep 60")
    UserDefaults.standard.set(true, forKey: "showClaude")
    UserDefaults.standard.set("terminal", forKey: "sideTab")
    let host = NSHostingController(rootView: RootView(app: app, store: store, player: app.player, terminals: deck).frame(minWidth: PanelRoom.window, minHeight: 640))
    let window = NSWindow(contentViewController: host)
    window.styleMask = [.titled, .resizable, .closable, .fullSizeContentView]
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    func all<T: NSView>(_ v: NSView, _ type: T.Type) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all($0, type) } }
    func measure(_ name: String) {
        let root = window.contentView!.superview!, w = root.bounds.width
        let list = all(root, NSOutlineView.self).first?.enclosingScrollView
        let bar = list.map { $0.convert($0.bounds, to: nil) } ?? .zero
        let web = all(root, WKWebView.self).first.map { $0.convert($0.bounds, to: nil) } ?? .zero
        let term = deck.current.view.convert(deck.current.view.bounds, to: nil)
        func r(_ x: NSRect) -> String { "\(Int(x.minX))…\(Int(x.maxX))" }
        let ok = bar.minX >= -1 && bar.width > 150 && term.maxX <= w + 1 && (web == .zero || web.minX >= bar.maxX - 1 && web.maxX <= term.minX + 1)
        check(ok, "\(name): sidebar \(r(bar)), video \(r(web)), terminal \(r(term)) of \(Int(w))")
    }
    func size(_ w: Double, _ h: Double) async { window.setFrame(NSRect(x: 0, y: 40, width: w, height: h), display: true); await settle(700) }
    func drag(_ sidebar: Double, _ terminal: Double) async {
        for split in all(window.contentView!.superview!, NSSplitView.self) where split.isVertical && split.arrangedSubviews.count > 1 {
            if all(split.arrangedSubviews[0], NSOutlineView.self).first != nil { split.setPosition(sidebar, ofDividerAt: 0) }
        }
        UserDefaults.standard.set(terminal, forKey: "sideWidth")
        await settle(700)
    }
    UserDefaults.standard.removeObject(forKey: "sideWidth")
    defer { UserDefaults.standard.removeObject(forKey: "sideWidth") }
    app.player.open(demo.id); app.player.pause()
    for (w, h) in [(1400.0, 860.0), (1728, 1038), (1120, 640), (1120, 1038)] { await size(w, h); measure("\(Int(w))x\(Int(h))") }
    await size(1728, 1038); await drag(420, 1000); measure("both panels dragged wide")
    await size(1400, 860); measure("then window made smaller")
    await size(1120, 1000); measure("then narrow and tall")
    let v = window.contentView!.superview!, rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
    v.cacheDisplay(in: v.bounds, to: rep)
    try png(rep, URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("fit.png"))
    await size(1728, 1038); measure("then full size again")
    let picker = all(window.contentView!.superview!, NSSegmentedControl.self).first { $0.segmentCount == 3 }
    check(picker != nil, "the toolbar has the Video, Both, Claude switch")
    if let picker {
        func pick(_ i: Int) async { picker.selectedSegment = i; _ = picker.sendAction(picker.action, to: picker.target); await settle(900) }
        func termWidth() -> CGFloat { deck.current.view.window == nil ? 0 : deck.current.view.bounds.width }
        func hasVideo() -> Bool { !all(window.contentView!.superview!, WKWebView.self).isEmpty }
        app.player.toggle()
        await pick(2); check(!hasVideo() && termWidth() > 1200 && app.player.status == .paused, "Claude: fills the window and the video pauses (\(Int(termWidth())))")
        await pick(0); check(hasVideo() && termWidth() == 0, "Video: only the video")
        await pick(1); check(hasVideo() && termWidth() > 300, "Both: side by side (\(Int(termWidth())))")
        let bar = window.toolbar!.items.compactMap(\.view).map { $0.convert($0.bounds, to: nil) }
        check(bar.allSatisfy { $0.maxX <= window.frame.width }, "toolbar fits")
    }
    app.player.close(); await settle(500); app.player.open(demo.id); app.player.pause(); await settle(700); measure("video opened with wide panels")
    deck.videoHidden = true; await settle(600); deck.videoHidden = false; await settle(900); measure("video hidden and shown")
}
@MainActor func fullWindow() async throws {
    print("Full window while playing")
    let store = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let scenes = Demo.lesson().scenes
    func add(_ title: String, _ age: Double, _ branch: Branch? = nil) -> UUID {
        let l = Lesson(title: title, question: title, createdAt: Date(timeIntervalSinceNow: -age), branch: branch, scenes: scenes, isComplete: true)
        store.add(l); return l.id
    }
    _ = add("Why is the sky blue?", 50)
    let main = add("How GPUs Run an LLM", 40)
    let child = add("What a Clever CPU Core Means", 30, Branch(parentID: main, scene: 1, beat: 2))
    let grandchild = add("What Is a Branch?", 20, Branch(parentID: child, scene: 0, beat: 1))
    let voice = FakeNarrator()
    let app = AppModel(store: store, narrator: voice, key: "sk-fake")
    app.player.open(grandchild)
    let host = NSHostingController(rootView: RootView(app: app, store: store, player: app.player))
    let window = NSWindow(contentViewController: host)
    window.appearance = NSAppearance(named: .aqua)
    window.styleMask = [.titled, .resizable, .closable, .fullSizeContentView]
    window.setFrame(NSRect(x: 40, y: 80, width: 1180, height: 760), display: true)
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    var n = 0
    let words = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
        MainActor.assumeIsolated { n += 1; voice.onWord?(NSRange(location: n % 30, length: 3)) }
    }
    defer { words.invalidate() }
    await settle(1500)
    func all<T: NSView>(_ v: NSView, _ type: T.Type) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all($0, type) } }
    let root = window.contentView!.superview ?? window.contentView!
    guard let list = all(root, NSOutlineView.self).first else { check(false, "has the list"); return }
    func shot(_ name: String) throws {
        let v = list.enclosingScrollView!, r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: r)
        try png(r, URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent(name + ".png"))
    }
    check(list.numberOfRows == 5, "lists everything (\(list.numberOfRows) rows)")
    let playing = app.player.frame
    var redraws = 0
    let watch = app.player.objectWillChange.sink { redraws += 1 }
    await settle(1000)
    check(redraws == 0, "highlighting words doesn't redraw the window (\(redraws) in a second)")
    watch.cancel()
    let inner = "follow-ups of What a Clever CPU Core Means", outer = "follow-ups of How GPUs Run an LLM"
    check(await press("Hide " + inner, in: window) && list.numberOfRows == 4, "folds an inner group (\(list.numberOfRows) rows)")
    check(await press("Hide " + outer, in: window) && list.numberOfRows == 3, "folds a video (\(list.numberOfRows) rows)")
    await settle(1500); check(list.numberOfRows == 3, "stays folded (\(list.numberOfRows) rows)")
    check(app.player.frame == playing && app.player.status == .playing, "folding doesn't switch or stop the video")
    try shot("folded")
    check(await press("Show " + outer, in: window) && list.numberOfRows == 4, "unfolds, inner group still folded (\(list.numberOfRows) rows)")
    list.selectRowIndexes([3], byExtendingSelection: false); await settle(500)
    app.player.go(to: grandchild); await settle(700)
    check(list.numberOfRows == 5 && list.selectedRow == 3, "opening a hidden follow-up reveals and highlights it")
    try shot("unfolded")
    check(await press("Fold all", in: window) && list.numberOfRows == 3, "fold all (\(list.numberOfRows) rows)")
    check(await press("Unfold all", in: window) && list.numberOfRows == 5, "unfold all (\(list.numberOfRows) rows)")
    let split = all(root, NSSplitView.self)
    func sidebarWidth() -> Double { list.enclosingScrollView.map { $0.window == nil || $0.isHiddenOrHasHiddenAncestor ? 0 : max(0, $0.convert($0.bounds, to: nil).maxX) } ?? 0 }
    check(sidebarWidth() > 150, "the sidebar starts open")
    (split.first { ($0.delegate as? NSSplitViewController)?.splitViewItems.first?.behavior == .sidebar }?.delegate as? NSSplitViewController)?.toggleSidebar(nil)
    await settle(1200)
    check(sidebarWidth() < 20, "the whole sidebar hides")
}

/// Clicks through the nested list: `selfcheck sidebar folder`
@MainActor func sidebar() async throws {
    print("Sidebar")
    let store = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let scenes = Demo.lesson().scenes
    func add(_ title: String, _ age: Double, _ branch: Branch? = nil) -> UUID {
        let l = Lesson(title: title, question: title, createdAt: Date(timeIntervalSinceNow: -age), branch: branch, scenes: scenes, isComplete: true)
        store.add(l); return l.id
    }
    let other = add("Why is the sky blue?", 50)
    let main = add("How GPUs Run an LLM", 40)
    let child = add("What a Clever CPU Core Means", 30, Branch(parentID: main, scene: 1, beat: 2))
    let grandchild = add("What Is a Branch?", 20, Branch(parentID: child, scene: 0, beat: 1))
    let player = Player(store: store, stage: StageController(), narrator: FakeNarrator()) { _ in AsyncThrowingStream { $0.finish() } }
    player.open(main)
    let host = NSHostingView(rootView: Sidebar(store: store, player: player))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host
    await settle(600)
    func table(_ v: NSView) -> NSTableView? { (v as? NSTableView) ?? v.subviews.lazy.compactMap(table).first }
    guard let list = table(host) else { check(false, "has a list"); return }
    check(list.numberOfRows == 5, "shows follow-ups nested (\(list.numberOfRows) rows with the heading)")
    var opened: [UUID?] = []
    for row in 0..<list.numberOfRows {
        list.selectRowIndexes([row], byExtendingSelection: false)
        await settle(150)
        opened.append(player.frame?.lessonID)
    }
    check(Array(opened.dropFirst()) == [main, child, grandchild, other], "choosing a row opens that video")
    player.go(to: grandchild)
    check(player.stack.map(\.lessonID) == [main, child, grandchild], "a follow-up keeps its path back")
    player.go(to: main)
    check(player.frame == .init(lessonID: main, scene: 1, beat: 2), "its video resumes where you asked")
    player.seek(scene: 2); player.go(to: other); player.go(to: main)
    check(player.frame?.scene == 2, "switching videos keeps your place")
    player.go(to: grandchild)
    await settle(300)
    try png({ let r = host.bitmapImageRepForCachingDisplay(in: host.bounds)!; host.cacheDisplay(in: host.bounds, to: r); return r }(),
            URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("sidebar.png"))
}

/// Draws each beat of a saved reply: `selfcheck preview reply.txt folder`
@MainActor func preview() async throws {
    let out = URL(fileURLWithPath: CommandLine.arguments[3])
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let stage = StageController()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = stage.webView
    stage.setStill(true)
    await settle(600)
    var parser = LessonParser(), n = 0
    for event in parser.feed(try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)) {
        guard case .scene(let scene) = event else { continue }
        n += 1
        for beat in scene.beats.indices {
            stage.show(scene, beat: beat)
            await settle(150)
            let image = try await stage.webView.takeSnapshot(configuration: nil)
            try png(NSBitmapImageRep(data: image.tiffRepresentation!)!, out.appendingPathComponent("s\(n)-b\(beat + 1).png"))
        }
    }
}

/// Stands in for another server: rejects thinking options, as an old model would, then streams a reply.
final class FakeServer: URLProtocol {
    static var paths: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let s = request.httpBodyStream {
            s.open()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true { let n = s.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(contentsOf: buffer[..<n]) }
        }
        let sent = String(decoding: body, as: UTF8.self)
        let options = String(decoding: body, as: UTF8.self).contains("adaptive")
        Self.paths.append(request.url!.path + (options ? "+thinking" : ""))
        let reply = request.url!.path == "/v1/models" ? (200, #"{"data":[{"id":"example/claude-opus-5"}]}"#)
            : options ? (400, #"{"error":{"message":"unsupported"}}"#)
            : sent.contains("bad-model") ? (403, #"{"error":{"message":"key sk-secret1 not allowed to use bad-model"}}"#)
            : sent.contains("Reply with OK") ? (200, #"{"model":"claude-opus-5","content":[]}"#)
            : (200, """
            data: {"type":"message_start","message":{"model":"claude-opus-5"}}

            data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hello"}}

            data: {"type":"message_stop"}


            """)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor func fakeServer() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FakeServer.self]
    Claude.session = URLSession(configuration: config)
    defer { Claude.session = .shared }
    var events: [StreamEvent] = []
    for try await e in Claude.stream(GenerationRequest(prompt: "p", effort: "low"), key: "sk-fake") { events.append(e) }
    check(events == [.status("Asking example/claude-opus-5"), .status("Retrying with simpler settings"),
                     .status("Connected to claude-opus-5"), .text("hello")], "streams a reply from another server")
    check(FakeServer.paths == ["/v1/models", "/v1/messages+thinking", "/v1/messages"], "retries when a model rejects thinking options")
    let old = UserDefaults.standard.string(forKey: "claudeModel")
    defer { UserDefaults.standard.set(old, forKey: "claudeModel") }
    let works = try await Claude.test(key: "sk-fake")
    check(works == "claude.example.com answered using claude-opus-5.", "the key test names the service and model")
    UserDefaults.standard.set("bad-model", forKey: "claudeModel")
    do { _ = try await Claude.test(key: "sk-fake"); check(false, "the key test reports a refused model") }
    catch { check(error.localizedDescription.contains("not allowed to use bad-model") && !error.localizedDescription.contains("secret1"), "the key test reports a refused model and hides the key") }
}

/// Plays a server without web search, and Wikipedia, to test looking things up.
final class FakeLibrary: URLProtocol {
    static var bodies: [String] = [], agents: Set<String> = [], needed = true
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let s = request.httpBodyStream {
            s.open()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true { let n = s.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(contentsOf: buffer[..<n]) }
        }
        let sent = String(decoding: body, as: UTF8.self), url = request.url!
        var status = 200, reply = ""
        if url.host()!.hasSuffix("wikipedia.org") {
            Self.agents.insert(request.value(forHTTPHeaderField: "User-Agent") ?? "")
            reply = url.query()!.contains("list=search")
                ? #"{"query":{"search":[{"title":"C++","snippet":"<span>C++<\/span> &amp; more"}]}}"#
                : #"{"query":{"pages":[{"title":"C++","extract":"C++26 is current.","fullurl":"https://en.wikipedia.org/wiki/C%2B%2B"}]}}"#
        } else if url.path == "/v1/models" {
            reply = #"{"data":[{"id":"example/claude-opus-5"}]}"#
        } else {
            Self.bodies.append(sent)
            func call(_ n: Int, _ tool: String, _ input: String) -> String {
                #"{"stop_reason":"tool_use","content":[{"type":"thinking","thinking":"","signature":"sig\#(n)"},{"type":"tool_use","id":"t\#(n)","name":"\#(tool)","input":\#(input)}]}"#
            }
            if sent.contains("web_search_20250305") || sent.contains("output_config") { status = 400; reply = #"{"error":{"message":"unsupported"}}"# }
            else if !Self.needed { reply = #"{"stop_reason":"end_turn","content":[{"type":"text","text":"NONE"}]}"# }
            else if !sent.contains("t1") { reply = call(1, "search_wikipedia", #"{"query":"C++ version"}"#) }
            else if !sent.contains("t2") { reply = call(2, "read_wikipedia", #"{"title":"C++","language":"../x"}"#) }
            else { reply = #"{"stop_reason":"end_turn","content":[{"type":"text","text":"<notes>C++26 is current.</notes>"}]}"# }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor func research() async throws {
    print("Looking things up")
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FakeLibrary.self]
    Claude.session = URLSession(configuration: config)
    defer { Claude.session = .shared }
    var steps: [String] = []
    let found = try await Research.find("What's new in C++?", key: "sk-fake") { steps.append($0) }
    check(found == Findings(notes: "C++26 is current.", sources: [Source(title: "C++ (Wikipedia)", url: "https://en.wikipedia.org/wiki/C%2B%2B")]),
          "another server gets its facts and sources from Wikipedia")
    check(steps == ["Searching Wikipedia: C++ version", "Reading Wikipedia: C++"], "each lookup is shown")
    check(FakeLibrary.bodies.last?.contains("sig1") == true && FakeLibrary.bodies.last?.contains("sig2") == true, "earlier replies go back unchanged")
    check(FakeLibrary.bodies.last?.contains("C++ & more") == true, "search results are plain text")
    check(FakeLibrary.agents == ["ClaudeLearn/0.2 (macOS app)"], "Wikipedia is told only the app's name")
    FakeLibrary.needed = false
    let none = try await Research.find("Why is the sky blue?", key: "sk-fake") { _ in }
    check(none == nil, "Claude can decide nothing needs looking up")
    FakeLibrary.needed = true

    check(Claude.label("aws/example/bedrock-claude-opus-5-5") == "Opus 5.5" && Claude.label("claude-haiku-4-5-20251001") == "Haiku 4.5"
          && Claude.label("claude-sonnet-5") == "Sonnet 5" && Claude.label("other") == "other", "model names are short")
    check(Source(title: "x", url: "file:///etc/hosts").link == nil, "only web addresses become links")

    check(!PublicPage.isPublic(v4: 0x0A000001) && !PublicPage.isPublic(v4: 0xAC100001) && !PublicPage.isPublic(v4: 0xA9FEA9FE) && PublicPage.isPublic(v4: 0x08080808),
          "tells private addresses from public ones")
    check(PublicPage.plain("<head><title>t</title></head><script>x<1</script><p>A &amp; <b>B</b></p><p>C</p>") == "A & B\nC", "turns a page into plain text")
    let old = UserDefaults.standard.object(forKey: Research.setting)
    defer { UserDefaults.standard.set(old, forKey: Research.setting) }
    UserDefaults.standard.set(true, forKey: Research.setting)
    var topics: [String] = [], prompts: [String] = [], fail = false
    let store = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let player = Player(store: store, stage: StageController(), narrator: FakeNarrator(), find: { topic, _ in
        topics.append(topic)
        if fail { throw URLError(.notConnectedToInternet) }
        return Findings(notes: "FACT \(topics.count)", sources: [Source(title: "S", url: "https://example.com")])
    }) { request in
        prompts.append(request.prompt)
        return AsyncThrowingStream {
            $0.yield(.text("<lesson title=\"T\"><scene><title>A</title><beat>One.</beat><visual><svg></svg></visual></scene></lesson>")); $0.finish()
        }
    }
    func made(_ n: Int) async { for _ in 0..<200 where prompts.count < n || !player.generating.isEmpty { try? await Task.sleep(for: .milliseconds(10)) } }
    player.create("Newest C++?"); await made(1)
    check(prompts.last?.contains("FACT 1") == true && player.lesson?.sources?.count == 1, "a video is built from what was looked up")
    player.ask("And before that?"); await made(2)
    check(topics.last?.contains("Newest C++?") == true && prompts.last?.contains("FACT 1") == true && prompts.last?.contains("FACT 2") == true,
          "a follow-up looks things up and keeps the first video's facts")
    player.create("How does it work?", context: "SECRET PLAN", session: "s"); await made(3)
    player.ask("Which part?"); await made(4)
    check(topics.count == 2, "videos about your own work never go to a search")
    check(prompts.last?.contains("SECRET PLAN") == true, "a follow-up gets Claude Code's original notes")
    fail = true
    player.create("Offline?"); await made(5)
    check(topics.count == 3 && player.lesson?.isComplete == true, "a failed lookup still makes the video")
    UserDefaults.standard.set(false, forKey: Research.setting)
    player.create("Off?"); await made(6)
    check(topics.count == 3 && prompts.count == 6, "turning it off skips the lookup")
}

/// What the terminal shows on a Mac without Claude Code.
@MainActor func missingClaude() async throws {
    print("Without Claude Code")
    func session(_ program: String) async -> TerminalSession {
        let s = TerminalSession(window: "w", standIn: TerminalSession.command(program))
        s.start()
        for _ in 0..<40 where !s.needsClaude { await settle(50) }
        return s
    }
    let found = await session("true")
    check(!found.needsClaude, "says nothing when Claude Code is there")
    found.stop()
    let missing = await session("no-such-program-here")
    check(missing.needsClaude, "notices that Claude Code is missing")
    for width in [340.0, 700.0] {
        let host = NSHostingView(rootView: TerminalPane(session: missing).frame(width: width, height: 560))
        let window = NSWindow(contentRect: NSRect(x: 40, y: 80, width: width, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        await settle(500)
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try png(rep, URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("install-\(Int(width)).png"))
        window.orderOut(nil)
    }
    missing.restart()
    check(!missing.needsClaude, "Try again starts over")
    for _ in 0..<40 where !missing.needsClaude { await settle(50) }
    check(missing.needsClaude, "and still says so if it isn't there")
}

/// Real lookups, to check that Wikipedia and web pages still answer the way the app expects.
@MainActor func online() async throws {
    print("Online")
    let (hits, _) = try await Wikipedia.run("search_wikipedia", ["query": "C++ programming language"]) { _ in }
    check(hits.contains("C++") && !hits.contains("<span"), "finds articles")
    let (text, source) = try await Wikipedia.run("read_wikipedia", ["title": "C++"]) { _ in }
    check(text.count > 2000 && source?.url == "https://en.wikipedia.org/wiki/C%2B%2B", "reads an article")
    let (page, from) = try await PublicPage.read("https://www.swift.org/about/") { _ in }
    check(page.count > 500 && !page.contains("<div") && from.title.contains("Swift"), "opens a web page (\(from.title))")
    for bad in ["http://example.com", "https://localhost/x", "https://127.0.0.1/", "https://10.0.0.1/", "https://[::1]/", "https://192.168.1.1/", "https://0x7f.1/", "file:///etc/hosts", "https://a@example.com/"] {
        do { _ = try await PublicPage.read(bad) { _ in }; check(false, "refuses \(bad)") }
        catch { check(error is PublicPage.Refused, "refuses \(bad)") }
    }
}

/// A silent WAV, so nothing is audible.
func silence(_ seconds: Double) -> Data {
    let n = UInt32(seconds * 8000) * 2
    var d = Data()
    func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    d += Data("RIFF".utf8); put(36 + n); d += Data("WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
    put(UInt32(8000)); put(UInt32(16000)); put(UInt16(2)); put(UInt16(16)); d += Data("data".utf8); put(n)
    return d + Data(count: Int(n))
}

/// Makes silent speech with a word every 0.2 seconds.
final class FakeVoice: LocalVoice, @unchecked Sendable {
    var broken = false
    func clip(_ text: String, voice: String) async throws -> SpeechClip {
        if broken { throw VoiceError(text: "Kokoro is resting.") }
        var words: [(range: NSRange, start: Double)] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { _, r, _, _ in
            words.append((NSRange(r, in: text), Double(words.count) * 0.2))
        }
        return SpeechClip(audio: silence(0.6), words: words)
    }
}

@MainActor func clipVoice() async throws {
    print("Kokoro playback")
    let engine = UserDefaults.standard.string(forKey: "voiceEngine")
    UserDefaults.standard.set("kokoro", forKey: "voiceEngine")
    defer { UserDefaults.standard.set(engine, forKey: "voiceEngine") }
    let text = "Hi café world", mac = FakeNarrator(), local = FakeVoice()
    let voice = ClipNarrator(local: local, fallback: mac)
    var heard: [NSRange] = [], finished = 0, notice: String?
    voice.onWord = { heard.append($0) }
    voice.onNotice = { notice = $0 }
    voice.speak(text, after: nil) { finished += 1 }
    await settle(200)
    voice.pause()
    await settle(900)
    check(finished == 0, "pause holds the audio")
    check(voice.resume(), "resumes")
    await settle(1000)
    check(finished == 1, "reports the end of a sentence")
    let said = Set(heard.map { (text as NSString).substring(with: $0) })
    check(said == ["Hi", "café", "world"], "follows along word by word")
    heard = []
    voice.speak(text, after: nil) {}
    voice.skip(to: 0.7)
    await settle(250)
    check(!heard.isEmpty && heard.allSatisfy { $0.location >= 8 }, "can start partway through a sentence")
    local.broken = true
    voice.speak("Something new", after: nil) { finished += 1 }
    await settle(100)
    check(mac.spoken == ["Something new"] && notice?.contains("Kokoro is resting") == true, "falls back to the Mac voice")
    mac.finishSentence()
    check(finished == 2, "carries on after falling back")
    UserDefaults.standard.set("mac", forKey: "voiceEngine")
    voice.speak("Another", after: nil) {}
    check(mac.spoken.count == 2, "uses the Mac voice when chosen")
    voice.stop()
}

@MainActor func visual() async throws {
    print("Screenshots")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("learn-check-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let out = URL(fileURLWithPath: CommandLine.arguments[2])
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let stage = StageController()
    let window = NSWindow(contentRect: stage.webView.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = stage.webView
    // Web animations only run in a visible window, so show a small one briefly.
    window.setFrame(NSRect(x: 40, y: 120, width: 480, height: 270), display: true)
    window.level = .floating
    window.orderFrontRegardless()
    let probe = """
    const s = document.getElementById('host').shadowRoot; const o = e => getComputedStyle(s.querySelector(e)).opacity;
    return [document.visibilityState, o('#scene'), o('[data-beat="1"]'), o('[data-beat="3"]')].join(' ')
    """
    stage.show(Demo.lesson().scenes[1], beat: 0)
    await settle(1500)
    let state = try await stage.webView.callAsyncJavaScript(probe, contentWorld: .page) as? String ?? ""
    if state.hasPrefix("visible") { check(state == "visible 1 1 0", "parts fade in on their own sentence") }
    else { print("  SKIP animation check: the window isn't visible (\(state))") }
    let moving = LessonScene(title: "", beats: ["a", "b"], visual: """
    <svg viewBox="0 0 1280 720"><circle id="m" r="9" cx="50" cy="50" data-move="2:300,0"/><rect id="g" data-beat="2" data-grow="x" x="50" y="100" width="400" height="40"/>\
    <line id="f" data-flow="" x1="0" y1="300" x2="900" y2="300" stroke="white"/><g data-beat="2"><path id="t" d="M0 400H900" fill="none" stroke="white"/><circle id="r" r="8"><animateMotion dur="2s" begin="5s" repeatCount="indefinite" path="M100 600H900"/></circle><rect id="k" x="50" y="500" width="50" height="50" fill="white"/></g></svg>
    """)
    let motion = """
    const s = document.getElementById('host').shadowRoot, q = i => s.getElementById(i), c = i => getComputedStyle(q(i));
    return [q('m').getBoundingClientRect().left / innerWidth * 1280, q('g').getBoundingClientRect().width / innerWidth * 1280,
      parseFloat(c('f').strokeDashoffset), parseFloat(c('t').strokeDashoffset), +c('k').opacity, q('r').getBoundingClientRect().left / innerWidth * 1280]
    """
    func sample() async throws -> [Double] {
        (try await stage.webView.callAsyncJavaScript(motion, contentWorld: .page) as? [NSNumber] ?? []).map(\.doubleValue)
    }
    stage.show(moving, beat: 0); await settle(700)
    let a = try await sample()
    stage.show(moving, beat: 1); await settle(350)
    let b = try await sample()
    await settle(2050) // Not a multiple of the 0.9 s flow cycle.
    let c = try await sample()
    print("  before \(a)\n  during \(b)\n  after \(c)")
    if state.hasPrefix("visible"), a.count == 6, b.count == 6, c.count == 6 {
        check(b[5] > 80 && c[5] > 80 && abs(b[5] - c[5]) > 5, "dots follow routes")
        check(abs(c[0] - a[0] - 300) < 2 && b[0] > a[0] + 1 && b[0] < c[0] - 1, "objects travel")
        check(a[1] < 1 && b[1] > 1 && abs(c[1] - 400) < 2, "bars grow")
        check(a[2] != b[2] && b[2] != c[2], "flow keeps running")
        check(a[3] == 1 && b[3] > 0 && b[3] < 1 && c[3] == 0, "lines trace themselves")
        check(a[4] == 0 && c[4] == 1, "group parts arrive")
    }
    stage.setStill(true)
    window.orderOut(nil)
    window.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 720), display: true)
    for (i, scene) in Demo.lesson().scenes.enumerated() {
        for beat in scene.beats.indices {
            stage.show(scene, beat: beat)
            await settle(80)
        }
        let image = try await stage.webView.takeSnapshot(configuration: nil)
        try png(NSBitmapImageRep(data: image.tiffRepresentation!)!, out.appendingPathComponent("scene\(i + 1).png"))
    }
    let evil = LessonScene(title: "", beats: ["x"], visual: "<svg viewBox='0 0 1280 720'><script>document.title='pwned'</script><image href='x' onerror=\"document.title='pwned'\"/><text x='900' y='300' font-size='40'>This label is much too long to fit on the canvas</text></svg>")
    stage.show(evil, beat: 0)
    await settle(400)
    check(try await stage.webView.evaluateJavaScript("document.title") as? String == "", "drawings can't run scripts")
    let right = try await stage.webView.evaluateJavaScript("document.getElementById('host').shadowRoot.querySelector('text').getBoundingClientRect().right") as? Double
    check((right ?? 9999) <= 1280, "long labels are shrunk to fit")

    let app = AppModel(store: LessonStore(folder: folder.appendingPathComponent("ui")), narrator: FakeNarrator(), key: nil)
    try await shoot(RootView(app: app, store: app.store, player: app.player), out.appendingPathComponent("home.png"))
    app.playDemo(); app.player.pause()
    try await shoot(RootView(app: app, store: app.store, player: app.player), out.appendingPathComponent("player.png"))
    let half = Demo.text.range(of: "<visual>", options: .backwards)!.lowerBound
    var feed: AsyncThrowingStream<StreamEvent, Error>.Continuation!
    let panelStore = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let making = Player(store: panelStore, stage: StageController(), narrator: FakeNarrator()) { _ in AsyncThrowingStream { feed = $0 } }
    making.create("Why is the sky blue?")
    try await Task.sleep(for: .milliseconds(300))
    feed.yield(.status("Asking example/claude-opus-5"))
    try await shoot(WaitingView(log: making.log, id: making.stack[0].lessonID, title: "Writing and drawing your video…", onStop: {})
        .frame(width: 640, height: 360).background(.white), out.appendingPathComponent("waiting.png"))
    feed.yield(.thinking("Start with the puzzle, then show scattering."))
    feed.yield(.text(String(Demo.text[..<half])))
    try await Task.sleep(for: .milliseconds(300))
    check(making.log.items[making.stack[0].lessonID]?.preview.title == "Blue from every direction", "shows the next scene when it starts mid-chunk")
    try await shoot(ActivityPanel(player: making, store: panelStore, log: making.log)
        .frame(width: 320, height: 800).background(.white), out.appendingPathComponent("panel.png"))
    making.close()
}

/// Takes the pictures in the README, from the real window showing the demo.
@MainActor func screenshots() async throws {
    print("Screenshots")
    let out = URL(fileURLWithPath: CommandLine.arguments[2])
    let store = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let demo = Demo.lesson(); store.add(demo)
    var parser = LessonParser(), scenes: [LessonScene] = []
    for case .scene(let scene) in parser.feed("""
    <lesson title="Why the sky isn't violet"><scene><title>Three things decide the color</title>
    <beat>Violet light scatters even more than blue, so you'd expect a violet sky.</beat>
    <beat>But sunlight carries less violet to begin with.</beat>
    <beat>And your eyes are much less sensitive to violet, so the mix looks blue.</beat>
    <visual><svg viewBox="0 0 1280 720">
    <text x="640" y="100" font-size="44" font-weight="700" text-anchor="middle">Why blue wins over violet</text>
    <g font-size="32"><text x="110" y="255">Scatters in air</text><text data-beat="2" x="110" y="415">In sunlight</text><text data-beat="3" x="110" y="575">Eyes notice it</text></g>
    <g><rect x="440" y="205" width="700" height="30" rx="15" style="fill:var(--violet, #b48cff)"/><rect x="440" y="250" width="470" height="30" rx="15" style="fill:var(--blue)"/></g>
    <g data-beat="2"><rect x="440" y="365" width="440" height="30" rx="15" style="fill:var(--violet, #b48cff)"/><rect x="440" y="410" width="640" height="30" rx="15" style="fill:var(--blue)"/></g>
    <g data-beat="3"><rect x="440" y="525" width="90" height="30" rx="15" style="fill:var(--violet, #b48cff)"/><rect x="440" y="570" width="420" height="30" rx="15" style="fill:var(--blue)"/></g>
    <g font-size="26"><circle cx="500" cy="670" r="10" style="fill:var(--violet, #b48cff)"/><text x="522" y="679">Violet</text><circle cx="680" cy="670" r="10" style="fill:var(--blue)"/><text x="702" y="679">Blue</text></g>
    </svg></visual></scene></lesson>
    """) { scenes.append(scene) }
    let ask = "If violet scatters even more, why isn't the sky violet?"
    let next = Lesson(title: "Why the sky isn't violet", question: ask, branch: Branch(parentID: demo.id, scene: 1, beat: 3), scenes: scenes, isComplete: true)
    store.add(next)
    let voice = FakeNarrator()
    let app = AppModel(store: store, narrator: voice, key: "sk-fake"), player = app.player!
    let deck = TerminalDeck(standIn: "sleep 60")
    UserDefaults.standard.set("script", forKey: "sideTab")
    UserDefaults.standard.set(1.0, forKey: "speed")
    UserDefaults.standard.set(false, forKey: "showClaude")
    let host = NSHostingController(rootView: RootView(app: app, store: store, player: player, terminals: deck).frame(minWidth: PanelRoom.window, minHeight: 640))
    let window = NSWindow(contentViewController: host)
    window.appearance = NSAppearance(named: .darkAqua)
    window.styleMask = [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView]
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    func shot(_ name: String, _ width: Double, _ height: Double) async throws {
        window.setFrame(NSRect(x: 40, y: 60, width: width, height: height), display: true)
        await settle(1800)
        // Only this program's own windows, which needs no permission.
        let content = try await SCShareableContent.currentProcess
        guard let mine = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { check(false, "finds its window"); return }
        let config = SCStreamConfiguration()
        config.width = Int(width * 2); config.height = Int(height * 2); config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: mine), configuration: config)
        try png(NSBitmapImageRep(cgImage: image), out.appendingPathComponent(name + ".png"))
        check(true, name)
    }
    window.title = "ClaudeLearn"
    try await shot("ask", 1120, 700)
    player.open(demo.id); await settle(900)
    player.seek(scene: 1); await settle(400)
    for _ in 0..<3 { player.stepSentence(1); await settle(500) }
    voice.onWord?((player.caption as NSString).range(of: "blue"))
    UserDefaults.standard.set(true, forKey: "showClaude")
    try await shot("app", 1500, 860)
    UserDefaults.standard.set(false, forKey: "showClaude")
    player.pause()
    try await shot("pause", 1120, 860)
    player.open(next.id); await settle(900)
    for _ in 0..<2 { player.stepSentence(1); await settle(500) }
    voice.onWord?((player.caption as NSString).range(of: "eyes"))
    try await shot("follow-up", 1120, 860)
}

let demoInbox = FileManager.default.temporaryDirectory.appendingPathComponent("learn-demo-inbox")

/// `learn-video` for the picture below, kept away from the real app's requests.
func takeRequest() throws {
    let request = try VideoCommand.parse(Array(CommandLine.arguments.dropFirst(2)), window: "demo") {
        String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    }
    try VideoInbox.send(request, to: demoInbox)
    print("ClaudeLearn is making a \(request.short ? "short" : "full") video: \(request.question)")
    exit(0)
}

/// The README picture of Claude Code asking for a video. Runs the real Claude Code in <project>; the video is a prepared one.
/// Cut the top of the terminal out of the picture before sharing it: it can show your account and company messages.
@MainActor func claudeCode() async throws {
    print("Claude Code picture")
    let out = URL(fileURLWithPath: CommandLine.arguments[2]), project = CommandLine.arguments[3]
    _ = VideoInbox.take(from: demoInbox)
    let store = LessonStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var parser = LessonParser(), scenes: [LessonScene] = []
    for case .scene(let scene) in parser.feed("""
    <lesson title="Which recipe gets dropped?"><scene><title>Which recipe gets dropped?</title>
    <beat>This cache holds three recipes, in the order they were last used.</beat>
    <beat>Open pasta, and it moves to the front.</beat>
    <beat>Now add soup. The cache is full, so tacos, the one unused for longest, gets dropped.</beat>
    <visual><svg viewBox="0 0 1280 720"><text x="640" y="95" font-size="44" font-weight="700" text-anchor="middle">Which recipe gets dropped?</text>
    <text data-beat="1" x="70" y="256" font-size="30" style="fill:var(--muted)">Start</text><g data-beat="1"><rect x="290" y="200" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--line)" stroke-width="4"/><text x="400" y="256" font-size="32" text-anchor="middle">Curry</text></g>
    <g data-beat="1"><rect x="535" y="200" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--line)" stroke-width="4"/><text x="645" y="256" font-size="32" text-anchor="middle">Pasta</text></g>
    <g data-beat="1"><rect x="780" y="200" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--line)" stroke-width="4"/><text x="890" y="256" font-size="32" text-anchor="middle">Tacos</text></g>
    <text data-beat="2" x="70" y="406" font-size="30" style="fill:var(--muted)">Open pasta</text><g data-beat="2"><rect x="290" y="350" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--green)" stroke-width="4"/><text x="400" y="406" font-size="32" text-anchor="middle">Pasta</text></g>
    <g data-beat="2"><rect x="535" y="350" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--line)" stroke-width="4"/><text x="645" y="406" font-size="32" text-anchor="middle">Curry</text></g>
    <g data-beat="2"><rect x="780" y="350" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--line)" stroke-width="4"/><text x="890" y="406" font-size="32" text-anchor="middle">Tacos</text></g>
    <text data-beat="3" x="70" y="556" font-size="30" style="fill:var(--muted)">Add soup</text><g data-beat="3"><rect x="290" y="500" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--green)" stroke-width="4"/><text x="400" y="556" font-size="32" text-anchor="middle">Soup</text></g>
    <g data-beat="3"><rect x="535" y="500" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--line)" stroke-width="4"/><text x="645" y="556" font-size="32" text-anchor="middle">Pasta</text></g>
    <g data-beat="3"><rect x="780" y="500" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--line)" stroke-width="4"/><text x="890" y="556" font-size="32" text-anchor="middle">Curry</text></g>
    <g data-beat="3" opacity="0.75"><rect x="1030" y="500" width="220" height="90" rx="18" style="fill:var(--panel);stroke:var(--rose)" stroke-width="4"/><text x="1140" y="556" font-size="32" text-anchor="middle">Tacos</text></g>
    <text data-beat="3" x="1140" y="635" font-size="28" text-anchor="middle" style="fill:var(--rose)">dropped</text><text x="400" y="175" font-size="26" text-anchor="middle" style="fill:var(--muted)">used last</text><text x="890" y="175" font-size="26" text-anchor="middle" style="fill:var(--muted)">next to go</text>
    </svg></visual></scene></lesson>
    """) { scenes.append(scene) }
    let voice = FakeNarrator(), app = AppModel(store: store, narrator: voice, key: "sk-fake"), player = app.player!
    UserDefaults.standard.set([project], forKey: "terminalFolders")
    UserDefaults.standard.set("terminal", forKey: "sideTab"); UserDefaults.standard.set(true, forKey: "showClaude")
    UserDefaults.standard.set(600.0, forKey: "sideWidth"); UserDefaults.standard.set(1.0, forKey: "speed")
    defer { for k in ["terminalFolders", "sideWidth"] { UserDefaults.standard.removeObject(forKey: k) } }
    let deck = TerminalDeck(standIn: #"export PATH="$LEARN_BIN:$PATH" CLAUDE_CODE_HIDE_ACCOUNT_INFO=1 DISABLE_AUTOUPDATER=1; exec claude --append-system-prompt "$LEARN_PROMPT" --allowedTools "Bash(learn-video *)" --strict-mcp-config --setting-sources project"#)
    let host = NSHostingController(rootView: RootView(app: app, store: store, player: player, terminals: deck).frame(minWidth: PanelRoom.window, minHeight: 640))
    let window = NSWindow(contentViewController: host)
    window.title = "ClaudeLearn"
    window.appearance = NSAppearance(named: .darkAqua)
    window.styleMask = [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView]
    window.setFrame(NSRect(x: 40, y: 60, width: 1600, height: 860), display: true)
    window.orderFrontRegardless()
    defer { window.orderOut(nil); deck.current.stop() }
    func shot(_ name: String) async throws {
        let content = try await SCShareableContent.currentProcess
        guard let mine = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { check(false, "finds its window"); return }
        let config = SCStreamConfiguration()
        config.width = 3200; config.height = 1720; config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        try png(NSBitmapImageRep(cgImage: try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: mine), configuration: config)), out.appendingPathComponent(name + ".png"))
    }
    await settle(5000)
    try await shot("cc-start")
    deck.current.view.send(txt: "\u{1B}[B") // Trusts the sample folder, if asked. The first choice is No.
    await settle(500)
    deck.current.view.send(txt: "\r")
    await settle(5000)
    deck.current.view.send(txt: "Explain how cache.py picks what to drop, with a quick video")
    await settle(600)
    deck.current.view.send(txt: "\r")
    var request: VideoRequest?
    for _ in 0..<75 where request == nil { await settle(1000); request = VideoInbox.take(from: demoInbox).first }
    check(request != nil, "Claude Code asked for a video: \(request?.question ?? "none")")
    if let request {
        let lesson = Lesson(title: "Which recipe gets dropped?", question: request.question, scenes: scenes, isComplete: true)
        store.add(lesson); player.open(lesson.id)
        await settle(7000)
        for _ in 0..<2 { player.stepSentence(1); await settle(700) }
        voice.onWord?((player.caption as NSString).range(of: "dropped"))
        await settle(1500)
    }
    try await shot("claude-code")
}

@MainActor func shoot<V: View>(_ view: V, _ url: URL) async throws {
    let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    await settle(800)
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try png(rep, url)
}
func png(_ rep: NSBitmapImageRep, _ url: URL) throws { try rep.representation(using: .png, properties: [:])!.write(to: url) }

let nsApp = NSApplication.shared
nsApp.setActivationPolicy(.prohibited)
Task { @MainActor in
    do {
        switch CommandLine.arguments.dropFirst().first {
        case "visual": try await visual()
        case "online": try await online()
        case "missing": try await missingClaude()
        case "kokoro": try await kokoro()
        case "sidebar": try await sidebar()
        case "timeline": try await timeline()
        case "fit": try await fit()
        case "screenshots": try await screenshots()
        case "video": try takeRequest()
        case "claude-code": try await claudeCode()
        case "window": try await fullWindow()
        case "terminal": try await terminalWindow()
        case "preview": try await preview()
        case "prompts": print(Prompts.system, Prompts.plan("How do GPUs run an LLM?").prompt, separator: "\n=====\n")
        default: try await logic()
        }
    } catch { print("  FAIL \(error)"); failures += 1 }
    print(failures == 0 ? "All checks passed" : "\(failures) failed")
    exit(failures == 0 ? 0 : 1)
}
nsApp.run()
