import Foundation

enum TranscriptWriter {
    /// Interleaves both tracks by time and merges consecutive lines from the same speaker.
    static func merge(_ tracks: [[Utterance]]) -> [Utterance] {
        let sorted = tracks.flatMap { $0 }.sorted { $0.start < $1.start }
        var merged: [Utterance] = []
        for utterance in sorted {
            if var last = merged.last, last.speaker == utterance.speaker, utterance.start - last.end < 2 {
                last.text += " " + utterance.text
                merged[merged.count - 1] = Utterance(speaker: last.speaker, start: last.start,
                                                     end: utterance.end, text: last.text)
            } else {
                merged.append(utterance)
            }
        }
        return merged
    }

    static func markdown(title: String, startedAt: Date, duration: TimeInterval, utterances: [Utterance]) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .full
        dateFormatter.timeStyle = .short

        var lines = [
            "# \(title)",
            "",
            "- **Date:** \(dateFormatter.string(from: startedAt))",
            "- **Duration:** \(timestamp(Float(duration)))",
            "",
            "## Transcript",
            "",
        ]
        if utterances.isEmpty {
            lines.append("_No speech detected._")
        }
        for utterance in utterances {
            lines.append("**[\(timestamp(utterance.start))] \(utterance.speaker):** \(utterance.text)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func timestamp(_ seconds: Float) -> String {
        let total = Int(seconds)
        return String(format: "%02d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
    }
}
