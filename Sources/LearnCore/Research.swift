import Foundation

struct Source: Codable, Hashable {
    var title: String
    var url: String
    /// Only web addresses are ever offered as links.
    var link: URL? { URL(string: url).flatMap { ["https", "http"].contains($0.scheme) ? $0 : nil } }
}

struct Findings: Equatable {
    var notes: String
    var sources: [Source]
}

/// Lets Claude check facts before a video is made. With Anthropic it searches the web. Other servers often don't
/// offer that, so there this app searches Wikipedia and opens web pages for it.
enum Research {
    typealias Finder = (_ topic: String, _ note: @escaping (String) -> Void) async throws -> Findings?
    static let setting = "lookThingsUp"
    static var isOn: Bool { UserDefaults.standard.object(forKey: setting) as? Bool ?? true }
    static let maxLookups = 6

    /// Returns nil when Claude decides it doesn't need to look anything up.
    static func find(_ topic: String, key: String, note: @escaping (String) -> Void) async throws -> Findings? {
        let server = try Server.saved()
        let model = try await Claude.chosenModel(key: key, server: server)
        if server.isAnthropic {
            do { return try await converse(topic, key, server, model, web: true, note) } catch ClaudeError.api(400, _) {
                note("Web search isn't available. Using Wikipedia and web pages")
            }
        }
        return try await converse(topic, key, server, model, web: false, note)
    }

    private static func converse(_ topic: String, _ key: String, _ server: Server, _ model: String, web: Bool,
                                 _ note: (String) -> Void) async throws -> Findings? {
        let today = Date().formatted(.iso8601.year().month().day())
        var messages: [[String: Any]] = [["role": "user", "content": Prompts.research(topic, today: today, web: web)]]
        var sources: [Source] = [], text = "", lookups = 0, effort = true
        for _ in 0..<10 {
            try Task.checkCancellation()
            var body: [String: Any] = ["model": model, "max_tokens": 8000, "messages": messages, "tools": web ? webTools : appTools]
            if effort { body["output_config"] = ["effort": "low"] }
            let reply: [String: Any]
            do { reply = try await Claude.send(body, key: key, server: server) } catch ClaudeError.api(400, _) where effort && messages.count == 1 {
                // Older models don't accept an effort level.
                effort = false
                continue
            }
            let blocks = reply["content"] as? [[String: Any]] ?? []
            for block in blocks {
                switch block["type"] as? String {
                case "text":
                    text += block["text"] as? String ?? ""
                    for c in block["citations"] as? [[String: Any]] ?? [] {
                        if let url = c["url"] as? String { add(Source(title: c["title"] as? String ?? url, url: url), to: &sources) }
                    }
                case "server_tool_use":
                    if let q = (block["input"] as? [String: Any])?["query"] as? String { note("Searching the web: \(q)") }
                default: break
                }
            }
            // The conversation is only ever added to: the API checks that earlier replies come back unchanged.
            let stop = reply["stop_reason"] as? String
            guard stop == "tool_use" || stop == "pause_turn" else { break }
            messages.append(["role": "assistant", "content": blocks])
            if stop == "pause_turn" { continue }
            var results: [[String: Any]] = []
            for call in blocks where call["type"] as? String == "tool_use" {
                lookups += 1
                var result: [String: Any] = ["type": "tool_result", "tool_use_id": call["id"] as? String ?? ""]
                if lookups > maxLookups {
                    result["content"] = "No lookups are left. Write the notes now from what you have."
                } else {
                    do {
                        let name = call["name"] as? String ?? "", input = call["input"] as? [String: Any] ?? [:]
                        let (content, source) = name == "read_page" ? try await PublicPage.read(input["url"] as? String ?? "", note)
                            : try await Wikipedia.run(name, input, note)
                        result["content"] = content
                        if let source { add(source, to: &sources) }
                    } catch {
                        try Task.checkCancellation()
                        result["content"] = "That lookup failed: \(error.localizedDescription)"
                        result["is_error"] = true
                    }
                }
                results.append(result)
            }
            messages.append(["role": "user", "content": results])
        }
        guard let found = text.firstMatch(of: #/<notes>([\s\S]*?)</notes>/#)?.1.trimmingCharacters(in: .whitespacesAndNewlines),
              !found.isEmpty else { return nil }
        return Findings(notes: String(found.prefix(VideoCommand.contextLimit)), sources: sources)
    }

    private static func add(_ source: Source, to list: inout [Source]) {
        if source.link != nil, !list.contains(where: { $0.url == source.url }) { list.append(source) }
    }

    private static let webTools: [[String: Any]] = [["type": "web_search_20250305", "name": "web_search", "max_uses": 5]]

    private static let appTools: [[String: Any]] = {
        func tool(_ name: String, _ about: String, _ field: String, _ what: String) -> [String: Any] {
            ["name": name, "description": about, "input_schema": [
                "type": "object", "required": [field],
                "properties": [field: ["type": "string", "description": what],
                               "language": ["type": "string", "description": "Wikipedia language code. Defaults to en."]],
            ] as [String: Any]]
        }
        return [
            tool("search_wikipedia", "Finds Wikipedia articles. Returns titles and short snippets.", "query", "A few search words"),
            tool("read_wikipedia", "Returns the text of one Wikipedia article.", "title", "An exact title from the search results"),
            ["name": "read_page", "description": "Returns the text of a public web page. Use it for pages whose address you know, such as official documentation, release notes, project pages or papers.",
             "input_schema": ["type": "object", "required": ["url"], "properties": ["url": ["type": "string", "description": "The full https address"]]] as [String: Any]],
        ]
    }()
}

enum Wikipedia {
    static let articleLimit = 14_000

