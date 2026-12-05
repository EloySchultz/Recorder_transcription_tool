import Foundation
import PDFKit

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

    struct Suggestion: Identifiable {
        let id = UUID()
        let at: TimeInterval  // seconds into the meeting
        /// The line it responds to (empty for "help me now").
        let respondsTo: String
        var text: String
        var timing = ""
        /// The points behind each option, fetched once the headlines are in (one request per option).
        var details: [Int: String] = [:]
        /// Options whose points are being written.
        var detailsPending: Set<Int> = []

        struct Option: Identifiable {
            let id: Int
            var headline: String
            var points: [String] = []
        }

        /// The numbered options with their points, read from Claude's reply (also while it is still coming in):
        /// first the six headlines, then after a DETAILS line a number per option followed by its "- " points.
        var options: [Option] {
            var options: [Option] = []
            var current: Int?
            var inDetails = false
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.uppercased().hasPrefix("DETAILS") {
                    inDetails = true
                    current = nil
                } else if let match = line.firstMatch(of: #/^\*{0,2}(\d)(?:[.):]\*{0,2}\s*(.*)|\*{0,2})$/#), let number = Int(match.1) {
                    let rest = String(match.2 ?? "").trimmingCharacters(in: .whitespaces)
                    if let index = options.firstIndex(where: { $0.id == number }) {
                        current = index
                        // A headline repeated in the details is not a point.
                        if !inDetails && !rest.isEmpty { options[index].headline = rest }
                    } else if !inDetails {
                        options.append(Option(id: number, headline: rest))
                        current = options.count - 1
                    }
                } else if let match = line.firstMatch(of: #/^[-•*]\s+(.+)$/#), let current {
                    options[current].points.append(String(match.1))
                }
            }
            for index in options.indices {
                guard let detail = details[options[index].id] else { continue }
                options[index].points += detail.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .map { $0.replacing(#/^[-•*]\s*/#, with: "") }
                    .filter { !$0.isEmpty }
            }
            return options
        }
    }

    @Published private(set) var lines: [Line] = []
    /// The DAT, once Me started it.
    @Published private(set) var agenda: MeetingAgenda?
    @Published private(set) var draftingAgenda = false
    /// How much of the notes made it into the prompt, and how full the model's context was on the last request.
    struct ContextUse {
        var notesCharacters = 0
        var notesFiles = 0
        var notesFilesFound = 0
        var lastRequestTokens = 0
    }
    @Published private(set) var contextUse = ContextUse()
    nonisolated static let notesLimit = 400_000
    /// Sonnet 4.6, Opus and Fable read up to 1M tokens.
    static let contextWindow = 1_000_000
    /// The whole DAT shows while Me says it, and folds away once the meeting is past the first point.
    @Published var showsDAT = true
    /// Every suggestion of the meeting, newest first; old ones stay so nothing scrolls away.
    @Published private(set) var suggestions: [Suggestion] = []
    /// Requests to Claude still running.
    @Published private(set) var answering = 0
    @Published private(set) var status = "Loading live speech model…"
    /// Timing of the last request, also when it had nothing to add.
    @Published private(set) var timing = ""
    /// Suggest on its own after others speak; off means only on request (space, Help me now, ⌃⌥⌘H).
    @Published var automatic = UserDefaults.standard.bool(forKey: "cmsAutomatic") {
        didSet { UserDefaults.standard.set(automatic, forKey: "cmsAutomatic") }
    }
    /// The live speech model has loaded (or failed to).
    @Published private(set) var isReady = false

    let title: String
    private let language: TranscriptLanguage
    private let folder: URL
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private let transcriber = LiveTranscriber()
    private let claude: ClaudeClient?
    private var system: [ClaudeClient.SystemBlock] = []
    /// The newest request, while it hasn't shown anything yet; a newer turn replaces it.
    private var waiting: (id: UUID, task: Task<Void, Never>)?
    private var running: [UUID: Task<Void, Never>] = [:]
    /// Per request: the suggestion it writes to, and when its first words appeared.
    private var shown: [UUID: (suggestion: UUID, at: TimeInterval)] = [:]
    /// Per suggestion: what Claude saw and answered, to ask for the points behind an option later.
    private var detailContext: [UUID: (conversation: String, headlines: String)] = [:]
    private var detailTasks: [UUID: Task<Void, Never>] = [:]
    /// When Me last asked for (or got) help; the agenda check waits until Me has been idle a while.
    private var lastHelp = ProcessInfo.processInfo.systemUptime
    private var lastCheck = 0.0
    private var linesAtCheck = 0
    private var agendaCheck: Task<Void, Never>?
    private var agendaLoop: Task<Void, Never>?
    /// Options opened while their headlines were still coming in.
    private var wantedPoints: [UUID: Set<Int>] = [:]
    private(set) var meDetector: TurnDetector!
    private(set) var othersDetector: TurnDetector!
    /// "Room" when other people may speak into the microphone too (no call audio, or Group), else "Me".
    private let micSpeaker: String
    /// Turns handed over by the detectors and not yet transcribed.
    private let inFlight = Counter()
    /// "Help me now" is waiting for the last words to be transcribed.
    @Published private var catchingUp = 0

    init(title: String, language: TranscriptLanguage, folder: URL, notesFolder: URL?, micIsRoom: Bool) {
        self.title = title
        self.language = language
        self.folder = folder
        micSpeaker = micIsRoom ? "Room" : "Me"
        claude = APIKeyStore.load().map { ClaudeClient(apiKey: $0) }
        meDetector = TurnDetector(label: "Me") { [weak self, inFlight, micSpeaker] turn in
            inFlight.add(1)
            Task {
                await self?.heard(turn, speaker: micSpeaker)
                inFlight.add(-1)
            }
        }
        othersDetector = TurnDetector(label: "Others") { [weak self, inFlight] turn in
            inFlight.add(1)
            Task {
                await self?.heard(turn, speaker: "Others")
                inFlight.add(-1)
            }
        }
        Task { await start(notesFolder: notesFolder) }
    }

    private func start(notesFolder: URL?) async {
        var notes = ""
        if let notesFolder {
            let loaded = await Task.detached { Self.loadNotes(from: notesFolder) }.value
            notes = loaded.text
            contextUse.notesCharacters = loaded.text.count
            contextUse.notesFiles = loaded.used
            contextUse.notesFilesFound = loaded.found
        }
        system = [ClaudeClient.SystemBlock(text: Self.instructions, cached: notes.isEmpty)]
        if !notes.isEmpty {
            system.append(ClaudeClient.SystemBlock(text: """
                Notes Me prepared for this conversation. The people Me is talking to are the ones the notes are \
                about (for an appraisal, the manager), even while the talk is still small talk or about something \
                else: that is the warm-up, and the plan applies once the conversation gets there. Never suggest \
                this is a different meeting or that the plan is for later.

                \(notes)
                """, cached: true))
        }
        if let claude {
            Task {
                do {
                    let started = ProcessInfo.processInfo.systemUptime
                    let tokens = try await claude.prewarm(system: system)
                    contextUse.lastRequestTokens = tokens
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
        isReady = true
    }

    var isAnswering: Bool { answering > 0 || catchingUp > 0 }

    func stop() {
        running.values.forEach { $0.cancel() }
        detailTasks.values.forEach { $0.cancel() }
        agendaCheck?.cancel()
        agendaLoop?.cancel()
        writeTranscript()
    }

    /// "Help me now": suggest what to say or ask next, whatever was said last.
    /// First transcribes what was said up to now (also a sentence still going on), so the answer includes it.
    func helpNow() {
        let pressedAt = ProcessInfo.processInfo.systemUptime
        catchingUp += 1
        Task {
            await meDetector.flush()
            await othersDetector.flush()
            // Every turn cut so far is counted now; wait (at most a few seconds) until they are in the transcript.
            while inFlight.value > 0 && ProcessInfo.processInfo.systemUptime - pressedAt < 8 {
                try? await Task.sleep(for: .milliseconds(30))
            }
            catchingUp -= 1
            Log.info("CMS help now: transcript caught up in \(Self.seconds(ProcessInfo.processInfo.systemUptime - pressedAt))")
            requestAnswer(for: nil, speechEndedAt: pressedAt)
        }
    }

    private func heard(_ turn: SpeechTurn, speaker: String) async {
        let text = await transcriber.transcribe(turn.audio, context: turn.context, language: language)
        let heardAt = ProcessInfo.processInfo.systemUptime
        guard !text.isEmpty else {
            Log.info("CMS dropped \(speaker) turn (\(Self.seconds(turn.duration)) of audio): no speech recognised")
            return
        }
        let line = Line(speaker: speaker, at: turn.speechEndedAt - turn.duration - startedAt, text: text)
        lines.append(line)
        Log.info("CMS heard \(speaker) (\(Self.seconds(turn.duration)) of audio, \(text.count) characters) \(Self.seconds(heardAt - turn.speechEndedAt)) after speech ended")
        // React when someone other than (only) Me has finished speaking; a cut-off long turn isn't finished yet.
        if automatic && speaker != "Me" && turn.speakerPaused {
            requestAnswer(for: line, speechEndedAt: turn.speechEndedAt, heardAt: heardAt)
        }
    }

    private func requestAnswer(for line: Line?, speechEndedAt: TimeInterval, heardAt: TimeInterval? = nil) {
        guard let claude else { return }
        // Me's request goes first: a background agenda check gives way.
        lastHelp = ProcessInfo.processInfo.systemUptime
        agendaCheck?.cancel()
        // A request that hasn't shown anything yet is outdated by the new turn; one that has keeps going.
        if let waiting {
            waiting.task.cancel()
            finish(waiting.id)
        }
        let id = UUID()
        let conversation = conversationSoFar()
        let user = prompt(trigger: line, conversation: conversation)
        let system = system
        answering += 1
        let task = Task {
            do {
                let stream = { try await self.ask(claude, system: system, user: user) { text in
                    Task { @MainActor in self.show(text, request: id, for: line, conversation: conversation) }
                } }
                let text: String
                do {
                    text = try await stream()
                } catch let error as URLError where [.networkConnectionLost, .timedOut].contains(error.code)
                                                   && shown[id] == nil {
                    // Usually a connection that went stale during a quiet stretch: one more try on a fresh one.
                    Log.info("CMS answer: \(error.code == .timedOut ? "timed out" : "connection lost"), retrying")
                    text = try await stream()
                }
                if status != "Listening" && !status.hasPrefix("Loading") { status = "Listening" }
                guard !Task.isCancelled else { return }
                if Self.isNone(text) {
                    // Claude sometimes explains first ("Eloy said this himself. NONE"): take it back.
                    if let suggestion = shown[id]?.suggestion { suggestions.removeAll { $0.id == suggestion } }
                    shown[id] = nil
                } else {
                    show(text, request: id, for: line, conversation: conversation)
                    if let suggestion = shown[id]?.suggestion {
                        detailContext[suggestion] = (conversation, text)
                        loadWantedPoints(of: suggestion)
                    }
                }
                let done = ProcessInfo.processInfo.systemUptime
                var parts: [String] = []
                if let heardAt { parts.append("heard \(Self.seconds(heardAt - speechEndedAt))") }
                if let first = shown[id]?.at { parts.append("first words \(Self.seconds(first - speechEndedAt))") }
                parts.append(shown[id] == nil ? "nothing to add (\(Self.seconds(done - speechEndedAt)))"
                                              : "done \(Self.seconds(done - speechEndedAt))")
                timing = parts.joined(separator: " · ")
                if let suggestion = shown[id]?.suggestion, let index = suggestions.firstIndex(where: { $0.id == suggestion }) {
                    suggestions[index].timing = timing
                }
                Log.info("CMS answer: \(timing)")
            } catch {
                if !Task.isCancelled && !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    status = error.localizedDescription
                    Log.info("CMS answer failed: \(error)")
                }
            }
            finish(id)
        }
        running[id] = task
        waiting = (id, task)
    }

    /// The points behind one option, asked for when Me opens it; each option is asked once.
    /// Me's click goes first: it doesn't wait for the other headlines, only for this option's own line.
    func loadPoints(option: Int, of suggestion: UUID) {
        guard let claude, let context = detailContext[suggestion],
              let index = suggestions.firstIndex(where: { $0.id == suggestion }),
              suggestions[index].details[option] == nil, !suggestions[index].detailsPending.contains(option) else { return }
        var headlines = context.headlines
        if headlines.isEmpty {
            // Still coming in: the option's line is complete once the next line has started.
            let text = suggestions[index].text
            guard let line = text.range(of: #"(?m)^\*{0,2}"# + "\(option)" + #"[.):]"#, options: .regularExpression),
                  text[line.upperBound...].contains("\n") else {
                wantedPoints[suggestion, default: []].insert(option)
                return
            }
            headlines = String(text[..<text[line.upperBound...].firstIndex(of: "\n")!])
        }
        suggestions[index].detailsPending.insert(option)
        let user = """
            \(context.conversation)
            You gave Me these options for this moment:
            \(headlines)

            Now write the points behind option \(option) only: 2-3 lines starting with "- ", each a full sentence \
            Me can say as it stands, giving the reasoning or facts to mention in order (reasoning before \
            conclusions). If a conversation technique from the notes fits, name it briefly in one of the points. \
            Reply with only these lines.
            """
        let system = system
        let started = ProcessInfo.processInfo.systemUptime
        let key = UUID()
        detailTasks[key] = Task {
            do {
                _ = try await ask(claude, system: system, user: user) { text in
                    Task { @MainActor in self.setDetails(text, option: option, of: suggestion) }
                }
                Log.info("CMS points for option \(option): \(Self.seconds(ProcessInfo.processInfo.systemUptime - started))")
            } catch {
                if !(error is CancellationError) { Log.info("CMS points for option \(option) failed: \(error)") }
            }
            if let index = suggestions.firstIndex(where: { $0.id == suggestion }) {
                suggestions[index].detailsPending.remove(option)
            }
            detailTasks[key] = nil
        }
    }

    private func loadWantedPoints(of suggestion: UUID) {
        for option in wantedPoints.removeValue(forKey: suggestion) ?? [] {
            loadPoints(option: option, of: suggestion)
        }
    }

    /// Every request goes through here, to keep the context meter current.
    private func ask(_ claude: ClaudeClient, system: [ClaudeClient.SystemBlock], user: String,
                     onText: @escaping @Sendable (String) -> Void = { _ in }) async throws -> String {
        try await claude.stream(system: system, user: user, onText: onText) { tokens in
            Task { @MainActor in self.contextUse.lastRequestTokens = tokens }
        }
    }

    private func setDetails(_ text: String, option: Int, of suggestion: UUID) {
        guard let index = suggestions.firstIndex(where: { $0.id == suggestion }) else { return }
        suggestions[index].details[option] = text
    }

    // MARK: Agenda

    /// Drafts the DAT from the notes and the opening; the header then follows the agenda.
    func startAgenda() {
        guard let claude, !draftingAgenda else { return }
        draftingAgenda = true
        agendaCheck?.cancel()
        let user = "\(conversationSoFar())\n\(MeetingAgenda.draftTask)"
        let system = system
        Task {
            defer { draftingAgenda = false }
            do {
                let text = try await ask(claude, system: system, user: user)
                guard let json = MeetingAgenda.json(text),
                      let agenda = MeetingAgenda(draft: json, now: ProcessInfo.processInfo.systemUptime) else {
                    Log.info("CMS DAT draft unreadable: \(text.prefix(300))")
                    status = "Couldn't draft the agenda, try again"
                    return
                }
                self.agenda = agenda
                lastCheck = ProcessInfo.processInfo.systemUptime
                linesAtCheck = lines.count
                Log.info("CMS DAT: \(agenda.items.count) points, \(Int(agenda.totalMinutes)) min")
                startAgendaLoop()
            } catch {
                status = error.localizedDescription
                Log.info("CMS DAT draft failed: \(error)")
            }
        }
    }

    /// Me moves to another agenda point (← →).
    func moveAgenda(by step: Int) {
        guard var agenda else { return }
        agenda.move(to: agenda.current + step, now: ProcessInfo.processInfo.systemUptime)
        setAgenda(agenda)
    }

    private func setAgenda(_ agenda: MeetingAgenda) {
        if agenda.current > (self.agenda?.current ?? 0) { showsDAT = false }
        self.agenda = agenda
    }

    /// Option 7: the way on to the next agenda point, added to the newest suggestion.
    private func showMoveOn(_ sentence: String) {
        let headline = "7. ⏭ \(sentence)"
        if let first = suggestions.first, detailContext[first.id]?.headlines.isEmpty == false {
            var lines = first.text.components(separatedBy: .newlines).filter { !$0.hasPrefix("7.") }
            lines.append(headline)
            suggestions[0].text = lines.joined(separator: "\n")
            suggestions[0].details[7] = nil
            detailContext[first.id]?.headlines = suggestions[0].text
        } else {
            let suggestion = Suggestion(at: ProcessInfo.processInfo.systemUptime - startedAt, respondsTo: "", text: headline)
            suggestions.insert(suggestion, at: 0)
            detailContext[suggestion.id] = (conversationSoFar(), headline)
        }
    }

    private func startAgendaLoop() {
        agendaLoop?.cancel()
        agendaLoop = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                checkAgendaIfIdle()
            }
        }
    }

    /// In the background, once Me has had no help for 10 s and there is new talk: which point is the meeting
    /// on, and does it need a nudge to move on? Me's own requests cancel it.
    private func checkAgendaIfIdle() {
        let now = ProcessInfo.processInfo.systemUptime
        guard let claude, let agenda, agendaCheck == nil, answering == 0, catchingUp == 0, !draftingAgenda,
              now - lastHelp >= 10, now - lastCheck >= 30, lines.count > linesAtCheck else { return }
        lastCheck = now
        linesAtCheck = lines.count
        let user = "\(conversationSoFar())\n\(agenda.summary(now: now))\n\n\(MeetingAgenda.checkTask)"
        let system = system
        agendaCheck = Task {
            defer { agendaCheck = nil }
            do {
                let text = try await ask(claude, system: system, user: user)
                guard !Task.isCancelled, let json = MeetingAgenda.json(text), var agenda = self.agenda else { return }
                let now = ProcessInfo.processInfo.systemUptime
                agenda.items += (json["add"] as? [[String: Any]] ?? []).compactMap(MeetingAgenda.item)
                    .filter { new in !agenda.items.contains { $0.title.lowercased() == new.title.lowercased() } }
                // Claude only moves the agenda one point forward at a time; going back is Me's call (←).
                if let current = (json["current"] as? NSNumber)?.intValue, current - 1 > agenda.current {
                    agenda.move(to: agenda.current + 1, now: now)
                }
                setAgenda(agenda)
                if let next = json["next"] as? String, !next.isEmpty { showMoveOn(next) }
                Log.info("CMS agenda check: point \(agenda.current + 1) in \(Self.seconds(now - lastCheck))")
            } catch {
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    Log.info("CMS agenda check failed: \(error)")
                }
            }
        }
    }

    private func finish(_ request: UUID) {
        guard running.removeValue(forKey: request) != nil else { return }
        answering -= 1
        lastHelp = ProcessInfo.processInfo.systemUptime
        shown[request] = nil
        if waiting?.id == request { waiting = nil }
    }

    /// The reply says nothing needs a response.
    private static func isNone(_ text: String) -> Bool {
        text.range(of: #"\bNONE\b"#, options: .regularExpression) != nil
    }

    /// Shows the answer streamed so far: the first words add a suggestion on top, later ones update it.
    private func show(_ text: String, request: UUID, for line: Line?, conversation: String) {
        guard running[request] != nil else { return }
        // "NONE" means nothing needs a response: add nothing.
        if "NONE".hasPrefix(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return }
        if let suggestion = shown[request]?.suggestion {
            if let index = suggestions.firstIndex(where: { $0.id == suggestion }) { suggestions[index].text = text }
            // An option Me opened while it was still coming in can be asked for once its line is complete.
            loadWantedPoints(of: suggestion)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let suggestion = Suggestion(at: now - startedAt, respondsTo: line?.text ?? "", text: text)
        suggestions.insert(suggestion, at: 0)
        // Headlines empty: still coming in (see loadPoints).
        detailContext[suggestion.id] = (conversation, "")
        shown[request] = (suggestion.id, now)
        if waiting?.id == request { waiting = nil }
    }

    private func conversationSoFar() -> String {
        // The last ~20 minutes of talk is plenty for a reply and keeps every request small.
        var transcript = ""
        for line in lines.reversed() {
            let entry = "[\(TranscriptWriter.timestamp(Float(line.at)))] \(line.speaker): \(line.text)\n"
            if transcript.count + entry.count > 20_000 { break }
            transcript = entry + transcript
        }
        return """
            Meeting: \(title)

            Transcript so far (live and rough, newest last):
            \(transcript)
            """
    }

    private func prompt(trigger: Line?, conversation: String) -> String {
        let task = trigger == nil
            ? """
                Me asked for help now. Give the 6 options for this moment: what was said last. If the last \
                lines hold a question to Me that Me hasn't answered yet, options 2-6 are all ways to answer it.
                """
            : """
                Someone just finished speaking (the last line). If it is a question or request aimed at Me, or \
                something Me should respond to, give the 6 options. If nothing needs a response from Me \
                right now (for example because Me said it), reply with only the word NONE and nothing else, \
                no explanation.
                """
        let agenda = agenda.map { "\n\($0.summary(now: ProcessInfo.processInfo.systemUptime))\n\(MeetingAgenda.suggestionRules)\n" } ?? ""
        // The last few sets of options, so new ones bring something new.
        let earlier = suggestions.prefix(3).map { suggestion in
            "[\(TranscriptWriter.timestamp(Float(suggestion.at)))]\n" + suggestion.options.map { "\($0.id). \($0.headline)" }.joined(separator: "\n")
        }
        let given = earlier.isEmpty ? "" : """

            Options you already gave Me (newest first). Don't repeat them or say the same in other words: bring \
            new angles, facts and questions, and leave out points Me has already made in the transcript. Only \
            repeat one when the conversation clearly comes back to it.
            \(earlier.joined(separator: "\n\n"))

            """
        return """
            \(conversation)\(agenda)\(given)
            \(task)

            Unless you reply NONE, reply with only the 6 numbered headlines. No remarks about the notes, \
            about whether the conversation fits them, or about what kind of conversation it is.
            """
    }

    private static let instructions = """
        You help the user ("Me") during a live meeting. The transcript is produced live by speech recognition, \
        so expect misheard words. Speakers: "Me" is the user's microphone; "Others" is everyone on the other side \
        of a call; "Room" is the microphone in a room where several people talk, the user among them, so judge \
        from what is said who is speaking and whether it is addressed to the user.

        Help with the conversation as it actually goes, small talk and other topics included, while option 1 \
        (below) keeps steering towards Me's plan.

        The notes often hold Me's preparation: a strategy or storyline for the conversation, the order in which to \
        bring things up, and rules for how to talk. Follow that plan. Work out from the transcript where in it the \
        conversation is now, and suggest the next step of the plan instead of jumping ahead or repeating what Me \
        already said.

        Build arguments the way the plan does: the reasoning first, then the conclusion. Never give a number, \
        demand or conclusion without the reasoning the notes give for it, and put that reasoning before it (where \
        a figure comes from, before the figure). Labels and analysis in the notes that are only background for Me \
        are not things to say out loud.

        Always give exactly 6 numbered options in the language of the meeting, readable at a glance while \
        talking. A headline per option, each one short sentence (at most about 12 words) Me can say as it stands.
        1. Always the next step of the storyline in the notes, said to the people in this conversation, with a \
        natural bridge from what is being discussed now: from small talk to the main subject, or from the current \
        point to the next one in the plan. If the notes hold no plan, the most useful way to move the conversation \
        forward.
        2-6. Things Me could say now in response to the last thing said, not to earlier topics the conversation \
        has moved on from: a question to ask, or a reaction, point or remark to mention. If Me was just asked \
        something, all of 2-6 are different answers to that question (reasoning first, facts from the notes \
        where they help). In a Room line the question to Me is often the last sentence, after the speaker's own \
        reaction.
        Never invent facts about Me: where an answer depends on something only Me knows (an opinion, an \
        experience), leave that part open as [...].

        If the notes hold conversation techniques (for example listening, summarising and asking further, \
        SPIN questions, handling objections, a commitment check), use the one that fits the moment in the \
        options.
        """

    /// All Markdown, text and PDF files in the folder (and below), newest first, up to ~100k tokens.
    nonisolated static func loadNotes(from folder: URL) -> (text: String, used: Int, found: Int) {
        let limit = notesLimit
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles]) else { return ("", 0, 0) }
        let notes = files.compactMap { $0 as? URL }
            .filter { ["md", "markdown", "txt", "pdf"].contains($0.pathExtension.lowercased()) }
            .sorted {
                let first = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let second = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return first > second
            }
        var text = ""
        var used = 0
        for file in notes {
            let content = file.pathExtension.lowercased() == "pdf"
                ? PDFDocument(url: file)?.string
                : try? String(contentsOf: file, encoding: .utf8)
            guard let content, !content.isEmpty else { continue }
            let path = file.path.replacingOccurrences(of: folder.path + "/", with: "")
            let entry = "<note path=\"\(path)\">\n\(content)\n</note>\n\n"
            // A file that doesn't fit is left out; smaller (older) ones may still fit.
            if text.count + entry.count > limit { continue }
            text += entry
            used += 1
        }
        Log.info("CMS loaded \(used) of \(notes.count) notes (\(text.count) characters) from \(folder.lastPathComponent)")
        return (text, used, notes.count)
    }

    private func writeTranscript() {
        guard !lines.isEmpty else { return }
        var body = lines.map { "**\($0.speaker)** [\(TranscriptWriter.timestamp(Float($0.at)))]: \($0.text)" }
            .joined(separator: "\n\n")
        if !suggestions.isEmpty {
            body += "\n\n## Suggestions\n\n" + suggestions.reversed().map { suggestion in
                let about = suggestion.respondsTo.isEmpty ? "Help me now" : "“\(suggestion.respondsTo)”"
                let options = suggestion.options.map { option in
                    (["\(option.id). \(option.headline)"] + option.points.map { "    - \($0)" }).joined(separator: "\n")
                }
                let text = options.isEmpty ? suggestion.text : options.joined(separator: "\n")
                return "**[\(TranscriptWriter.timestamp(Float(suggestion.at)))]** \(about)\n\n\(text)"
            }.joined(separator: "\n\n")
        }
        if let agenda {
            body += "\n\n## Agenda\n\n\(agenda.summary(now: ProcessInfo.processInfo.systemUptime))"
        }
        try? "# \(title) (live)\n\n\(body)\n".write(to: folder.appendingPathComponent("live.md"), atomically: true, encoding: .utf8)
    }

    nonisolated static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.1fs", value)
    }
}

/// A count shared between the audio queues and the main actor.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func add(_ amount: Int) { lock.withLock { count += amount } }
}
