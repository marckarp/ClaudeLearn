import AppKit
import SwiftTerm
import SwiftUI

/// A video asked for from the terminal inside a ClaudeLearn window.
struct VideoRequest: Codable, Equatable {
    /// The window whose terminal asked, so the video plays next to it.
    var window: String
    var question: String
    /// What the video should be based on, chosen by Claude Code from its session.
    var context = ""
    /// One scene instead of a full video.
    var short = true
    /// The Claude Code session that asked, so opening the video later brings that session back.
    var session: String?
}

/// Requests wait here as files, written by the `learn-video` command and picked up by the app.
enum VideoInbox {
    nonisolated static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Learn/Requests", isDirectory: true)
    }

    static func send(_ request: VideoRequest, to folder: URL = defaultFolder) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = UUID().uuidString
        // Written under a hidden name first, so the app never reads half a file.
        let draft = folder.appendingPathComponent(".\(name)")
        try JSONEncoder().encode(request).write(to: draft)
        try FileManager.default.moveItem(at: draft, to: folder.appendingPathComponent("\(name).json"))
    }

    /// Reads and removes every waiting request, oldest first.
    static func take(from folder: URL = defaultFolder) -> [VideoRequest] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        func made(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        return files.filter { $0.pathExtension == "json" }.sorted { made($0) < made($1) }.compactMap { file in
            defer { try? FileManager.default.removeItem(at: file) }
            return try? JSONDecoder().decode(VideoRequest.self, from: Data(contentsOf: file))
        }
    }
}

/// Tells the app when a request arrives.
final class InboxWatcher {
    private let source: DispatchSourceFileSystemObject

    init?(folder: URL = VideoInbox.defaultFolder, onChange: @escaping () -> Void) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { close(fd) }
        source.resume()
    }
    deinit { source.cancel() }
}

/// The `learn-video` command: `ClaudeLearn video --length short --question "…" --context -`.
public enum VideoCommand {
    struct Problem: LocalizedError, Equatable {
        let text: String
        var errorDescription: String? { text }
    }
    /// Each section of a full video is written with the context, so keep it modest.
    static let contextLimit = 12_000
    static let usage = """
    usage: learn-video [--length short|full] --question "what to explain" [--context "source material" | --context - <<'EOF' … EOF]
    """

    public static func run(_ args: [String]) -> Int32 {
        do {
            let env = ProcessInfo.processInfo.environment
            var request = try parse(args, window: env["LEARN_WINDOW"]) {
                String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            }
            request.session = env["LEARN_SESSION"]
            try VideoInbox.send(request)
            print("ClaudeLearn is making a \(request.short ? "short" : "full") video: \(request.question)")
            return 0
        } catch {
            FileHandle.standardError.write(Data("learn-video: \(error.localizedDescription)\n\(usage)\n".utf8))
            return 1
        }
    }

    static func parse(_ args: [String], window: String?, input: () -> String) throws -> VideoRequest {
        guard let window, !window.isEmpty else { throw Problem(text: "Run this from the terminal inside a ClaudeLearn window.") }
        var request = VideoRequest(window: window, question: "")
        var rest = args[...]
        while let flag = rest.popFirst() {
            guard let value = rest.popFirst() else { throw Problem(text: "\(flag) needs a value.") }
            switch flag {
            case "--question": request.question = value.trimmingCharacters(in: .whitespacesAndNewlines)
            case "--context": request.context = String((value == "-" ? input() : value)
                .trimmingCharacters(in: .whitespacesAndNewlines).prefix(contextLimit))
            case "--length":
                guard value == "short" || value == "full" else { throw Problem(text: "--length is short or full.") }
                request.short = value == "short"
            default: throw Problem(text: "Unknown option \(flag).")
            }
        }
        if request.question.isEmpty { throw Problem(text: "Say what to explain with --question.") }
        return request
    }
}

/// The folders Claude Code was last started in, newest first. A folder is a project to Claude Code:
/// it keeps its history and settings per folder.
enum RecentFolders {
    static let limit = 8
    private static let key = "terminalFolders"

