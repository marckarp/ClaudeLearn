import Foundation
import Security

enum ClaudeError: LocalizedError, Equatable {
    case missingKey, needsServer, badServer, refused, truncated, empty, interrupted
    case api(Int, String)

    var errorDescription: String? {
        switch self {
        case .missingKey: return "Add your Claude API key in Settings to create videos."
        case .needsServer: return "This key isn't from Anthropic. Add your server's address in Settings (⌘,)."
        case .badServer: return "That server address doesn't look right. It should look like https://api.example.com"
        case .refused: return "Claude declined to make a video about this. Try rephrasing it."
        case .truncated: return "This video was too long and got cut off. Try a narrower question."
        case .empty: return "Claude's reply didn't contain a usable video. Please try again."
        case .interrupted: return "The connection dropped before the video was finished."
        case .api(401, let message): return "Your API key was rejected. Check it in Settings (⌘,).\n\(message)"
        case .api(429, _): return "Rate limit reached. Wait a moment and try again."
        case .api(529, _): return "Claude is overloaded right now. Try again shortly."
        case .api(_, let message): return message
        }
    }
}

/// Decodes the server-sent events of a streaming Messages API reply.
struct StreamDecoder {
    private(set) var finished = false

    /// Returns what this line carried, if it matters to the viewer.
    mutating func event(from line: String) throws -> StreamEvent? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = Data(line.dropFirst(5).utf8)
        guard let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        let delta = event["delta"] as? [String: Any]
        switch event["type"] as? String {
        case "content_block_delta":
            if let text = delta?["text"] as? String { return .text(text) }
            if let thought = delta?["thinking"] as? String, !thought.isEmpty { return .thinking(thought) }
            return nil
        case "message_start":
            let model = (event["message"] as? [String: Any])?["model"] as? String
            return .status("Connected to \(model ?? "Claude")")
        case "message_delta":
            switch delta?["stop_reason"] as? String {
            case "refusal": throw ClaudeError.refused
            case "max_tokens", "model_context_window_exceeded": throw ClaudeError.truncated
            default: return nil
            }
        case "message_stop":
            finished = true
            return nil
        case "error":
            let error = event["error"] as? [String: Any]
            let code = error?["type"] as? String == "overloaded_error" ? 529 : 500
            throw ClaudeError.api(code, error?["message"] as? String ?? "Claude reported an error.")
        default:
            return nil
        }
    }
}

struct GenerationRequest {
    var prompt: String
    var effort: String
    /// Set for a full video, which is planned first and then made in parallel sections.
    var question: String?
}

/// Where Claude is reached: Anthropic, or any server that offers the same Messages API.
struct Server: Equatable {
    static let anthropic = Server(base: "https://api.anthropic.com")
    static let setting = "serverURL"
    let base: String

    private init(base: String) { self.base = base }

    /// Reads what someone typed. Empty means Anthropic. Keys are only ever sent over https, or to this Mac.
    init(typed: String) throws {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { self = .anthropic; return }
        if !text.contains("://") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        for ending in ["/messages", "/v1"] where text.hasSuffix(ending) { text.removeLast(ending.count) }
        guard let url = URL(string: text), let host = url.host(), !host.isEmpty, url.query() == nil, url.user() == nil,
              url.scheme == "https" || url.scheme == "http" && ["localhost", "127.0.0.1"].contains(host)
        else { throw ClaudeError.badServer }
        base = text
    }

    static func saved() throws -> Server { try Server(typed: UserDefaults.standard.string(forKey: setting) ?? "") }

    var isAnthropic: Bool { URL(string: base)?.host() == "api.anthropic.com" }

    /// Adds the key the way this server expects it. Refuses to send another service's key to Anthropic.
    func sign(_ r: inout URLRequest, key: String) throws {
        if isAnthropic {
            guard key.hasPrefix("sk-ant-") else { throw ClaudeError.needsServer }
            r.setValue(key, forHTTPHeaderField: "x-api-key")
            r.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        } else {
            r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            r.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
    }
}

enum Claude {
    static let model = "claude-opus-5-6"
    static var session = URLSession.shared

