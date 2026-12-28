import AVFoundation
import Combine
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var hasKey: Bool
    @Published private(set) var keyVersion = 0
    /// Claude models the saved key can use, newest Opus first.
    @Published private(set) var models: [String] = []
    @Published private(set) var modelProblem: String?
    private var modelsVersion: Int?
    private var key: String?
    let store: LessonStore
    /// The first window's player. Further windows get their own from `claimPlayer`.
    private(set) var player: Player!
    /// Video requests arriving from the terminals.
    let requests = PassthroughSubject<VideoRequest, Never>()
    private let spare: (@MainActor () -> Narrating)?
    private var claimed = false
    private var watcher: InboxWatcher?

    /// `spare` makes a narrator for each further window, since two videos can play at once.
    init(store: LessonStore, narrator: Narrating, key: String?, spare: (@MainActor () -> Narrating)? = nil) {
        self.store = store
        self.key = key
        self.spare = spare
        hasKey = key?.isEmpty == false
        player = makePlayer(narrator)
    }

    private func makePlayer(_ narrator: Narrating) -> Player {
        Player(store: store, stage: StageController(), narrator: narrator, find: { [weak self] topic, note in
            guard let key = await self?.key, !key.isEmpty else { return nil }
            return try await Research.find(topic, key: key, note: note)
        }) { [weak self] request in
            guard let key = self?.key, !key.isEmpty else { throw ClaudeError.missingKey }
            return Director.stream(request) { Claude.stream($0, key: key) }
        }
    }

    /// A player for a new window.
    func claimPlayer() -> Player {
        guard claimed, let spare else {
            claimed = true
            return player
        }
        return makePlayer(spare())
    }

    /// Starts passing on video requests from the terminals. Ones left from an earlier run are dropped.
    func listen() {
        guard watcher == nil else { return }
        _ = VideoInbox.take()
        watcher = InboxWatcher { [weak self] in
            for request in VideoInbox.take() { self?.requests.send(request) }
        }
    }

    func testKey() async throws -> String {
        guard let key, !key.isEmpty else { throw ClaudeError.missingKey }
        return try await Claude.test(key: key)
    }

    /// Fetches the model list once for each key. A failed try is repeated the next time a picker appears.
    func loadModels() async {
        guard let key, !key.isEmpty, modelsVersion != keyVersion else { return }
        let version = keyVersion
        modelsVersion = version
        do {
            let found = try await Claude.models(key: key, server: Server.saved())
            if version == keyVersion { models = found; modelProblem = nil }
        } catch {
            if version == keyVersion { modelsVersion = nil; modelProblem = Task.isCancelled ? nil : error.localizedDescription }
        }
    }

    /// Saves where Claude is reached and the key for it. An empty key keeps the saved one.
    func connect(server: String, key new: String) throws {
        let server = try Server(typed: server)
        let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = trimmed.isEmpty ? key ?? "" : trimmed
        if server.isAnthropic, !next.hasPrefix("sk-ant-") { throw ClaudeError.needsServer }
        if !trimmed.isEmpty {
            guard KeyStore.save(trimmed, .claude) else { throw ClaudeError.api(0, "The Keychain didn't accept the key. Try again.") }
            key = trimmed
        }
        UserDefaults.standard.set(server == .anthropic ? "" : server.base, forKey: Server.setting)
        connectionChanged()
    }

    func removeKey() {
        guard KeyStore.save("", .claude) else { return }
        key = nil
        connectionChanged()
    }

    private func connectionChanged() {
        hasKey = key?.isEmpty == false
        UserDefaults.standard.removeObject(forKey: "claudeModel")
        models = []
        modelProblem = nil
        keyVersion += 1
    }

    func playDemo(in window: Player? = nil) {
        let player = window ?? self.player!
        if let saved = store.topLevel.first(where: { $0.question == Demo.question && $0.scenes.count == 3 }) {
            player.open(saved.id)
        } else {
            let demo = Demo.lesson()
            store.add(demo)
            player.open(demo.id)
        }
    }
}

public struct LearnApp: App {
    @StateObject private var app = AppModel(
        store: LessonStore(), narrator: LearnApp.narrator(), key: KeyStore.load(.claude), spare: LearnApp.narrator)

