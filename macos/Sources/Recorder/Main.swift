import AVFoundation
import Foundation

/// Starts the menu bar app, or runs a command-line tool:
///   Recorder --transcribe <meeting folder> [auto|nl|en] [--room]
///                                                         re-transcribe a recorded meeting; --room also tells
///                                                         apart the voices on the microphone
///   Recorder --capture <seconds> <folder>                 record both tracks without the UI (for testing)
///   Recorder --cleanup <meetings folder>                  move audio older than 14 days to the Trash
///   Recorder --live-test <audio file> [notes folder] [--fast] [auto|nl|en]
///                                                         play a file through live assist at real speed as
///                                                         "Others" and print what it hears and suggests;
///                                                         --fast feeds it as fast as it can (timings are off)
///   Recorder --turns-test <audio file>                    print the speech turns live assist would cut, without
///                                                         transcribing (40 times real speed)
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
        case "--live-test" where arguments.count >= 2:
            let notes = arguments[safe: 2].map { URL(fileURLWithPath: $0) }
            let language = TranscriptLanguage(rawValue: arguments.last ?? "") ?? .auto
            let fast = arguments.contains("--fast")
            runCommand { try await liveTest(audio: URL(fileURLWithPath: arguments[1]), notes: notes, language: language,
                                            fast: fast) }
        case "--turns-test" where arguments.count >= 2:
            runCommand { try await turnsTest(audio: URL(fileURLWithPath: arguments[1])) }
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

    @MainActor
    private static func liveTest(audio: URL, notes: URL?, language: TranscriptLanguage, fast: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-live-test")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let notesFolder = notes.flatMap { $0.hasDirectoryPath ? $0 : nil }
        let assistant = MeetingAssistant(title: "Live test", language: language, folder: folder, notesFolder: notesFolder,
                                         micIsRoom: false)
        // The test is about automatic answers.
        assistant.automatic = true
        let start = ProcessInfo.processInfo.systemUptime
        func stamp() -> String { String(format: "[%5.1fs]", ProcessInfo.processInfo.systemUptime - start) }
        var printedLines = 0
        var lastAnswer = ""
        var lastTiming = ""
        var lastStatus = ""
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                if assistant.status != lastStatus { lastStatus = assistant.status; print(stamp(), "status:", lastStatus) }
                while printedLines < assistant.lines.count {
                    let line = assistant.lines[printedLines]
                    print(stamp(), "\(line.speaker): \(line.text)")
                    printedLines += 1
                }
                if let newest = assistant.suggestions.first?.text, newest != lastAnswer, !assistant.isAnswering {
                    lastAnswer = newest
                    print(stamp(), "SUGGESTION:\n\(lastAnswer)")
                }
                if assistant.timing != lastTiming { lastTiming = assistant.timing; print(stamp(), "timing:", lastTiming) }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        while !assistant.isReady { try await Task.sleep(for: .milliseconds(100)) }

        // Feed the file in 100 ms pieces at real speed, as the system audio tap would.
        let file = try AVAudioFile(forReading: audio)
        let format = file.processingFormat
        let piece = AVAudioFrameCount(format.sampleRate / 10)
        let sink = assistant.othersDetector.sink
        var next = ProcessInfo.processInfo.systemUptime
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: piece) else { break }
            try file.read(into: buffer, frameCount: piece)
            if let samples = buffer.floatChannelData?[0] {
                sink(samples, buffer.stride, Int(buffer.frameLength), format.sampleRate)
            }
            next += 0.1
            if !fast { try await Task.sleep(for: .seconds(max(0, next - ProcessInfo.processInfo.systemUptime))) }
        }
        // Trailing quiet, so the last turn ends.
        let silence = [Float](repeating: 0, count: Int(format.sampleRate) * 2)
        silence.withUnsafeBufferPointer { sink($0.baseAddress!, 1, silence.count, format.sampleRate) }
        // Wait until nothing new has been heard (or answered) for a while.
        var lastCount = -1
        repeat {
            lastCount = assistant.lines.count + assistant.suggestions.count
            try await Task.sleep(for: .seconds(fast ? 20 : 12))
        } while assistant.lines.count + assistant.suggestions.count != lastCount || assistant.isAnswering
        poll.cancel()
        assistant.stop()
    }

    private static func turnsTest(audio: URL) async throws {
        let turns = Counter()
        let speech = Counter()  // in tenths of a second
        let detector = TurnDetector(label: "Test") { turn in
            turns.add(1)
            speech.add(Int(turn.duration * 10))
            print(String(format: "%6.1fs of speech%@", turn.duration, turn.context.isEmpty && turn.duration >= 7.9 ? " (safety net)" : ""))
        }
        let file = try AVAudioFile(forReading: audio)
        let format = file.processingFormat
        let piece = AVAudioFrameCount(format.sampleRate / 10)
        let sink = detector.sink
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: piece) else { break }
            try file.read(into: buffer, frameCount: piece)
            if let samples = buffer.floatChannelData?[0] {
                sink(samples, buffer.stride, Int(buffer.frameLength), format.sampleRate)
            }
            // Fast, but slow enough for the sound classifier's results to keep up, as they do live.
            try await Task.sleep(for: .milliseconds(2.5))
        }
        let silence = [Float](repeating: 0, count: Int(format.sampleRate) * 2)
        silence.withUnsafeBufferPointer { sink($0.baseAddress!, 1, silence.count, format.sampleRate) }
        try await Task.sleep(for: .seconds(1))
        print(String(format: "%d turns, %.0f s of speech in %.0f s of audio", turns.value, Double(speech.value) / 10,
                     Double(file.length) / format.sampleRate))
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