    /// Claude models this key can use, newest Opus first.
    static func models(key: String, server: Server) async throws -> [String] {
        var r = URLRequest(url: URL(string: server.base + "/v1/models" + (server.isAnthropic ? "?limit=100" : ""))!)
        r.timeoutInterval = 30
        try server.sign(&r, key: key)
        let (data, response) = try await session.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200 else {
            throw ClaudeError.api(status, describe((json?["error"] as? [String: Any])?["message"] as? String, status: status, host: r.url?.host(), key: key))
        }
        return rank((json?["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
    }

    static func rank(_ ids: [String]) -> [String] {
        func score(_ id: String) -> (Int, Int, Int) {
            let family = id.contains("opus") ? 2 : id.contains("sonnet") ? 1 : 0
            guard let m = id.firstMatch(of: #/(?:opus|sonnet|haiku)-(\d{1,2})(?:-(\d{1,2})(?!\d))?(?!\d)/#) else { return (family, 0, 0) }
            return (family, Int(m.1) ?? 0, m.2.flatMap { Int($0) } ?? 0)
        }
        return ids.filter { $0.contains("claude") }
            .sorted { score($0) == score($1) ? $0 < $1 : score($0) > score($1) }
    }

    /// The model picked in Settings. Otherwise Anthropic's default, or the newest Opus another server offers.
    static func chosenModel(key: String, server: Server) async throws -> String {
        if let chosen = UserDefaults.standard.string(forKey: "claudeModel"), !chosen.isEmpty { return chosen }
        if server.isAnthropic { return model }
        guard let best = try await models(key: key, server: server).first else {
            throw ClaudeError.api(403, "This key has no access to Claude models.")
        }
        return best
    }

    static func urlRequest(_ request: GenerationRequest, key: String, server: Server, model: String, plain: Bool = false) throws -> URLRequest {
        var r = URLRequest(url: URL(string: server.base + "/v1/messages")!)
        r.httpMethod = "POST"
        r.timeoutInterval = 300
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 64000,
            "stream": true,
            "system": [["type": "text", "text": Prompts.system, "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": request.prompt]],
        ]
        if !plain {
            body["output_config"] = ["effort": request.effort]
            body["thinking"] = ["type": "adaptive", "display": "summarized"]
        }
        try server.sign(&r, key: key)
        if server.isAnthropic, !plain {
            // If a safety check wrongly declines a topic, the API retries on another model.
            r.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            body["fallbacks"] = "default"
        }
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        return r
    }

    static func stream(_ request: GenerationRequest, key: String) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let server = try Server.saved()
                    let model = try await chosenModel(key: key, server: server)
                    continuation.yield(.status("Asking \(model)"))
                    let note: (String) -> Void = { continuation.yield(.status($0)) }
                    let bytes: URLSession.AsyncBytes
                    do {
                        bytes = try await connect(urlRequest(request, key: key, server: server, model: model), key: key, note: note)
                    } catch ClaudeError.api(400, _) {
                        // Older models don't accept the thinking options.
                        note("Retrying with simpler settings")
                        bytes = try await connect(urlRequest(request, key: key, server: server, model: model, plain: true), key: key, note: note)
                    }
                    var decoder = StreamDecoder()
                    for try await line in bytes.lines {
                        if let event = try decoder.event(from: line) { continuation.yield(event) }
                    }
                    if !decoder.finished { throw ClaudeError.interrupted }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Sends a request that isn't streamed and returns the whole reply.
    static func send(_ body: [String: Any], key: String, server: Server) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: server.base + "/v1/messages")!)
        r.httpMethod = "POST"
        r.timeoutInterval = 180
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try server.sign(&r, key: key)
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200, let json else {
            throw ClaudeError.api(status, describe((json?["error"] as? [String: Any])?["message"] as? String, status: status, host: r.url?.host(), key: key))
        }
        return json
    }

    /// "Opus 5.5" for "example/claude-opus-5-5". Anything unfamiliar is shown as it is.
    static func label(_ id: String) -> String {
        guard let m = id.firstMatch(of: #/(opus|sonnet|haiku|fable|mythos)-(\d{1,2})(?:-(\d{1,2})(?!\d))?(?!\d)/#) else { return id }
        return "\(m.1.capitalized) \(m.2)" + (m.3.map { ".\($0)" } ?? "")
    }

    /// Sends one tiny question to check the key and model. Returns the service and the model that answered.
    static func test(key: String) async throws -> String {
        let server = try Server.saved()
        let model = try await chosenModel(key: key, server: server)
        var r = try urlRequest(GenerationRequest(prompt: "Reply with OK.", effort: "low"), key: key, server: server, model: model, plain: true)
        var body = try JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]
        body["stream"] = false
        body["max_tokens"] = 100
        body["system"] = nil
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        r.timeoutInterval = 60
        let (data, response) = try await session.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200 else {
            throw ClaudeError.api(status, describe((json?["error"] as? [String: Any])?["message"] as? String, status: status, host: r.url?.host(), key: key))
        }
        return "\(name(URL(string: server.base)?.host())) answered using \(json?["model"] as? String ?? model)."
    }

    /// Says which service answered and why, without repeating any part of a key.
    static func describe(_ message: String?, status: Int, host: String?, key: String) -> String {
        let detail = (message ?? "HTTP \(status)").replacingOccurrences(of: key.isEmpty ? "\0" : key, with: "[key]").replacing(#/sk-[^\s,;"']+/#, with: "[key]")
        return "\(name(host)): \(detail.prefix(300))"
    }

    private static func name(_ host: String?) -> String { host == "api.anthropic.com" ? "Anthropic" : host ?? "The server" }

    private static func connect(_ request: URLRequest, key: String, note: (String) -> Void) async throws -> URLSession.AsyncBytes {
        var attempt = 0
        while true {
            let (bytes, response) = try await session.bytes(for: request)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if status == 200 { return bytes }
            if attempt < 2, status == 429 || status >= 500 {
                attempt += 1
                note(status == 429 ? "Rate limited. Trying again shortly" : "The service is busy. Trying again shortly")
                let wait = http?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init) ?? Double(attempt * 2)
                try await Task.sleep(for: .seconds(min(max(wait, 1), 20)))
                continue
            }
            var body = ""
            for try await line in bytes.lines { body += line }
            let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
            let message = (json?["error"] as? [String: Any])?["message"] as? String
            throw ClaudeError.api(status, describe(message, status: status, host: request.url?.host(), key: key))
        }
    }
}

/// Keeps the API key in the macOS Keychain.
enum KeyStore {
    enum Item: String { case claude = "anthropic-api-key" }

    private static func query(_ item: Item) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.learn.app",
         kSecAttrAccount as String: item.rawValue]
    }

    static func load(_ item: Item) -> String? {
        var q = query(item)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String, _ item: Item) -> Bool {
        SecItemDelete(query(item) as CFDictionary)
        if key.isEmpty { return true }
        var q = query(item)
        q[kSecValueData as String] = Data(key.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}