    /// One Kokoro for every window: the model is large.
    private static let kokoro: KokoroVoice = {
        let voice = KokoroVoice()
        if VoiceEngine.current == .kokoro { Task { await voice.begin() } }
        return voice
    }()
    private static func narrator() -> Narrating {
        ClipNarrator(local: kokoro, fallback: Narrator())
    }
    public init() {}

    public var body: some Scene {
        // ⌘N opens another window, with its own video and its own terminal.
        WindowGroup("ClaudeLearn", id: "main") {
            WindowRoot(app: app).frame(minWidth: PanelRoom.window, minHeight: 640)
        }
        .defaultSize(width: 1400, height: 860)
        Settings { SettingsView(app: app) }
    }
}

/// What one window owns: the video it plays and the terminal beside it.
@MainActor
final class WindowModel: ObservableObject {
    let player: Player
    let terminals = TerminalDeck()
    init(player: Player) { self.player = player }
}

struct WindowRoot: View {
    @ObservedObject var app: AppModel
    @StateObject private var window: WindowModel

    init(app: AppModel) {
        self.app = app
        _window = StateObject(wrappedValue: WindowModel(player: app.claimPlayer()))
    }

    var body: some View {
        RootView(app: app, store: app.store, player: window.player, terminals: window.terminals)
            .onAppear { app.listen() }
            .onReceive(app.requests) { request in
                guard request.window == window.terminals.id else { return }
                window.player.create(request.question, context: request.context, short: request.short,
                                     session: request.session, folder: window.terminals.current.folder.path)
            }
            // Opening a video brings back the conversation it was made in. The path starts at the original video.
            .onReceive(window.player.$stack.map { $0.first?.lessonID }.removeDuplicates()) { id in
                guard let lesson = id.flatMap({ app.store[$0] }), let session = lesson.session else { return }
                window.terminals.show(session: session, folder: lesson.folder)
            }
    }
}

/// Shares a window between the sidebar, the video and the side panel so that all three always fit.
enum PanelRoom {
    static let sidebar: CGFloat = 320, video: CGFloat = 460, side: CGFloat = 340
    static let window = sidebar + video + side
    static func side(wanted: CGFloat, in space: CGFloat) -> CGFloat {
        max(0, min(max(wanted, 240), max(space - video, min(side, space / 2))))
    }
}

enum WindowLayout: String, CaseIterable { case video = "Video", both = "Both", claude = "Claude" }

