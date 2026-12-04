import Foundation
import WhisperKit

/// Transcribes short turns during a meeting. It has its own copy of the model, so it never waits
/// for (or interferes with) the queue of finished meetings, and handles one turn at a time.
actor LiveTranscriber {
    private var whisper: WhisperKit?
    private var loading: Task<WhisperKit, Error>?
    private var tail: Task<Void, Never>?

    func prepare() async throws {
        if whisper != nil { return }
        if loading == nil {
            loading = Task {
                try await WhisperKit(WhisperKitConfig(model: Transcriber.modelName,
                                                      downloadBase: Transcriber.modelDirectory,
                                                      verbose: false, logLevel: .error,
                                                      prewarm: true, load: true, download: true))
            }
        }
        whisper = try await loading?.value
    }

    /// The text of one turn, or "" when Whisper heard no real speech. Turns are transcribed in arrival order.
    /// `context` is the audio just before the turn: Whisper hears it too, but only the turn's words are kept.
    func transcribe(_ audio: [Float], context: [Float] = [], language: TranscriptLanguage) async -> String {
        let previous = tail
        let job = Task { () -> String in
            await previous?.value
            let text = await self.run(audio, context: context, language: language)
            // Whisper sometimes times the words wrong and they all land in the context; then try the turn alone.
            guard text.isEmpty, !context.isEmpty else { return text }
            return await self.run(audio, context: [], language: language)
        }
        tail = Task { _ = await job.value }
        return await job.value
    }

    private func run(_ turn: [Float], context: [Float], language: TranscriptLanguage) async -> String {
        let audio = Self.normalized(context + turn, levelOf: turn)
        // Words that start before this point belong to the context (a little slack for word timing).
        let turnStart = Float(context.count) / Float(WhisperKit.sampleRate) - 0.15
        do {
            try await prepare()
            guard let whisper else { return "" }
            var results = try await whisper.transcribe(audioArray: audio, decodeOptions: options(language))
            // Meetings are in Dutch or English. On short or soft turns Whisper sometimes guesses another
            // language and then hears nonsense in it (Portuguese, Arabic…); those are Dutch that it misheard.
            if language == .auto, let detected = results.first?.language, !["nl", "en"].contains(detected) {
                Log.info("CMS heard \(detected), transcribing again as Dutch")
                results = try await whisper.transcribe(audioArray: audio, decodeOptions: options(.nl))
            } else if language == .auto, results.first?.language == "en", Self.confidence(results) < -0.5 {
                // Unsure English is often misheard Dutch: try Dutch too and keep whichever Whisper is surer of.
                let dutch = try await whisper.transcribe(audioArray: audio, decodeOptions: options(.nl))
                if Self.confidence(dutch) > Self.confidence(results) {
                    Log.info("CMS unsure English, Dutch fits better")
                    results = dutch
                }
            }
            let duration = Float(audio.count) / Float(WhisperKit.sampleRate)
            let segments = results.flatMap(\.segments)
            for segment in segments where !Transcriber.isSpeech(segment, audioDuration: duration) {
                Log.info(String(format: "CMS rejected \"%@\" (no speech %.2f, logprob %.2f, compression %.1f)",
                                segment.text, segment.noSpeechProb, segment.avgLogprob, segment.compressionRatio))
            }
            return segments
                .filter { Transcriber.isSpeech($0, audioDuration: duration) }
                .map { segment in
                    guard let words = segment.words else { return segment.start >= turnStart ? segment.text : "" }
                    return words.filter { $0.start >= turnStart }.map(\.word).joined()
                }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        } catch {
            Log.info("Live transcription failed: \(error)")
            return ""
        }
    }

    /// Average log probability of the recognised tokens: closer to 0 means Whisper is surer.
    private static func confidence(_ results: [TranscriptionResult]) -> Float {
        let segments = results.flatMap(\.segments)
        guard !segments.isEmpty else { return -.infinity }
        return segments.reduce(0) { $0 + $1.avgLogprob } / Float(segments.count)
    }

    /// Whisper takes very soft speech (someone across the room) for silence or mishears it, so raise the turn
    /// to a normal level: peak at 0.5, at most 30 times louder so pure noise isn't blown up.
    private static func normalized(_ audio: [Float], levelOf turn: [Float]) -> [Float] {
        let peak = turn.reduce(0) { max($0, abs($1)) }
        guard peak > 0 else { return audio }
        let gain = min(30, 0.5 / peak)
        return gain > 1 ? audio.map { min(1, max(-1, $0 * gain)) } : audio
    }

    private func options(_ language: TranscriptLanguage) -> DecodingOptions {
        DecodingOptions(task: .transcribe,
                        language: language == .auto ? nil : language.rawValue,
                        detectLanguage: language == .auto,
                        skipSpecialTokens: true,
                        wordTimestamps: true)
    }
}
