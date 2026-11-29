import Foundation
import SpeakerKit
import WhisperKit

enum TranscriptLanguage: String, CaseIterable, Identifiable, Codable {
    case auto, nl, en

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: "Auto-detect"
        case .nl: "Dutch"
        case .en: "English"
        }
    }
}

struct Utterance {
    let speaker: String
    let start: Float
    let end: Float
    var text: String
}

/// Reports a status message and overall progress (0…1) of one meeting.
typealias TranscriptionProgress = @Sendable (String, Double) -> Void

/// Runs Whisper on-device via WhisperKit. The model downloads once (~630 MB).
actor Transcriber {
    static let modelName = "openai_whisper-large-v3-v20240930_turbo_632MB"
    static let modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Recorder/Models", isDirectory: true)

    private var whisper: WhisperKit?
    private var speakerKit: SpeakerKit?

    func prepare() async throws {
        guard whisper == nil else { return }
        let config = WhisperKitConfig(model: Self.modelName,
                                      downloadBase: Self.modelDirectory,
                                      verbose: false,
                                      logLevel: .error,
                                      prewarm: true,
                                      load: true,
                                      download: true)
        whisper = try await WhisperKit(config)
    }

    /// Transcribes me.m4a and others.m4a in a meeting folder, writes the Markdown transcript next to them
    /// and records it in meeting.json. Waits at `gate` between ~30 s pieces of audio while paused.
    func transcribeMeeting(in folder: URL, info: MeetingInfo, gate: PauseGate,
                           progress: TranscriptionProgress) async throws -> URL {
        // With people in the room, the mic track holds several voices: label them "Room N" and the
        // call's participants "Remote N" so the two groups can't be mixed up.
        let room = info.roomSpeakers ?? false
        // A track is missing when the recording was made without the microphone or without system audio.
        let meURL = folder.appendingPathComponent("me.m4a")
        let othersURL = folder.appendingPathComponent("others.m4a")
        let hasMe = FileManager.default.fileExists(atPath: meURL.path)
        let hasOthers = FileManager.default.fileExists(atPath: othersURL.path)
        let split = hasMe && hasOthers ? 0.45 : hasMe ? 0.9 : 0

        // Both tracks are transcribed before labelling, so the call's echo on the mic can be removed first.
        let meAudio = hasMe ? try AudioProcessor.loadAudioAsFloatArray(fromPath: meURL.path) : []
        var meSegments = try await speechSegments(meAudio, language: info.language, gate: gate) {
            progress("Transcribing your microphone…", $0 * split)
        }
        let othersAudio = hasOthers ? try AudioProcessor.loadAudioAsFloatArray(fromPath: othersURL.path) : []
        let othersSegments = try await speechSegments(othersAudio, language: info.language, gate: gate) {
            progress("Transcribing the other participants…", split + $0 * (0.9 - split))
        }
        let before = meSegments.reduce(0) { $0 + ($1.words?.count ?? 0) }
        meSegments = EchoFilter.removingEcho(from: meSegments, call: othersSegments)
        let after = meSegments.reduce(0) { $0 + ($1.words?.count ?? 0) }
        Log.info("Echo filter removed \(before - after) of \(before) microphone words")

        await gate.waitWhilePaused()
        progress("Telling the speakers apart…", 0.9)
        let me = room
            ? await labelSpeakers(meSegments, audio: meAudio, labelPrefix: "Room", fallbackSpeaker: "Me")
            : utterances(meSegments, speaker: "Me")
        let others = await labelSpeakers(othersSegments, audio: othersAudio,
                                         labelPrefix: room ? "Remote" : "Speaker", fallbackSpeaker: "Others")

        let markdown = TranscriptWriter.markdown(title: info.title, startedAt: info.startedAt, duration: info.duration,
                                                 utterances: TranscriptWriter.merge([me, others]))
        let transcriptURL = folder.appendingPathComponent("\(sanitizedFileName(info.title)).md")
        try markdown.write(to: transcriptURL, atomically: true, encoding: .utf8)

        var finished = info
        finished.transcript = transcriptURL.lastPathComponent
        try finished.save(to: folder)
        progress("Transcript saved.", 1)
        return transcriptURL
    }

    /// Labels every line with the same speaker.
    private func utterances(_ segments: [TranscriptionSegment], speaker: String) -> [Utterance] {
        // Segment timestamps snap to the window start when a track begins with silence,
        // which breaks interleaving the two tracks; word timings are aligned to the audio.
        segments
            .map { Utterance(speaker: speaker,
                             start: $0.words?.first?.start ?? $0.start,
                             end: $0.words?.last?.end ?? $0.end,
                             text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.text.isEmpty }
    }

    /// For a track with several people on it: labels each word with "<labelPrefix> N".
    /// Falls back to a single `fallbackSpeaker` label if diarization fails.
    private func labelSpeakers(_ segments: [TranscriptionSegment], audio: [Float], labelPrefix: String,
                               fallbackSpeaker: String) async -> [Utterance] {
        guard !segments.isEmpty else { return [] }
        guard let turns = await diarize(audio), !turns.isEmpty else {
            return utterances(segments, speaker: fallbackSpeaker)
        }
        return SpeakerAssigner.utterances(from: segments, turns: turns, labelPrefix: labelPrefix)
    }

    /// Splits the audio at silences into ≤30 s pieces (as WhisperKit's own VAD chunking does) and
    /// transcribes them one by one, so a pause takes effect within one piece.
    private func speechSegments(_ audio: [Float], language: TranscriptLanguage, gate: PauseGate,
                                progress: @Sendable (Double) -> Void) async throws -> [TranscriptionSegment] {
        guard !audio.isEmpty else { return [] }
        try await prepare()
        guard let whisper else { return [] }

        let options = DecodingOptions(
            task: .transcribe,
            language: language == .auto ? nil : language.rawValue,
            detectLanguage: language == .auto,
            skipSpecialTokens: true,
            wordTimestamps: true
        )
        let chunks = try await VADAudioChunker().chunkAll(audioArray: audio, maxChunkLength: 30 * WhisperKit.sampleRate,
                                                          decodeOptions: options)
        var segments: [TranscriptionSegment] = []
        for (index, chunk) in chunks.enumerated() {
            await gate.waitWhilePaused()
            try Task.checkCancellation()
            let results: [TranscriptionResult] = try await whisper.transcribe(audioArray: chunk.audioSamples,
                                                                              decodeOptions: options)
            let chunkDuration = Float(chunk.audioSamples.count) / Float(WhisperKit.sampleRate)
            let offset = Float(chunk.seekOffsetIndex) / Float(WhisperKit.sampleRate)
            segments += results.flatMap(\.segments)
                .filter { Self.isSpeech($0, audioDuration: chunkDuration) }
                .map { TranscriptionUtilities.updateSegmentTimings(segment: $0, seekTime: offset) }
            progress(Double(index + 1) / Double(chunks.count))
        }
        return segments
    }

    /// Runs pyannote (via SpeakerKit, ~11 MB of models downloaded on first use).
    private func diarize(_ audio: [Float]) async -> [SpeakerTurn]? {
        do {
            if speakerKit == nil {
                speakerKit = try await SpeakerKit(PyannoteConfig(downloadBase: Self.modelDirectory.path,
                                                                 download: true, load: true,
                                                                 verbose: false, logLevel: .error))
            }
            guard let speakerKit else { return nil }
            let result = try await speakerKit.diarize(audioArray: audio)
            Log.info("Diarization found \(result.speakerCount) speaker(s)")
            return result.segments.compactMap { segment in
                segment.speaker.speakerId.map { SpeakerTurn(speaker: $0, start: segment.startTime, end: segment.endTime) }
            }
        } catch {
            Log.info("Diarization failed: \(error)")
            return nil
        }
    }

    /// Whisper invents text during silence (e.g. "Ondertiteling door..."), which happens
    /// a lot on the mic track while others talk. Drop low-confidence and known-junk segments.
    private static func isSpeech(_ segment: TranscriptionSegment, audioDuration: Float) -> Bool {
        if segment.noSpeechProb > 0.6 && segment.avgLogprob < -0.7 { return false }
        if segment.compressionRatio > 2.4 { return false }
        if segment.start >= audioDuration { return false }
        // Invented text gets stretched over the silence: real speech runs ~0.2–0.5 s per word.
        if let words = segment.words, !words.isEmpty,
           (segment.end - segment.start) / Float(words.count) > 1.0 { return false }
        let text = segment.text.lowercased()
        guard text.contains(where: \.isLetter) else { return false }
        return !hallucinations.contains { text.contains($0) }
    }

    private static let hallucinations = [
        "ondertiteling", "ondertiteld door", "tv gelderland", "bedankt voor het kijken",
        "thanks for watching", "thank you for watching", "subtitles by", "amara.org",
    ]
}
