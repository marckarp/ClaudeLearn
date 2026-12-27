import AVFoundation
import NaturalLanguage

@MainActor
protocol Narrating: AnyObject {
    var onWord: ((NSRange) -> Void)? { get set }
    /// Problems worth telling the viewer about; nil clears the message.
    var onNotice: ((String?) -> Void)? { get set }
    /// `previous` is the sentence before, so a voice can keep its intonation natural.
    func speak(_ text: String, after previous: String?, done: @escaping () -> Void)
    /// Gets a sentence ready ahead of time.
    func prepare(_ text: String, after previous: String?)
    /// Starts the current sentence partway through (0 to 1), if the voice can.
    func skip(to fraction: Double)
    func pause()
    /// Returns false when there is nothing to continue.
    func resume() -> Bool
    func stop()
}

extension Narrating { func skip(to fraction: Double) {} }

@MainActor
final class Narrator: NSObject, Narrating, AVSpeechSynthesizerDelegate {
    var onWord: ((NSRange) -> Void)?
    var onNotice: ((String?) -> Void)?
    private let synth = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?
    private var done: (() -> Void)?

    override init() {
        super.init()
        synth.delegate = self
    }

    static func voices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
            .sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
    }

    /// The chosen voice if it speaks the text's language, otherwise the best one that does.
    static func voice(for text: String) -> AVSpeechSynthesisVoice? {
        let chosen = UserDefaults.standard.string(forKey: "voiceID").flatMap(AVSpeechSynthesisVoice.init(identifier:))
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let guess = recognizer.languageHypotheses(withMaximum: 1).first
        let home = chosen?.language ?? AVSpeechSynthesisVoice.currentLanguageCode()
        // Short sentences are easy to misjudge, so only switch when confident.
        let sure = (guess?.value ?? 0) > 0.8 && text.count > 20
        let language = sure ? String(guess!.key.rawValue.prefix(2)) : String(home.prefix(2))
        if let chosen, chosen.language.hasPrefix(language) { return chosen }
        let region = AVSpeechSynthesisVoice.currentLanguageCode()
        let matches = voices().filter { $0.language.hasPrefix(language) }
        let best = matches.first?.quality
        let top = matches.filter { $0.quality == best }
        return top.first { $0.name == "Samantha" && region == "en-US" }
            ?? top.first { $0.language == region } ?? top.first
            ?? AVSpeechSynthesisVoice(language: language)
    }

    func prepare(_ text: String, after previous: String?) {}
    func speak(_ text: String, after previous: String?, done: @escaping () -> Void) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice(for: text)
        let speed = UserDefaults.standard.object(forKey: "speed") as? Double ?? 1
        // The rate scale isn't linear: 0.5 is normal and 1.0 is far more than double.
        utterance.rate = Float(0.5 + (speed - 1) * (speed > 1 ? 0.12 : 0.4))
        utterance.postUtteranceDelay = 0.15
        current = utterance
        self.done = done
        synth.speak(utterance)
    }

    func pause() { synth.pauseSpeaking(at: .immediate) }
    func resume() -> Bool { current != nil && synth.continueSpeaking() }
    func stop() {
        current = nil
        done = nil
        synth.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let current = self.current, ObjectIdentifier(current) == id else { return }
            let finish = self.done
            self.current = nil
            self.done = nil
            finish?()
        }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange,
                                       utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let current = self.current, ObjectIdentifier(current) == id else { return }
            self.onWord?(range)
        }
    }
}