    static func list(_ defaults: UserDefaults = .standard) -> [URL] {
        (defaults.stringArray(forKey: key) ?? []).compactMap { path in
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    static func note(_ folder: URL, in defaults: UserDefaults = .standard) {
        let path = folder.standardizedFileURL.path
        let rest = (defaults.stringArray(forKey: key) ?? []).filter { $0 != path }
        defaults.set(Array(([path] + rest).prefix(limit)), forKey: key)
    }
}

/// One terminal running Claude Code. It belongs to a window and lives as long as the window does.
@MainActor
final class TerminalSession: NSObject, ObservableObject, LocalProcessTerminalViewDelegate {
    /// Told to Claude Code when it starts here. It applies only inside ClaudeLearn.
    static let prompt = """
    You are running in the terminal pane of ClaudeLearn, a Mac app that plays short narrated, animated explainer videos \
    right beside this terminal. When the user asks for a video (for example "explain that with a video", "make a \
    quick video on why the cache missed", "video recap of what we did"), make one by running:

    learn-video --length short --question 'What to explain, as one sentence' --context - <<'LEARN_EOF'
    The source material for the video.
    LEARN_EOF

    You decide three things:
    - question: the single thing to explain, in the user's words where possible.
    - context: the facts the video should be built from, taken from this session: names, numbers, short code or \
    config excerpts, and how the pieces relate. A separate writer makes the video and sees nothing but this text, so \
    make it self-contained. Include only what bears on the question, unless the user asks for a recap of everything. \
    Stay under 1,500 words.
    - length: "short" is one scene of about 20 seconds, for a single idea, and is the default. "full" is 5 to 7 \
    scenes, for a broad topic or when the user asks for a full video or a recap.

    Afterwards, tell the user in one line that the video is being made beside the terminal. Only use learn-video \
    when the user asks for a video.
    """
    /// `$LEARN_START` is `--session-id` for a new conversation and `--resume` to bring one back.
    /// If Claude Code isn't on this Mac, it says so through the terminal's title, which nobody sees, and ends.
    static func command(_ claude: String = "claude") -> String {
        """
        export PATH="$LEARN_BIN:$PATH"; command -v \(claude) >/dev/null 2>&1 || { printf '\\033]2;\(noClaude)\\007'; exit; }; \
        \(claude) $LEARN_START "$LEARN_SESSION" --append-system-prompt "$LEARN_PROMPT" \
        --allowedTools "Bash(learn-video *)"; exec "$LEARN_SHELL" -l -i
        """
    }
    private nonisolated static let noClaude = "claudelearn-no-claude-code"

    /// A neutral dark, like the stage the videos play on.
    static let background = NSColor(white: 0.1, alpha: 1)

    /// The window this terminal is in.
    let window: String
    /// The Claude Code conversation. ClaudeLearn picks the id, so a video can remember which one made it.
    private(set) var claudeID: String
    private var resuming: Bool
    /// Run in place of Claude Code, for the checks.
    private let standIn: String?
    @Published private(set) var folder: URL
    @Published private(set) var ended = false
    @Published private(set) var needsClaude = false
    @Published private(set) var view: LocalProcessTerminalView
    private var started = false
    /// Reachable from deinit, which may not touch the rest.
    private let running = Running()
    private final class Running: @unchecked Sendable { var view: LocalProcessTerminalView? }

    /// Where a new window starts: the project used most recently.
    static var lastFolder: URL { RecentFolders.list().first ?? FileManager.default.homeDirectoryForCurrentUser }

    /// `resume` brings back an earlier conversation, which Claude Code finds only from the folder it ran in.
    init(window: String, folder: URL? = nil, resume: String? = nil, standIn: String? = nil) {
        self.window = window
        self.standIn = standIn
        claudeID = resume ?? UUID().uuidString.lowercased()
        resuming = resume != nil
        self.folder = (folder ?? Self.lastFolder).standardizedFileURL
        view = Self.makeView()
        super.init()
        Self.sendPlainKeysToTerminal()
    }
    deinit {
        let running = running
        Task { @MainActor in running.view?.terminate() }
    }

    private static func makeView() -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 560, height: 640))
        view.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.nativeBackgroundColor = background
        view.nativeForegroundColor = NSColor(white: 0.9, alpha: 1)
        return view
    }

    func start() {
        guard !started else { return }
        started = true
        ended = false
        needsClaude = false
        if standIn == nil { RecentFolders.note(folder) }
        var env = ProcessInfo.processInfo.environment
        // Left over when ClaudeLearn itself was started from a Claude Code session.
        for name in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SSE_PORT"] { env[name] = nil }
        let shell = env["SHELL"].flatMap { $0.hasSuffix("/zsh") || $0.hasSuffix("/bash") ? $0 : nil } ?? "/bin/zsh"
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        env["LEARN_WINDOW"] = window
        env["LEARN_SESSION"] = claudeID
        env["LEARN_START"] = resuming ? "--resume" : "--session-id"
        env["LEARN_BIN"] = Self.installCommand().path
        env["LEARN_PROMPT"] = Self.prompt
        env["LEARN_SHELL"] = shell
        view.processDelegate = self
        running.view = view
        // A login shell, because an app doesn't get the PATH your terminal has.
        view.startProcess(executable: shell, args: standIn.map { ["-c", $0] } ?? ["-l", "-i", "-c", Self.command()],
                          environment: env.map { "\($0.key)=\($0.value)" }, currentDirectory: folder.path)
    }

    /// Ends the conversation and begins a new one in the same folder.
    func restart() {
        stop()
        claudeID = UUID().uuidString.lowercased()
        resuming = false
        start()
    }

    /// Ends the program. The conversation can still be brought back later with its id.
    func stop() {
        view.processDelegate = nil
        view.terminate()
        view = Self.makeView()
        started = false
    }

    func focus() { view.window?.makeFirstResponder(view) }

    /// Puts `learn-video` where the terminal can find it. It hands the request to this app's own program.
    private static func installCommand() -> URL {
        // The checks run outside an app and must not replace the real app's command.
        let base = Bundle.main.bundleURL.pathExtension == "app"
            ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            : FileManager.default.temporaryDirectory
        let bin = base.appendingPathComponent("Learn/bin", isDirectory: true)
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let program = (Bundle.main.executablePath ?? CommandLine.arguments[0]).replacingOccurrences(of: "'", with: "'\\''")
        let script = "#!/bin/sh\nexec '\(program)' video \"$@\"\n"
        let file = bin.appendingPathComponent("learn-video")
        if (try? String(contentsOf: file, encoding: .utf8)) != script {
            try? script.write(to: file, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        return bin
    }

    /// The player's shortcuts are plain keys (Space, Escape, arrows). While you type in a terminal those
    /// keys belong to it, so they are handed over before the shortcuts see them.
    private static var keyMonitor: Any?
    private static func sendPlainKeysToTerminal() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard !event.modifierFlags.contains(.command),
                  let terminal = event.window?.firstResponder as? TerminalView else { return event }
            terminal.keyDown(with: event)
            return nil
        }
    }

    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        if title == Self.noClaude { Task { @MainActor in self.needsClaude = true } }
    }
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        Task { @MainActor in self.ended = true }
    }
}

