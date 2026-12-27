import FluidAudio
import Foundation
import NaturalLanguage

enum VoiceEngine: String, CaseIterable {
    case kokoro, mac
    static var current: VoiceEngine {
        UserDefaults.standard.string(forKey: "voiceEngine").flatMap(VoiceEngine.init) ?? .kokoro
    }
}

protocol LocalVoice: Sendable {
    func clip(_ text: String, voice: String) async throws -> SpeechClip
}

/// Kokoro, an open voice model that runs on this Mac. It downloads once, then works offline.
actor KokoroVoice: LocalVoice {
    static let voices: [(id: String, name: String)] = [
        ("af_heart", "Heart (American woman)"), ("af_bella", "Bella (American woman)"),
        ("af_nicole", "Nicole (American woman, soft)"), ("am_michael", "Michael (American man)"),
        ("am_fenrir", "Fenrir (American man)"), ("am_puck", "Puck (American man)"),
        ("bf_emma", "Emma (British woman)"), ("bm_george", "George (British man)"),
    ]
    static var chosen: String { UserDefaults.standard.string(forKey: "kokoroVoice") ?? "af_heart" }

    private let folder: URL
    private var manager: KokoroAneManager?
    private var setup: Task<Void, Never>?
    private var failure: String?
    private var clips: [(key: String, clip: SpeechClip)] = []

    init(folder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Learn/Kokoro", isDirectory: true)) { self.folder = folder }

    /// Downloads and loads the voice if that hasn't happened yet.
    func begin() {
        guard manager == nil, setup == nil else { return }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        if v.majorVersion == 26, (4...5).contains(v.minorVersion) {
            failure = "Kokoro needs macOS 26.6 or later, because this version can crash it."
            return
        }
        failure = nil
        setup = Task {
            let m = KokoroAneManager(directory: folder, version: .v3)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try await m.initialize()
                _ = try await m.synthesizeDetailed(text: "Hello there.", voice: Self.chosen) // Warms it up.
                manager = m
            } catch {
                failure = "Kokoro couldn't be set up: \(error.localizedDescription)"
            }
            setup = nil
        }
    }

    func clip(_ text: String, voice: String) async throws -> SpeechClip {
        let key = voice + "|" + text
        if let hit = clips.first(where: { $0.key == key }) { return hit.clip }
        begin()
        // Loading takes a moment, but a first download is too long to hold up the video.
        for _ in 0..<60 where manager == nil && setup != nil { try await Task.sleep(for: .milliseconds(100)) }
        guard let manager else {
            throw VoiceError(text: failure ?? "Kokoro is still being set up, which only happens once.")
        }
        let r = try await manager.synthesizeDetailed(text: text, voice: voice)
        let clip = SpeechClip(samples: r.samples, rate: r.sampleRate, text: text, tokens: r.inputIds, frames: r.predictedDurations)
        clips.append((key, clip))
        if clips.count > 12 { clips.removeFirst() }
        return clip
    }

    static func speaks(_ text: String) -> Bool {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let guess = recognizer.languageHypotheses(withMaximum: 1).first else { return true }
        return guess.key == .english || guess.value < 0.8 || text.count <= 20
    }
}

extension SpeechClip {
    /// Builds a clip from raw sound, placing words by the length of each spoken token.
    init(samples: [Float], rate: Int, text: String, tokens: [Int32], frames: [Int32]) {
        var wav = Data()
        func add<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        let size = UInt32(samples.count * 2)
        wav.append(contentsOf: Array("RIFF".utf8)); add(36 + size); wav.append(contentsOf: Array("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(rate)); add(UInt32(rate * 2)); add(UInt16(2)); add(UInt16(16))
        wav.append(contentsOf: Array("data".utf8)); add(size)
        for s in samples { add(Int16(max(-1, min(1, s)) * 32767)) }

        let space: Int32 = 16, seconds = Double(samples.count) / Double(rate)
        let total = Double(max(frames.reduce(0, +), 1))
        var spoken: [Double] = [], elapsed = 0.0, inWord = false
        for (token, length) in zip(tokens, frames) {
            if token == space || token == 0 { inWord = false }
            else if !inWord { inWord = true; spoken.append(elapsed / total * seconds) }
            elapsed += Double(length)
        }
        // Numbers and symbols can be spoken as several words, so match by position when counts differ.
        var ranges: [NSRange] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { _, r, _, _ in ranges.append(NSRange(r, in: text)) }
        let words = spoken.isEmpty ? [] : ranges.enumerated().map { (range: $1, start: spoken[$0 * spoken.count / ranges.count]) }
        self.init(audio: wav, words: words)
    }
}
