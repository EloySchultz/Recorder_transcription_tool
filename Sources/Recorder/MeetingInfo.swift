import Foundation

/// Stored as meeting.json in each meeting folder. A meeting without a `transcript`
/// is still waiting to be transcribed, so the queue survives quitting the app.
struct MeetingInfo: Codable {
    var title: String
    var startedAt: Date
    var duration: TimeInterval
    var language: TranscriptLanguage
    /// Several people share the microphone (sitting in the room with you), so the mic track is split per voice too.
    /// Optional so meeting.json files from before this option still load.
    var roomSpeakers: Bool?
    /// File name of the finished transcript, nil while pending.
    var transcript: String?

    static let fileName = "meeting.json"

    static func load(from folder: URL) -> MeetingInfo? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MeetingInfo.self, from: data)
    }

    func save(to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// Meeting folders that were recorded but not yet transcribed, oldest first.
    static func pendingFolders(in root: URL) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders
            .compactMap { folder in load(from: folder).map { (folder, $0) } }
            .filter { $0.1.transcript == nil }
            .sorted { $0.1.startedAt < $1.1.startedAt }
            .map(\.0)
    }
}

/// Lets the transcription loop wait while the user has paused it.
actor PauseGate {
    private var paused = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func setPaused(_ paused: Bool) {
        self.paused = paused
        if !paused {
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    func waitWhilePaused() async {
        guard paused else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
