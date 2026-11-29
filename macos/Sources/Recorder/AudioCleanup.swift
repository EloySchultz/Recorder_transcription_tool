import Foundation

/// Moves meeting audio to the Trash once it is older than `retention`. Transcripts and meeting.json stay,
/// and a meeting still waiting to be transcribed keeps its audio however old it is.
enum AudioCleanup {
    static let retention: TimeInterval = 14 * 24 * 60 * 60
    static let audioFiles = ["me.m4a", "others.m4a"]

    /// Returns the folders whose audio was moved to the Trash.
    @discardableResult
    static func run(in root: URL, now: Date = Date()) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var cleaned: [URL] = []
        for folder in folders {
            let audio = audioFiles.map { folder.appendingPathComponent($0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !audio.isEmpty, let recordedAt = recordedAt(folder, audio: audio),
                  now.timeIntervalSince(recordedAt) > retention else { continue }
            var trashed = false
            for file in audio {
                do {
                    try FileManager.default.trashItem(at: file, resultingItemURL: nil)
                    trashed = true
                } catch {
                    Log.info("Could not move \(file.path) to the Trash: \(error)")
                }
            }
            if trashed {
                Log.info("Moved audio older than 14 days to the Trash: \(folder.lastPathComponent)")
                cleaned.append(folder)
            }
        }
        return cleaned
    }

    /// When the meeting was recorded, or nil if it is still waiting to be transcribed.
    /// Folders from before meeting.json existed count by the audio's modification date, once transcribed.
    private static func recordedAt(_ folder: URL, audio: [URL]) -> Date? {
        if let info = MeetingInfo.load(from: folder) {
            return info.transcript == nil ? nil : info.startedAt
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard files.contains(where: { $0.hasSuffix(".md") }) else { return nil }
        return audio.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            .max()
    }
}
