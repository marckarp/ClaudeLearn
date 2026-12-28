import Foundation

/// Opens public web pages for Claude. Addresses on this Mac or a private network are refused, so nothing Claude
/// reads can send it to a router or a company's internal sites.
enum PublicPage {
    static let textLimit = 14_000
    private static let sizeLimit = 5_000_000

    struct Refused: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func read(_ address: String, _ note: (String) -> Void) async throws -> (String, Source) {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw Refused(reason: "That isn't a web address.") }
        note("Reading \(url.host() ?? address)")
        try await check(url)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var r = URLRequest(url: url)
        r.setValue("ClaudeLearn/0.2 (macOS app)", forHTTPHeaderField: "User-Agent")
        r.setValue("text/html, text/plain, text/markdown;q=0.9", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: r)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Refused(reason: "The page answered with HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        let type = http.mimeType ?? ""
        guard type.hasPrefix("text/") || type.hasSuffix("json") || type.hasSuffix("xml") else { throw Refused(reason: "That page is \(type), not text.") }
        guard http.expectedContentLength < sizeLimit else { throw Refused(reason: "That page is too big.") }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= sizeLimit { break }
        }
        let raw = String(decoding: data, as: UTF8.self)
        let isPage = type.contains("html")
        let text = isPage ? plain(raw) : raw
        guard !text.isEmpty else { throw Refused(reason: "That page has no readable text.") }
        let title = isPage ? raw.firstMatch(of: #/(?i)<title[^>]*>([^<]+)</#).map { LessonParser.unescape(String($0.1)).trimmingCharacters(in: .whitespacesAndNewlines) } : nil
        return (String(text.prefix(textLimit)), Source(title: title ?? url.host()!, url: (http.url ?? url).absoluteString))
    }

    /// Throws unless this is an https address that leads only to the public internet.
    static func check(_ url: URL) async throws {
        guard url.scheme == "https", url.user() == nil, url.port == nil || url.port == 443, let host = url.host(), host.contains(".") else {
            throw Refused(reason: "Only public https pages can be opened.")
        }
        let isPublic = await Task.detached { leadsOutside(host) }.value
        guard isPublic else { throw Refused(reason: "That address isn't on the public internet.") }
    }

    private static func leadsOutside(_ host: String) -> Bool {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, "443", &hints, &list) == 0, let first = list else { return false }
        defer { freeaddrinfo(first) }
        var next: UnsafeMutablePointer<addrinfo>? = first
        while let info = next?.pointee {
            let ok: Bool
            switch info.ai_family {
            case AF_INET:
                ok = info.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { isPublic(v4: UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
            case AF_INET6:
                // Everything on the public internet is in 2000::/3.
                ok = info.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { $0[0] & 0xE0 == 0x20 } }
            default: ok = false
            }
            if !ok { return false }
            next = info.ai_next
        }
        return true
    }

    static func isPublic(v4 ip: UInt32) -> Bool {
        let a = ip >> 24, b = (ip >> 16) & 255
        return !(a == 0 || a == 10 || a == 127 || a >= 224 || a == 100 && 64...127 ~= b || a == 169 && b == 254
                 || a == 172 && 16...31 ~= b || a == 192 && b == 168 || a == 198 && 18...19 ~= b)
    }

    static func plain(_ html: String) -> String {
        let body = html.replacing(#/(?is)<(script|style|noscript|svg|head|nav|footer)\b.*?<\/\1\s*>/#, with: " ")
            .replacing(#/(?s)<!--.*?-->/#, with: " ")
            .replacing(#/(?i)<(?:br|\/p|\/div|\/li|\/h[1-6]|\/tr)\b[^>]*>/#, with: "\n")
            .replacing(#/<[^>]+>/#, with: " ")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        return LessonParser.unescape(body).split(separator: "\n")
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// A public page can redirect to a private address, so each step is checked too.
    private final class Redirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, (try? await PublicPage.check(url)) != nil else { return nil }
            return request
        }
    }
}