    static func run(_ tool: String, _ input: [String: Any], _ note: (String) -> Void) async throws -> (String, Source?) {
        let typed = input["language"] as? String ?? "en"
        let language = typed.wholeMatch(of: #/[a-z]{2,3}/#) == nil ? "en" : typed
        switch tool {
        case "search_wikipedia":
            let words = input["query"] as? String ?? ""
            note("Searching Wikipedia: \(words)")
            let json = try await get(language, ["list": "search", "srsearch": words, "srlimit": "6"])
            let hits = (json["query"] as? [String: Any])?["search"] as? [[String: Any]] ?? []
            if hits.isEmpty { return ("No articles found.", nil) }
            return (hits.map { "\($0["title"] as? String ?? ""): \(plain($0["snippet"] as? String ?? ""))" }.joined(separator: "\n"), nil)
        case "read_wikipedia":
            let title = input["title"] as? String ?? ""
            note("Reading Wikipedia: \(title)")
            let json = try await get(language, ["prop": "extracts|info", "inprop": "url", "explaintext": "1", "redirects": "1", "titles": title])
            let page = (json["query"] as? [String: Any])?["pages"] as? [[String: Any]]
            guard let page = page?.first, let text = page["extract"] as? String, !text.isEmpty else { return ("There is no article with that title.", nil) }
            let name = page["title"] as? String ?? title
            let source = (page["fullurl"] as? String).map { Source(title: "\(name) (Wikipedia)", url: $0) }
            return (String(text.prefix(articleLimit)), source)
        default: return ("Unknown tool.", nil)
        }
    }

    private static func plain(_ html: String) -> String { LessonParser.unescape(html.replacing(#/<[^>]+>/#, with: "")) }

    private static func get(_ language: String, _ query: [String: String]) async throws -> [String: Any] {
        var url = URLComponents(string: "https://\(language).wikipedia.org/w/api.php")!
        url.queryItems = (query.merging(["action": "query", "format": "json", "formatversion": "2"]) { a, _ in a })
            .sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // URLComponents leaves "+" alone, but the server would read it as a space ("C++").
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var r = URLRequest(url: url.url!)
        r.timeoutInterval = 20
        r.setValue("ClaudeLearn/0.2 (macOS app)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await Claude.session.data(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.badServerResponse) }
        return json
    }
}
