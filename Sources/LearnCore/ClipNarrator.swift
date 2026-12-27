import AVFoundation
import Foundation

/// The sound of one sentence, and when each of its words is spoken.
struct SpeechClip {
    var audio: Data
    var words: [(range: NSRange, start: Double)]
}

struct VoiceError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

/// Speaks with Kokoro, and with the Mac's voice if chosen or when Kokoro can't.
@MainActor
final class ClipNarrator: NSObject, Narrating, AVAudioPlayerDelegate {
    var onWord: ((NSRange) -> Void)? { didSet { fallback.onWord = onWord } }
    var onNotice: ((String?) -> Void)?

    private let local: LocalVoice
    private let fallback: Narrating
    private var turn = 0
    private var active = false
    private var usingFallback = false
    private var paused = false
    private var startAt = 0.0
    private var audio: AVAudioPlayer?
    private var words: [(range: NSRange, start: Double)] = []
    private var ticker: Timer?
    private var done: (() -> Void)?

    init(local: LocalVoice, fallback: Narrating) {
        self.local = local
        self.fallback = fallback
        super.init()
    }

    private func isOn(for text: String) -> Bool { VoiceEngine.current == .kokoro && KokoroVoice.speaks(text) }

    func speak(_ text: String, after previous: String?, done: @escaping () -> Void) {
        stop()
        turn += 1
        active = true
        self.done = done
        guard isOn(for: text) else { useFallback(text, previous); return }
        let mine = turn
        Task {
            do {
                let clip = try await self.local.clip(text, voice: KokoroVoice.chosen)
                guard mine == self.turn, self.active else { return }
                let audio = try AVAudioPlayer(data: clip.audio)
                audio.delegate = self
                audio.enableRate = true
                audio.rate = Float(UserDefaults.standard.object(forKey: "speed") as? Double ?? 1)
                self.audio = audio
                self.words = clip.words
                if self.startAt > 0 {
                    // Begin on a whole word.
                    let index = Int(self.startAt * Double(text.utf16.count))
                    audio.currentTime = self.words.last { $0.range.location <= index }?.start ?? self.startAt * audio.duration
                }
                self.onNotice?(nil)
                if !self.paused { self.play() }
            } catch {
                guard mine == self.turn, self.active else { return }
                self.onNotice?("Using the Mac voice. \(error.localizedDescription)")
                self.useFallback(text, previous)
                if self.paused { self.fallback.pause() }
            }
        }
    }

    func prepare(_ text: String, after previous: String?) {
        guard isOn(for: text) else { return }
        Task { _ = try? await local.clip(text, voice: KokoroVoice.chosen) }
    }

    func skip(to fraction: Double) { startAt = fraction }

    func pause() {
        paused = true
        usingFallback ? fallback.pause() : audio?.pause()
        ticker?.invalidate()
    }

    func resume() -> Bool {
        guard active else { return false }
        paused = false
        if usingFallback { return fallback.resume() }
        if audio != nil { play() } // Otherwise it starts when the clip arrives.
        return true
    }

    func stop() {
        turn += 1
        active = false
        usingFallback = false
        paused = false
        startAt = 0
        done = nil
        audio?.stop()
        audio = nil
        words = []
        ticker?.invalidate()
        fallback.stop()
    }

    private func useFallback(_ text: String, _ previous: String?) {
        usingFallback = true
        fallback.speak(text, after: previous) { [weak self] in self?.finish() }
    }

    private func play() {
        audio?.play()
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let now = self.audio?.currentTime,
                      let word = self.words.last(where: { $0.start <= now }) else { return }
                self.onWord?(word.range)
            }
        }
    }

    private func finish() {
        let done = self.done
        active = false
        usingFallback = false
        self.done = nil
        audio = nil
        ticker?.invalidate()
        done?()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor in
            if let audio = self.audio, ObjectIdentifier(audio) == id { self.finish() }
        }
    }
}
