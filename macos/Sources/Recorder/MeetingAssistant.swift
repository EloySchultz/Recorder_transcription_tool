import Foundation

/// CMS (live meeting assist): transcribes each turn as soon as the speaker pauses and, when the other side
/// has spoken, asks Claude what you could say, using the meeting so far and the notes in a chosen folder.
@MainActor
final class MeetingAssistant: ObservableObject {
    struct Line: Identifiable {
        let id = UUID()
        let speaker: String
        let at: TimeInterval  // seconds into the meeting
        let text: String
    }

    @Published private(set) var lines: [Line] = []
    @Published private(set) var answer = ""
    /// The line the answer responds to (empty for "help me now").
    @Published private(set) var answerFor = ""
    @Published private(set) var isAnswering = false
    @Published private(set) var status = "Loading live speech model…"
    @Published private(set) var timing = ""

    let title: String
    private let language: TranscriptLanguage
    private let folder: URL
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private let transcriber = LiveTranscriber()
    private let claude: ClaudeClient?
    private var system: [ClaudeClient.SystemBlock] = []
    private var answerTask: Task<Void, Never>?
    /// Counts answer requests; only the newest may update the panel.
    private var generation = 0
    private var firstWordsAt: TimeInterval?
    private(set) var meDetector: TurnDetector!
    private(set) var othersDetector: TurnDetector!

    init(title: String, language: TranscriptLanguage, folder: URL, notesFolder: URL?) {
        self.title = title
        self.language = language
        self.folder = folder
        claude = APIKeyStore.load().map { ClaudeClient(apiKey: $0) }
        meDetector = TurnDetector(label: "Me") { [weak self] turn in
            Task { await self?.heard(turn, speaker: "Me") }
        }
        othersDetector = TurnDetector(label: "Others") { [weak self] turn in
            Task { await self?.heard(turn, speaker: "Others") }
        }
        Task { await start(notesFolder: notesFolder) }
    }

    private func start(notesFolder: URL?) async {
        var notes = ""
        if let notesFolder { notes = await Task.detached { Self.loadNotes(from: notesFolder) }.value }
        system = [ClaudeClient.SystemBlock(text: Self.instructions, cached: notes.isEmpty)]
        if !notes.isEmpty {
            system.append(ClaudeClient.SystemBlock(text: "The user's notes for this meeting:\n\n\(notes)", cached: true))
        }
        if let claude {
            Task {
                do {
                    let started = ProcessInfo.processInfo.systemUptime
                    let tokens = try await claude.prewarm(system: system)
                    Log.info("CMS prompt cache warmed: \(tokens) tokens in \(Self.seconds(ProcessInfo.processInfo.systemUptime - started))")
                } catch {
                    Log.info("CMS prewarm failed: \(error)")
                    status = error.localizedDescription
                }
            }
        }
        do {
            try await transcriber.prepare()
            if status.hasPrefix("Loading") {
                status = claude == nil ? "Listening. No Claude API key set: add one in the Recorder window." : "Listening"
            }
        } catch {
            status = "Live speech model failed to load: \(error.localizedDescription)"
        }
    }

    func stop() {
        answerTask?.cancel()
        writeTranscript()
    }

    /// "Help me now": suggest what to say or ask next, whatever was said last.
    func helpNow() {
        requestAnswer(for: nil, speechEndedAt: ProcessInfo.processInfo.systemUptime)
    }

    private func heard(_ turn: SpeechTurn, speaker: String) async {
        let text = await transcriber.transcribe(turn.audio, language: language)
        let heardAt = ProcessInfo.processInfo.systemUptime
        guard !text.isEmpty else { return }
        let line = Line(speaker: speaker, at: turn.speechEndedAt - turn.duration - startedAt, text: text)
        lines.append(line)
        Log.info("CMS heard \(speaker) \(Self.seconds(heardAt - turn.speechEndedAt)) after speech ended")
        // Only react when the other side has finished speaking; a cut-off long turn isn't finished yet.
        if speaker == "Others" && turn.speakerPaused {
            requestAnswer(for: line, speechEndedAt: turn.speechEndedAt, heardAt: heardAt)
        }
    }

