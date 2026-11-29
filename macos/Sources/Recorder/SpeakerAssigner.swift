import Foundation
import WhisperKit

/// A stretch of audio in which diarization heard one speaker.
struct SpeakerTurn {
    let speaker: Int
    let start: Float
    let end: Float
}

/// Combines Whisper's word timings with diarization turns: each word goes to the speaker
/// who was talking at that moment, and a line is split wherever the speaker changes.
enum SpeakerAssigner {
    static func utterances(from segments: [TranscriptionSegment], turns: [SpeakerTurn],
                           labelPrefix: String = "Speaker") -> [Utterance] {
        var labels: [Int: String] = [:]  // diarization id → "<prefix> N", numbered by first appearance
        var previous: Int?
        var utterances: [Utterance] = []

        for segment in segments {
            let words = segment.words ?? [WordTiming(word: segment.text, tokens: [], start: segment.start,
                                                     end: segment.end, probability: 1)]
            for word in words {
                let id = speaker(for: word, turns: turns) ?? previous ?? turns[0].speaker
                previous = id
                let label = labels[id] ?? {
                    let label = "\(labelPrefix) \(labels.count + 1)"
                    labels[id] = label
                    return label
                }()

                if let last = utterances.last, last.speaker == label, word.start - last.end < 2 {
                    utterances[utterances.count - 1] = Utterance(speaker: label, start: last.start,
                                                                 end: word.end, text: last.text + word.word)
                } else {
                    utterances.append(Utterance(speaker: label, start: word.start, end: word.end, text: word.word))
                }
            }
        }
        return utterances
            .map { Utterance(speaker: $0.speaker, start: $0.start, end: $0.end,
                             text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0.text.contains(where: \.isLetter) }
    }

    /// The turn overlapping the word most, or else the nearest turn within a second.
    private static func speaker(for word: WordTiming, turns: [SpeakerTurn]) -> Int? {
        let overlaps = turns.map { min($0.end, word.end) - max($0.start, word.start) }
        if let best = overlaps.indices.max(by: { overlaps[$0] < overlaps[$1] }), overlaps[best] > 0 {
            return turns[best].speaker
        }
        let middle = (word.start + word.end) / 2
        let nearest = turns.min { distance($0, middle) < distance($1, middle) }
        return nearest.flatMap { distance($0, middle) <= 1 ? $0.speaker : nil }
    }

    private static func distance(_ turn: SpeakerTurn, _ time: Float) -> Float {
        time < turn.start ? turn.start - time : max(0, time - turn.end)
    }
}