struct RootView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var store: LessonStore
    @ObservedObject var player: Player
    /// The window's Claude Code terminals. Without them, the side panel shows only the video's script.
    var terminals: TerminalDeck?
    @AppStorage("showClaude") private var showClaude = true
    @AppStorage("sideTab") private var tab = "terminal"
    /// The video is put away and the terminal has its place. Follows `TerminalDeck.videoHidden`.
    @State private var videoHidden = false
    @AppStorage("sideWidth") private var sideWidth: Double?
    @State private var dragStart: CGFloat?

    /// The script needs a video; the terminal is always there.
    private var hasSide: Bool { terminals != nil || !player.stack.isEmpty }

    var body: some View {
        NavigationSplitView {
            Sidebar(store: store, player: player)
                .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: PanelRoom.sidebar)
        } detail: {
            // Not `.inspector`: it keeps its width when space runs out and pushes the sidebar off the window.
            GeometryReader { space in
                let width = PanelRoom.side(wanted: sideWidth ?? (terminals == nil ? 300 : 460), in: space.size.width)
                HStack(spacing: 0) {
                    if !videoHidden {
                        Group {
                            if player.stack.isEmpty { HomeView(app: app, player: player) }
                            else { PlayerView(player: player, store: store) }
                        }
                        .frame(width: sideShown ? space.size.width - width : space.size.width)
                    }
                    if sideShown || videoHidden {
                        side.frame(width: videoHidden ? space.size.width : width)
                            .overlay(alignment: .leading) { if !videoHidden { divider(width) } }
                    }
                }
            }
            .navigationTitle(videoHidden ? "ClaudeLearn" : player.lesson?.title ?? "ClaudeLearn")
        }
        .onReceive(terminals?.$videoHidden.eraseToAnyPublisher() ?? Just(false).eraseToAnyPublisher()) { videoHidden = $0 }
        // Opening a video, or asking the terminal for one, brings the video back.
        .onChange(of: player.frame?.lessonID) { _, id in if id != nil { terminals?.videoHidden = false } }
        .toolbar {
            if hasSide {
                ToolbarItem(placement: .principal) {
                    Picker("Show", selection: Binding(get: { layout }, set: show)) {
                        ForEach(terminals == nil ? [.video, .both] : WindowLayout.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("Show the video (⌘1), both (⌘2) or only Claude (⌘3)")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { player.close() } label: { Label("New video", systemImage: "plus").labelStyle(.titleAndIcon) }
                    .keyboardShortcut("n", modifiers: [.command, .shift]).help("New video (⇧⌘N)")
            }
        }
        .background {
            Group {
                Button("") { show(.video) }.keyboardShortcut("1")
                Button("") { show(.both) }.keyboardShortcut("2")
                Button("") { if terminals != nil { show(.claude) } }.keyboardShortcut("3")
                Button("") { show(layout == .both ? .video : .both) }.keyboardShortcut("j")
            }
            .opacity(0).accessibilityHidden(true)
        }
    }

    private var layout: WindowLayout { videoHidden ? .claude : showClaude ? .both : .video }

    private func show(_ new: WindowLayout) {
        // Nobody can see the video then, so it shouldn't keep talking.
        if new == .claude, player.status == .playing { player.pause() }
        if new != .claude { showClaude = new == .both }
        terminals?.videoHidden = new == .claude
    }

    private var sideShown: Bool { showClaude && hasSide && !videoHidden }

    /// Drag to share the room between the video and the panel.
    private func divider(_ width: CGFloat) -> some View {
        Rectangle().fill(.separator).frame(width: 1)
            .frame(width: 9).contentShape(Rectangle()).pointerStyle(.columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = dragStart ?? width
                    dragStart = start
                    sideWidth = start - drag.translation.width
                }
                .onEnded { _ in
                    // Remember what was shown, not how far past the limit the pointer went.
                    sideWidth = width
                    dragStart = nil
                })
            .offset(x: -4)
    }

    @ViewBuilder private var side: some View {
        if let terminals { TerminalSide(deck: terminals, tab: $tab) { script } } else { script }
    }

    @ViewBuilder private var script: some View {
        if player.stack.isEmpty {
            Text("The script of the video you're watching appears here.").foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ActivityPanel(player: player, store: store, log: player.log)
        }
    }
}

/// The side panel when the window has terminals: the one for the open video, or that video's script.
struct TerminalSide<Script: View>: View {
    @ObservedObject var deck: TerminalDeck
    @Binding var tab: String
    @ViewBuilder var script: Script

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if tab == "terminal" { TerminalControls(deck: deck, session: deck.current) }
                Spacer(minLength: 8)
                Picker("Show", selection: $tab) {
                    Text("Terminal").tag("terminal")
                    Text("Script").tag("script")
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                .help("The Claude Code terminal, or the script of the video that's playing")
            }
            .font(.callout).padding(.horizontal, 10).padding(.vertical, 6)
            // The terminal stays in place under the script, so its session and scrollback are kept.
            ZStack {
                TerminalPane(session: deck.current).id(ObjectIdentifier(deck.current))
                    .opacity(tab == "terminal" ? 1 : 0).allowsHitTesting(tab == "terminal")
                if tab != "terminal" { script.background(.background) }
            }
        }
    }
}

struct HomeView: View {
    @ObservedObject var app: AppModel
    let player: Player
    @AppStorage(Research.setting) private var lookUp = true
    @State private var question = ""
    @FocusState private var focused: Bool