/// The terminals of one window. Each conversation keeps running while another is shown, so going
/// back to a video finds its terminal as it was left.
@MainActor
final class TerminalDeck: ObservableObject {
    /// More than this many running at once and the one shown longest ago is ended. It can be resumed.
    static let keep = 4
    let id = UUID().uuidString
    @Published private(set) var current: TerminalSession
    /// The video is put away so the terminal can have the window.
    @Published var videoHidden = false
    private var running: [TerminalSession]
    private let standIn: String?

    init(standIn: String? = nil) {
        self.standIn = standIn
        let first = TerminalSession(window: id, standIn: standIn)
        current = first
        running = [first]
    }

    /// Shows the conversation a video was made in, resuming it if it is no longer running.
    func show(session: String, folder: String?) {
        guard current.claudeID != session else { return }
        if let found = running.first(where: { $0.claudeID == session }) { return use(found) }
        var isFolder: ObjCBool = false
        let place = folder.flatMap { FileManager.default.fileExists(atPath: $0, isDirectory: &isFolder) && isFolder.boolValue
            ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        use(TerminalSession(window: id, folder: place, resume: session, standIn: standIn))
    }

    /// Shows the project in this folder: its conversation if one is running here, otherwise a new one.
    /// The conversation being left keeps running.
    func open(_ folder: URL) {
        let folder = folder.standardizedFileURL
        guard folder.path != current.folder.path else { return }
        if let found = running.last(where: { $0.folder.path == folder.path }) { return use(found) }
        use(TerminalSession(window: id, folder: folder, standIn: standIn))
    }

    private func use(_ session: TerminalSession) {
        running.removeAll { $0 === session }
        running.append(session)
        current = session
        while running.count > Self.keep { running.removeFirst().stop() }
    }

    var runningCount: Int { running.count }
}

/// The project the terminal is in, with the recent ones a click away.
struct TerminalControls: View {
    @ObservedObject var deck: TerminalDeck
    @ObservedObject var session: TerminalSession

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(RecentFolders.list(), id: \.path) { folder in
                    Button { deck.open(folder) } label: {
                        if folder.path == session.folder.path { Label(Self.name(folder), systemImage: "checkmark") }
                        else { Text(Self.name(folder)) }
                    }
                }
                Divider()
                Button("Choose a Folder…", action: chooseFolder)
            } label: {
                Label("Project: \(session.folder.lastPathComponent)", systemImage: "folder").lineLimit(1).truncationMode(.middle)
            }
            // A bordered pop-up button, so it reads as something to click.
            .menuStyle(.button).buttonStyle(.bordered).controlSize(.small).fixedSize()
            .help("\(session.folder.path)\nClaude Code works in this folder. Click to pick another project.")
            Button { session.restart() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("Start a new conversation in this folder").accessibilityLabel("Start a new conversation in this folder")
        }
    }

    /// "learn — ~/Desktop", so two folders with the same name can be told apart.
    static func name(_ folder: URL) -> String {
        let parent = (folder.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        return "\(folder.lastPathComponent) — \(parent)"
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        // Shows the New Folder button, for starting a project that doesn't exist yet.
        panel.canCreateDirectories = true
        panel.directoryURL = session.folder
        panel.prompt = "Open Here"
        panel.message = "Claude Code starts in the folder you choose. The conversation you're in keeps running."
        if panel.runModal() == .OK, let url = panel.url { deck.open(url) }
    }
}

