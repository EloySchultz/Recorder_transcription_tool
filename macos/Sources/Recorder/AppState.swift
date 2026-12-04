import AppKit
import Foundation

@MainActor
final class AppState: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording(since: Date)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var status = ""
    @Published private(set) var modelReady = false
    @Published private(set) var lastTranscript: URL?
    /// Title of the meeting being recorded, as typed in the new-recording dialog (may be empty).
    @Published private(set) var recordingTitle = ""
    @Published var language: TranscriptLanguage {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: "language") }
    }

    /// Meeting folders waiting to be transcribed; the first one is in progress.
    @Published private(set) var queue: [URL] = []
    @Published private(set) var transcriptionStatus = ""
    @Published private(set) var transcriptionProgress = 0.0
    @Published private(set) var isPaused = false

    static let meetingsFolder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Meetings", isDirectory: true)

    private let transcriber = Transcriber()
    private let pauseGate = PauseGate()
    private var worker: Task<Void, Never>?
    private var mic: MicRecorder?
    private var system: SystemAudioRecorder?
    private var meetingFolder: URL?
    private var recordingRoomSpeakers = false
    /// Live assist (CMS) for the meeting being recorded, if it was turned on.
    @Published private(set) var assistant: MeetingAssistant?
    private var assistantPanel: AssistantPanel?
    /// Whether the user had paused the queue before live assist paused it.
    private var pausedBeforeLiveAssist = false
    @Published private(set) var hasAPIKey = APIKeyStore.load() != nil
    /// Closes the menu bar popover, so it doesn't linger behind (and after) the new-recording dialog.
    var closePopover: () -> Void = {}

    init() {
        language = TranscriptLanguage(rawValue: UserDefaults.standard.string(forKey: "language") ?? "") ?? .auto
        Log.info("App launched")
        Task {
            await loadModel()
            // Pick up meetings that were still waiting when the app last quit.
            queue = MeetingInfo.pendingFolders(in: Self.meetingsFolder)
            startWorkerIfNeeded()
        }
        // The app usually runs for days, so check again every few hours.
        Task {
            while true {
                AudioCleanup.run(in: Self.meetingsFolder)
                try? await Task.sleep(for: .seconds(6 * 60 * 60))
            }
        }
    }

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    /// Live input levels while recording; nil when that source isn't being recorded.
    var systemLevel: AudioLevel? { system?.level }
    var micLevel: AudioLevel? { mic?.level }

    var currentTitle: String? {
        queue.first.flatMap { MeetingInfo.load(from: $0)?.title }
    }

    func loadModel() async {
        status = "Downloading speech model (first launch only)…"
        Log.info("Loading speech model")
        do {
            try await transcriber.prepare()
            modelReady = true
            if !isRecording { status = "" }
            Log.info("Speech model ready")
        } catch {
            status = "Speech model failed to load: \(error.localizedDescription)"
            Log.info("Speech model failed: \(error)")
        }
    }

    // MARK: - Recording

    /// Asks for the title and what to capture, then starts recording. Does nothing when the dialog is cancelled.
    func newRecording() {
        guard phase == .idle else { return }
        closePopover()
        NewRecordingDialog.show { [weak self] choice in
            guard let self, phase == .idle else { return }
            Task { await self.startRecording(choice) }
        }
    }

    /// The global shortcut: opens the new-recording pop-up, or stops the running recording.
    func startOrStopFromShortcut() {
        Log.info("Shortcut pressed (phase \(phase))")
        if isRecording { stopRecording() } else { newRecording() }
    }

    func startRecording(_ choice: NewRecordingDialog.Choice) async {
        Log.info("Start tapped (phase \(phase))")
        guard phase == .idle else { return }
        status = "Starting recording…"
        do {
            if choice.microphone {
                try await MicRecorder.requestPermission()
                Log.info("Microphone permission OK")
            }

            let startedAt = Date()
            let folder = uniqueFolder(named: folderName(for: startedAt))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            let assistant = choice.liveAssist
                ? MeetingAssistant(title: choice.title.isEmpty ? "Meeting" : choice.title, language: language,
                                   folder: folder, notesFolder: choice.notesFolder,
                                   micIsRoom: !choice.systemAudio || choice.roomSpeakers)
                : nil

            var system: SystemAudioRecorder?
            if choice.systemAudio {
                system = SystemAudioRecorder()
                system?.liveSink = assistant?.othersDetector.sink
                try system?.start(writingTo: folder.appendingPathComponent("others.m4a"))
                Log.info("System audio capture started")
            }
            var mic: MicRecorder?
            if choice.microphone {
                mic = MicRecorder()
                mic?.liveSink = assistant?.meDetector.sink
                do {
                    try mic?.start(writingTo: folder.appendingPathComponent("me.m4a"))
                } catch {
                    system?.stop()
                    throw error
                }
                Log.info("Microphone capture started")
            }

            self.system = system
            self.mic = mic
            meetingFolder = folder
            recordingTitle = choice.title
            recordingRoomSpeakers = choice.roomSpeakers
            if let assistant { startLiveAssist(assistant) }
            phase = .recording(since: startedAt)
            status = ""
        } catch {
            status = error.localizedDescription
            Log.info("Start failed: \(error)")
        }
    }

    /// Stops capturing and queues the meeting for transcription, so a new recording can start right away.
    func stopRecording() {
        guard case .recording(let startedAt) = phase, var folder = meetingFolder else { return }
        mic?.stop()
        system?.stop()
        let missedSystemAudio = system.map { !$0.heardAudio } ?? false
        mic = nil
        system = nil
        meetingFolder = nil
        stopLiveAssist()
        phase = .idle

        let title = recordingTitle.isEmpty ? "Meeting" : recordingTitle
        recordingTitle = ""
        if title != "Meeting" {
            let renamed = uniqueFolder(named: "\(folder.lastPathComponent) \(sanitizedFileName(title))")
            if (try? FileManager.default.moveItem(at: folder, to: renamed)) != nil { folder = renamed }
        }

        let info = MeetingInfo(title: title, startedAt: startedAt, duration: Date().timeIntervalSince(startedAt),
                               language: language, roomSpeakers: recordingRoomSpeakers)
        do {
            try info.save(to: folder)
        } catch {
            status = "Could not save meeting details: \(error.localizedDescription)"
            return
        }
        status = !missedSystemAudio ? ""
            : "No meeting audio was captured. If you just allowed system audio recording, record again. Otherwise allow Recorder under System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only."
        queue.append(folder)
        startWorkerIfNeeded()
    }

    // MARK: - Live assist

    private func startLiveAssist(_ assistant: MeetingAssistant) {
        self.assistant = assistant
        assistantPanel = AssistantPanel(assistant: assistant)
        // The live model and the queue would compete for the same chips; finished meetings can wait.
        pausedBeforeLiveAssist = isPaused
        if !isPaused { togglePause() }
        Log.info("Live assist started")
    }

    private func stopLiveAssist() {
        guard let assistant else { return }
        assistant.stop()
        assistantPanel?.close()
        assistantPanel = nil
        self.assistant = nil
        if isPaused && !pausedBeforeLiveAssist { togglePause() }
        Log.info("Live assist stopped")
    }

    /// The ⌃⌥⌘H shortcut.
    func helpNow() {
        assistantPanel?.show()
        assistant?.helpNow()
    }

    func saveAPIKey(_ key: String) {
        APIKeyStore.save(key.trimmingCharacters(in: .whitespacesAndNewlines))
        hasAPIKey = APIKeyStore.load() != nil
    }

    // MARK: - Transcription queue

    func togglePause() {
        isPaused.toggle()
        let paused = isPaused
        Task { await pauseGate.setPaused(paused) }
        Log.info(paused ? "Transcription paused" : "Transcription resumed")
    }

    private func startWorkerIfNeeded() {
        guard worker == nil, modelReady, !queue.isEmpty else { return }
        worker = Task { await runQueue() }
    }

    private func runQueue() async {
        while let folder = queue.first {
            transcriptionProgress = 0
            transcriptionStatus = "Starting…"
            do {
                guard let info = MeetingInfo.load(from: folder) else {
                    throw RecorderError.audio("meeting.json is missing")
                }
                Log.info("Transcribing \(folder.lastPathComponent)")
                lastTranscript = try await transcriber.transcribeMeeting(in: folder, info: info, gate: pauseGate) {
                    [weak self] message, progress in
                    Task { @MainActor in
                        self?.transcriptionStatus = message
                        self?.transcriptionProgress = progress
                    }
                }
                Log.info("Transcribed \(folder.lastPathComponent)")
                if status.isEmpty || status.hasPrefix("Transcript") {
                    status = "Transcript saved: \(info.title)"
                }
            } catch {
                // It stays pending on disk and is retried on the next launch.
                status = "Transcription failed for \(folder.lastPathComponent): \(error.localizedDescription)"
                Log.info("Transcription failed: \(error)")
            }
            queue.removeFirst()
        }
        transcriptionStatus = ""
        worker = nil
    }

    // MARK: - Files

    func openLastTranscript() {
        if let lastTranscript { NSWorkspace.shared.open(lastTranscript) }
    }

    func openMeetingsFolder() {
        try? FileManager.default.createDirectory(at: Self.meetingsFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Self.meetingsFolder)
    }

    private func folderName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return formatter.string(from: date)
    }

    /// Back-to-back recordings can start in the same minute; never reuse a folder.
    private func uniqueFolder(named name: String) -> URL {
        var candidate = Self.meetingsFolder.appendingPathComponent(name, isDirectory: true)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = Self.meetingsFolder.appendingPathComponent("\(name) (\(number))", isDirectory: true)
            number += 1
        }
        return candidate
    }
}

func sanitizedFileName(_ name: String) -> String {
    name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
}