    private var trimmed: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 22) {
            Text("What do you want to understand?").font(.system(size: 34, weight: .bold, design: .rounded))
                .multilineTextAlignment(.center)
            Text("Get a narrated video. Pause when you're lost, ask, and get another video about just that part.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack(alignment: .bottom, spacing: 10) {
                TextField("A topic or question, like “How do vaccines work?”", text: $question, axis: .vertical)
                    .textFieldStyle(.plain).font(.title3).lineLimit(1...5).focused($focused).onSubmit(submit)
                Button("Create video", action: submit).buttonStyle(.borderedProminent)
                    .disabled(trimmed.isEmpty || !app.hasKey)
            }
            .padding(14)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
            if app.hasKey {
                HStack(spacing: 20) {
                    ModelPicker(app: app).fixedSize()
                    Toggle("Look things up", isOn: $lookUp)
                        .help("Claude checks facts online first when it needs to. Videos can take longer to start.")
                }
            } else {
                ConnectForm(app: app)
            }
            Button("Watch the demo: \(Demo.question)", systemImage: "play.circle") { app.playDemo(in: player) }
                .buttonStyle(.link)
        }
        .frame(maxWidth: 680).padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = true }
    }

    private func submit() {
        guard !trimmed.isEmpty, app.hasKey else { return }
        player.create(trimmed)
    }
}

/// Where to reach Claude, and the key for it.
struct ConnectForm: View {
    @ObservedObject var app: AppModel
    @State private var server = UserDefaults.standard.string(forKey: Server.setting) ?? ""
    @State private var key = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connect to Claude").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text("API key").font(.callout)
                SecureField(app.hasKey ? "Saved. Paste a new key to replace it" : "Paste your key", text: $key)
                    .textFieldStyle(.roundedBorder).onSubmit(save)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Server address (optional)").font(.callout)
                TextField("Server address", text: $server, prompt: Text(Server.anthropic.base))
                    .labelsHidden().textFieldStyle(.roundedBorder).autocorrectionDisabled().onSubmit(save)
                Text("Leave empty for an Anthropic key. If your company or another service gave you a key, enter its address.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Save", action: save).disabled(key.isEmpty && !app.hasKey)
                if let problem { Text(problem).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
                Spacer()
                Link("Get an Anthropic key", destination: URL(string: "https://platform.claude.com/settings/keys")!).font(.callout)
            }
            Text("Your key is stored in your Mac's Keychain and sent only to this server.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
    }

