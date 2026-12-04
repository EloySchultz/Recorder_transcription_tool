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
    func transcribe(_ audio: [Float], language: TranscriptLanguage) async -> String {
        let previous = tail
        let job = Task { () -> String in
            await previous?.value
            return await self.run(audio, language: language)
        }
        tail = Task { _ = await job.value }
        return await job.value
    }

    private func run(_ audio: [Float], language: TranscriptLanguage) async -> String {
        do {
            try await prepare()
            guard let whisper else { return "" }
            let options = DecodingOptions(task: .transcribe,
                                          language: language == .auto ? nil : language.rawValue,
                                          detectLanguage: language == .auto,
                                          skipSpecialTokens: true)
            let results = try await whisper.transcribe(audioArray: audio, decodeOptions: options)
            let duration = Float(audio.count) / Float(WhisperKit.sampleRate)
            return results.flatMap(\.segments)
                .filter { Transcriber.isSpeech($0, audioDuration: duration) }
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: " ")
        } catch {
            Log.info("Live transcription failed: \(error)")
            return ""
        }
    }
}
