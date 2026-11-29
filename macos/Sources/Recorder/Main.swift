import Foundation

/// Starts the menu bar app, or runs a command-line tool:
///   Recorder --transcribe <meeting folder> [auto|nl|en] [--room]
///                                                         re-transcribe a recorded meeting; --room also tells
///                                                         apart the voices on the microphone
///   Recorder --capture <seconds> <folder>                 record both tracks without the UI (for testing)
///   Recorder --cleanup <meetings folder>                  move audio older than 14 days to the Trash
@main
enum Main {
    // Synchronous on purpose: running the app's run loop inside an async main would block
    // the main actor, and every `Task { @MainActor ... }` in the UI would silently never run.
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case "--transcribe" where arguments.count >= 2:
            runCommand {
                try await transcribe(folder: URL(fileURLWithPath: arguments[1]),
                                     language: TranscriptLanguage(rawValue: arguments[safe: 2] ?? "") ?? .auto,
                                     roomSpeakers: arguments.contains("--room"))
            }
        case "--capture" where arguments.count >= 3:
            runCommand {
                try await capture(seconds: Double(arguments[1]) ?? 10, folder: URL(fileURLWithPath: arguments[2]))
            }
        case "--cleanup" where arguments.count >= 2:
            let cleaned = AudioCleanup.run(in: URL(fileURLWithPath: arguments[1]))
            print(cleaned.isEmpty ? "Nothing older than 14 days." : cleaned.map(\.lastPathComponent).joined(separator: "\n"))
        default:
            MainActor.assumeIsolated { RecorderApp.main() }
        }
    }

    private static func runCommand(_ work: @escaping @Sendable () async throws -> Void) -> Never {
        Task {
            do {
                try await work()
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        dispatchMain()
    }

    private static func transcribe(folder: URL, language: TranscriptLanguage, roomSpeakers: Bool) async throws {
        let created = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        var info = MeetingInfo.load(from: folder)
            ?? MeetingInfo(title: folder.lastPathComponent, startedAt: created, duration: 0, language: language)
        info.language = language
        info.roomSpeakers = roomSpeakers
        let transcriber = Transcriber()
        let gate = PauseGate()
        print("Loading speech model…")
        let start = Date()

        // RECORDER_TEST_PAUSE=<seconds>: pause 3 s into transcription for that long (to test pausing).
        if let pause = ProcessInfo.processInfo.environment["RECORDER_TEST_PAUSE"].flatMap(Double.init) {
            Task {
                try await Task.sleep(for: .seconds(3))
                print("[\(Int(Date().timeIntervalSince(start)))s] PAUSE")
                await gate.setPaused(true)
                try await Task.sleep(for: .seconds(pause))
                print("[\(Int(Date().timeIntervalSince(start)))s] RESUME")
                await gate.setPaused(false)
            }
        }
        let url = try await transcriber.transcribeMeeting(in: folder, info: info, gate: gate) { message, progress in
            print("[\(Int(Date().timeIntervalSince(start)))s] \(Int(progress * 100))% \(message)")
        }
        print("Wrote \(url.path) in \(Int(Date().timeIntervalSince(start)))s")
    }

    private static func capture(seconds: Double, folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await MicRecorder.requestPermission()
        let system = SystemAudioRecorder()
        try system.start(writingTo: folder.appendingPathComponent("others.m4a"))
        let mic = MicRecorder()
        try mic.start(writingTo: folder.appendingPathComponent("me.m4a"))
        print("Recording for \(Int(seconds))s…")
        try await Task.sleep(for: .seconds(seconds))
        mic.stop()
        system.stop()
        print("Saved to \(folder.path)\(system.heardAudio ? "" : " (system audio was silent — check permission)")")
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