struct TerminalPane: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        VStack(spacing: 0) {
            TerminalHost(view: session.view).id(ObjectIdentifier(session.view))
                .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
                .overlay {
                    if session.needsClaude {
                        VStack(spacing: 12) {
                            Image(systemName: "terminal").font(.system(size: 34)).foregroundStyle(.secondary)
                            Text("Install Claude Code to use this").font(.title3.bold())
                            Text("Claude Code runs here, so you can work on a project and ask for videos about it. Install it and sign in, then click Try again. You can make videos without it.")
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                            HStack {
                                Link("How to install it", destination: URL(string: "https://code.claude.com/docs/en/setup")!)
                                    .buttonStyle(.borderedProminent)
                                Button("Try again") { session.restart() }
                            }
                        }
                        .padding(24).frame(maxWidth: 420).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: TerminalSession.background)).environment(\.colorScheme, .dark)
                    } else if session.ended {
                        VStack(spacing: 10) {
                            Text("This session has ended.").foregroundStyle(.white)
                            Button("Start again") { session.restart() }.buttonStyle(.borderedProminent)
                        }
                        .padding(20).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            Label("Ask Claude to explain anything with a video", systemImage: "play.rectangle").opacity(session.needsClaude ? 0 : 1)
                .font(.caption).foregroundStyle(Color(white: 0.6)).lineLimit(1)
                .padding(.horizontal, 14).padding(.bottom, 9).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: TerminalSession.background))
        .task(id: ObjectIdentifier(session)) { session.start() }
    }
}

/// The terminal moves between the side panel and the middle of the window. Each place gets its own
/// holder. The newest holder shows the terminal, and when a holder goes away while showing it, the
/// terminal returns to one that is left. A hidden side panel keeps its holder, so this can't rely on
/// a holder being made afresh.
private struct TerminalHost: NSViewRepresentable {
    let view: LocalProcessTerminalView

    @MainActor final class Coordinator {
        let view: LocalProcessTerminalView
        init(_ view: LocalProcessTerminalView) { self.view = view }
        /// Every holder alive for each terminal.
        static var holders: [ObjectIdentifier: NSHashTable<NSView>] = [:]
        var holders: NSHashTable<NSView> {
            if let table = Self.holders[ObjectIdentifier(view)] { return table }
            let table = NSHashTable<NSView>.weakObjects()
            Self.holders[ObjectIdentifier(view)] = table
            return table
        }
        func adopt(into holder: NSView) {
            view.frame = holder.bounds
            view.autoresizingMask = [.width, .height]
            holder.addSubview(view)
        }
        func release(_ holder: NSView) {
            holders.remove(holder)
            if holders.count == 0 { Self.holders[ObjectIdentifier(view)] = nil }
            guard view.superview === holder else { return }
            if let next = holders.allObjects.first(where: { $0.window != nil }) ?? holders.allObjects.first { adopt(into: next) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(view) }
    func makeNSView(context: Context) -> NSView {
        let holder = NSView()
        context.coordinator.holders.add(holder)
        context.coordinator.adopt(into: holder)
        return holder
    }
    func updateNSView(_ holder: NSView, context: Context) {
        if view.superview == nil { context.coordinator.adopt(into: holder) }
    }
    static func dismantleNSView(_ holder: NSView, coordinator: Coordinator) { coordinator.release(holder) }
}