    private func save() {
        guard !key.isEmpty || app.hasKey else { return }
        do {
            try app.connect(server: server, key: key)
            key = ""
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}

struct PlayerView: View {
    @ObservedObject var player: Player
    @ObservedObject var store: LessonStore
    @AppStorage("speed") private var speed = 1.0

    private var canAsk: Bool { player.status == .paused || player.status == .finished }

    var body: some View {
        VStack(spacing: 12) {
            if player.isFollowUp { path }
            stage
            caption
                .background {
                    // Only while playing, so the arrows still move the cursor in the question box.
                    Group {
                        Button("") { player.stepSentence(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                        Button("") { player.stepSentence(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                    }
                    .disabled(player.status != .playing).opacity(0).accessibilityHidden(true)
                }
            if let notice = player.notice { Text(notice).font(.callout).foregroundStyle(.orange) }
            controls.zIndex(1)
            if canAsk {
                AskBar(player: player).id(player.frame?.lessonID)
            }
            followUps
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(player.lesson?.title ?? "ClaudeLearn")
    }

    private var path: some View {
        HStack(spacing: 6) {
            Button { player.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                .keyboardShortcut("[").help("Back to where you paused (⌘[)").padding(.trailing, 6)
            ForEach(Array(player.stack.enumerated()), id: \.offset) { depth, frame in
                if depth > 0 { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
                let title = store[frame.lessonID]?.title ?? ""
                if depth == player.stack.count - 1 {
                    Text(title).fontWeight(.semibold).lineLimit(1)
                } else {
                    Button(title) { player.goBack(to: depth) }.buttonStyle(.link).lineLimit(1)
                        .help("Go back to where you paused")
                }
            }
            Spacer()
        }
    }

    private var stage: some View {
        ZStack {
            StageView(controller: player.stage)
            Color.clear.contentShape(Rectangle()).onTapGesture { player.toggle() }
            switch player.status {
            case .waiting:
                overlay {
                    if let id = player.frame?.lessonID {
                        WaitingView(log: player.log, id: id,
                                    title: player.lesson?.scenes.isEmpty == false ? "Drawing the next scene…"
                                        : player.isFollowUp ? "Making a video about your question…" : "Writing and drawing your video…",
                                    onStop: player.stopMaking)
                    }
                }
            case .failed:
                overlay {
                    Text(player.error ?? "Something went wrong.").font(.title3).multilineTextAlignment(.center)
                    HStack {
                        if player.isFollowUp { Button("Back to the video") { player.goBack() } }
                        Button("Try again") { player.retry() }.buttonStyle(.borderedProminent)
                    }
                }
            case .finished:
                overlay {
                    Text(player.isFollowUp ? "Did that clear it up?" : "That's the whole video")
                        .font(.title2.bold())
                    HStack {
                        Button("Watch again") { player.seek(scene: 0) }
                        if player.isFollowUp {
                            Button("Got it, back to the video") { player.goBack() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    Text("Still unsure about something? Ask below.").foregroundStyle(.secondary)
                }
            default: EmptyView()
            }
        }
        .environment(\.colorScheme, .dark)
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .layoutPriority(1)
    }

    private func overlay<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 14, content: content).padding(30)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(.white)
            .background(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.88))
    }

    private var caption: some View { Caption(text: player.caption, speech: player.speech) }

    private var controls: some View {
        HStack(spacing: 16) {
            Button { player.step(-1) } label: { Image(systemName: "backward.end.fill") }
                .disabled((player.frame?.scene ?? 0) == 0).help("Previous scene").accessibilityLabel("Previous scene")
            // Space pauses; Escape resumes, so Space still types in the question box.
            Button { player.toggle() } label: {
                Image(systemName: player.status == .playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 34))
            }
            .keyboardShortcut(player.status == .playing ? .space : .escape, modifiers: [])
            .disabled(player.status != .playing && player.status != .paused)
            .help(player.status == .playing ? "Pause (Space)" : "Resume (Esc)")
            .accessibilityLabel(player.status == .playing ? "Pause" : "Resume")
            Button { player.step(1) } label: { Image(systemName: "forward.end.fill") }
                .disabled((player.frame?.scene ?? 0) + 1 >= (player.lesson?.scenes.count ?? 0))
                .help("Next scene").accessibilityLabel("Next scene")

            Scrubber(player: player, speech: player.speech, speed: speed)

            Menu("\(speed.formatted())×") {
                ForEach([0.75, 1, 1.25, 1.5, 2], id: \.self) { s in Button("\(s.formatted())×") { speed = s } }
            }
            .menuStyle(.borderlessButton).fixedSize().help("Speed, from the next sentence")
            if player.status == .playing {
                Button("I'm confused", systemImage: "questionmark.bubble") { player.pause() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var followUps: some View {
        if canAsk, let id = player.lesson?.id {
            let items = store.followUps(of: id)
            if !items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        Text("Asked earlier:").foregroundStyle(.secondary)
                        ForEach(items) { item in Button(item.title) { player.open(item.id) } }
                    }
                }
            }
        }
    }
}

/// The sentence being spoken, with the current word highlighted.
private struct Caption: View {
    let text: String
    @ObservedObject var speech: Speech

    var body: some View {
        Text(highlighted).font(.title3).multilineTextAlignment(.center).lineLimit(3)
            .frame(maxWidth: 820, minHeight: 52)
    }
    private var highlighted: AttributedString {
        var out = AttributedString(text)
        if let word = speech.word, let range = Range(word, in: text), let r = Range(range, in: out) {
            out[r].foregroundColor = .accentColor
        }
        return out
    }
}

struct AskBar: View {
    @ObservedObject var player: Player
    @State private var question = ""
    @FocusState private var focused: Bool
    private let quick = ["Explain that more simply", "Give me a concrete example", "Why is that true?"]

    private var quickButtons: some View { ForEach(quick, id: \.self) { q in Button(q) { send(q) }.fixedSize() } }
    private var trimmed: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("What didn't make sense?", text: $question).textFieldStyle(.plain).font(.title3)
                    .focused($focused).onSubmit { send(trimmed) }
                Button("Explain it") { send(trimmed) }.buttonStyle(.borderedProminent).disabled(trimmed.isEmpty)
            }
            ViewThatFits(in: .horizontal) {
                HStack { quickButtons }
                VStack(alignment: .leading) { quickButtons }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
        .onAppear { focused = true }
    }

    private func send(_ text: String) {
        guard !text.isEmpty else { return }
        player.ask(text)
    }
}

/// Checks the saved key and chosen model with one tiny request. Starts afresh when either changes.
/// Chooses the Claude model for new videos and follow-ups.
struct ModelPicker: View {
    @ObservedObject var app: AppModel
    @AppStorage("claudeModel") private var model = ""

    private var automatic: String? { (try? Server.saved())?.isAnthropic == true ? Claude.model : app.models.first }
    private var choices: [String] { model.isEmpty || app.models.contains(model) ? app.models : [model] + app.models }

    /// Two versions of the same model are told apart by their full names.
    private func name(_ id: String) -> String {
        let label = Claude.label(id)
        return choices.filter { Claude.label($0) == label }.count > 1 ? "\(label) (\(id))" : label
    }

    var body: some View {
        Picker("Claude model", selection: $model) {
            Text(automatic.map { "Automatic (\(Claude.label($0)))" } ?? "Automatic").tag("")
            ForEach(choices, id: \.self) { Text(name($0)).tag($0) }
        }
        .task(id: app.keyVersion) { await app.loadModels() }
    }
}

private struct KeyTest: View {
    let app: AppModel
    @State private var testing = false
    @State private var result: (ok: Bool, text: String)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button("Test key and model") {
                testing = true
                result = nil
                Task {
                    do { result = (true, try await app.testKey()) } catch { result = (false, error.localizedDescription) }
                    testing = false
                }
            }
            .disabled(testing)
            if testing { ProgressView().controlSize(.small) }
            if let result {
                Label(result.text, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(result.ok ? .green : .orange).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var app: AppModel
    @AppStorage("voiceEngine") private var engine = VoiceEngine.kokoro
    @AppStorage("kokoroVoice") private var kokoroVoice = "af_heart"
    @AppStorage("voiceID") private var voiceID = ""
    @AppStorage("claudeModel") private var model = ""
    @AppStorage(Research.setting) private var lookUp = true

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ConnectForm(app: app)
            if app.hasKey { saved { app.removeKey() } }
            if app.hasKey { ModelPicker(app: app) }
            if app.hasKey { KeyTest(app: app).id("\(app.keyVersion) \(model)") }
            if let problem = app.modelProblem { Text(problem).font(.callout).foregroundStyle(.orange) }
            Toggle("Look things up before making a video", isOn: $lookUp)
            Text("Only when it needs to. With an Anthropic key Claude searches the web. With another server it searches Wikipedia and opens web pages.")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            Picker("Speak with", selection: $engine) {
                Text("Kokoro (free, on this Mac)").tag(VoiceEngine.kokoro)
                Text("Mac voice").tag(VoiceEngine.mac)
            }
            if engine == .kokoro {
                Picker("Voice", selection: $kokoroVoice) {
                    ForEach(KokoroVoice.voices, id: \.id) { Text($0.name).tag($0.id) }
                }
                Text("Kokoro speaks English. Other languages use the Mac voice.").font(.callout).foregroundStyle(.secondary)
            }
            Picker(engine == .mac ? "Voice" : "Backup Mac voice", selection: $voiceID) {
                Text("Best available").tag("")
                ForEach(Narrator.voices(), id: \.identifier) { v in
                    Text("\(v.name) (\(v.language))\(v.quality == .premium ? " · Premium" : v.quality == .enhanced ? " · Enhanced" : "")")
                        .tag(v.identifier)
                }
            }
        }
        .padding(24).frame(width: 560)
    }

    private func saved(remove: @escaping () -> Void) -> some View {
        HStack {
            Label("A key is saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Spacer()
            Button("Remove key", role: .destructive, action: remove)
        }
    }
}
