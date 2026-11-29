import Foundation
import WhisperKit

/// With speakers instead of headphones, the microphone also hears the call, so the same sentence
/// shows up twice: once from the call (system audio) and once on the mic. This removes the mic's
/// copy: stretches of mic words that the call also said at about the same moment.
enum EchoFilter {
    /// How far apart (seconds) the same word may be on the two tracks: playback delay plus timing jitter.
    static let maxOffset: Float = 1.5
    /// Words around each mic word that decide whether it is part of an echoed stretch.
    static let window = 3
    static let minMatchedShare = 0.5

    static func removingEcho(from mic: [TranscriptionSegment], call: [TranscriptionSegment]) -> [TranscriptionSegment] {
        let callWords = call.flatMap { $0.words ?? [] }
            .map { (text: normalized($0.word), start: $0.start) }
            .filter { !$0.text.isEmpty }
            .sorted { $0.start < $1.start }
        guard !callWords.isEmpty else { return mic }

        // Every mic word, flattened, with whether the call has the same word nearby.
        let micWords = mic.enumerated().flatMap { index, segment in
            (segment.words ?? []).map { (segment: index, word: $0) }
        }
        let matched = micWords.map { item in
            let text = normalized(item.word.word)
            return !text.isEmpty && callWords.contains {
                abs($0.start - item.word.start) <= maxOffset && similar($0.text, text)
            }
        }

        // A single "ja" heard on both tracks is a coincidence; a run of matches is an echo.
        // Judging each word by its neighbours also removes echoed words Whisper heard slightly differently.
        var echo = [Bool](repeating: false, count: micWords.count)
        for index in micWords.indices {
            let neighbours = max(0, index - window)...min(micWords.count - 1, index + window)
            let nearby = neighbours.filter { abs(micWords[$0].word.start - micWords[index].word.start) <= 4 }
            let hits = nearby.filter { matched[$0] }.count
            echo[index] = hits >= 2 && Double(hits) / Double(nearby.count) >= minMatchedShare
                && (matched[index] || nearby.contains { $0 < index && matched[$0] } && nearby.contains { $0 > index && matched[$0] })
        }

        var kept = mic.map { _ in [WordTiming]() }
        for (index, item) in micWords.enumerated() where !echo[index] {
            kept[item.segment].append(item.word)
        }
        return zip(mic, kept).compactMap { segment, words in
            guard segment.words != nil else { return segment }
            guard let first = words.first, let last = words.last else { return nil }
            var trimmed = segment
            trimmed.words = words
            trimmed.text = words.map(\.word).joined()
            trimmed.start = first.start
            trimmed.end = last.end
            return trimmed
        }
    }

    private static func normalized(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Equal, or (for longer words) differing by a letter or two, e.g. "fabrieken" / "fabriken".
    private static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard min(a.count, b.count) >= 5, abs(a.count - b.count) <= 2 else { return false }
        return editDistance(Array(a), Array(b)) <= 2
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}