    private func requestAnswer(for line: Line?, speechEndedAt: TimeInterval, heardAt: TimeInterval? = nil) {
        guard let claude else { return }
        answerTask?.cancel()
        generation += 1
        let current = generation
        firstWordsAt = nil
        let user = prompt(trigger: line)
        let system = system
        isAnswering = true
        answerTask = Task {
            do {
                let text = try await claude.stream(system: system, user: user) { [weak self] text in
                    Task { @MainActor in self?.show(text, for: line, generation: current) }
                }
                guard generation == current else { return }
                show(text, for: line, generation: current)
                let done = ProcessInfo.processInfo.systemUptime
                var parts: [String] = []
                if let heardAt { parts.append("heard \(Self.seconds(heardAt - speechEndedAt))") }
                if let firstWordsAt { parts.append("first words \(Self.seconds(firstWordsAt - speechEndedAt))") }
                parts.append(firstWordsAt == nil ? "nothing to add (\(Self.seconds(done - speechEndedAt)))"
                                                 : "done \(Self.seconds(done - speechEndedAt))")
                timing = parts.joined(separator: " · ")
                Log.info("CMS answer: \(timing)")
            } catch {
                guard generation == current, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
                status = error.localizedDescription
                Log.info("CMS answer failed: \(error)")
            }
            if generation == current { isAnswering = false }
        }
    }

    /// Shows the answer streamed so far, unless a newer request replaced it.
    private func show(_ text: String, for line: Line?, generation: Int) {
        guard generation == self.generation else { return }
        // "NONE" means nothing needs a response: keep showing the previous answer.
        if "NONE".hasPrefix(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return }
        if firstWordsAt == nil {
            firstWordsAt = ProcessInfo.processInfo.systemUptime
            answerFor = line?.text ?? ""
        }
        answer = text
    }

    private func prompt(trigger: Line?) -> String {
        // The last ~20 minutes of talk is plenty for a reply and keeps every request small.
        var transcript = ""
        for line in lines.reversed() {
            let entry = "[\(TranscriptWriter.timestamp(Float(line.at)))] \(line.speaker): \(line.text)\n"
            if transcript.count + entry.count > 20_000 { break }
            transcript = entry + transcript
        }
        let task = trigger == nil
            ? "Me pressed \"help me now\". Suggest what Me could say or ask next."
            : "Others just finished speaking (the last line). Does Me need to respond?"
        return "Meeting: \(title)\n\nTranscript so far (live and rough, newest last):\n\(transcript)\n\(task)"
    }

    private static let instructions = """
        You help the user ("Me") during a live meeting. The transcript is produced live by speech recognition, \
        so expect misheard words. "Others" is everyone on the other side of the call.

        Read the transcript, focusing on the last line. If it is a question or request aimed at Me, or something \
        Me should respond to, write what Me could say: at most 3 short bullet points, readable at a glance while \
        talking, in the language of the meeting. Use concrete facts, numbers and names from the user's notes \
        where they help, and say which note they come from. If the notes don't cover it, say so in a few words \
        and suggest a good follow-up question instead of guessing.

        If nothing needs a response from Me right now, reply with exactly: NONE
        """

    /// All Markdown and text files in the folder (and below), newest first, up to ~100k tokens.
    nonisolated static func loadNotes(from folder: URL) -> String {
        let limit = 400_000
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles]) else { return "" }
        let notes = files.compactMap { $0 as? URL }
            .filter { ["md", "markdown", "txt"].contains($0.pathExtension.lowercased()) }
            .sorted {
                let first = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let second = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return first > second
            }
        var text = ""
        var used = 0
        for file in notes {
            guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let path = file.path.replacingOccurrences(of: folder.path + "/", with: "")
            let entry = "<note path=\"\(path)\">\n\(content)\n</note>\n\n"
            if text.count + entry.count > limit { break }
            text += entry
            used += 1
        }
        Log.info("CMS loaded \(used) of \(notes.count) notes (\(text.count) characters) from \(folder.lastPathComponent)")
        return text
    }

    private func writeTranscript() {
        guard !lines.isEmpty else { return }
        let body = lines.map { "**\($0.speaker)** [\(TranscriptWriter.timestamp(Float($0.at)))]: \($0.text)" }
            .joined(separator: "\n\n")
        try? "# \(title) (live)\n\n\(body)\n".write(to: folder.appendingPathComponent("live.md"), atomically: true, encoding: .utf8)
    }

    nonisolated static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.1fs", value)
    }
}
