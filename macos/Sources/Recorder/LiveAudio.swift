import AVFoundation
import Foundation
import WhisperKit

/// Receives samples while they are recorded: the first channel, `stride` floats apart, at `sampleRate`.
/// Called on the recorder's audio queue, so it must return quickly.
typealias SampleSink = @Sendable (_ samples: UnsafePointer<Float>, _ stride: Int, _ count: Int, _ sampleRate: Double) -> Void

/// Converts mono audio at any sample rate to Whisper's 16 kHz, one buffer at a time.
final class Resampler {
    private let input: AVAudioFormat
    private let output = AVAudioFormat(standardFormatWithSampleRate: Double(WhisperKit.sampleRate), channels: 1)!
    private let converter: AVAudioConverter

    init?(sampleRate: Double) {
        guard let input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.input = input
        self.converter = converter
    }

    func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty,
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }

        let capacity = AVAudioFrameCount(Double(samples.count) * output.sampleRate / input.sampleRate) + 64
        guard let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        // .noDataNow (not .endOfStream) keeps the converter's filter state for the next buffer.
        converter.convert(to: target, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return source
        }
        guard error == nil, let data = target.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(target.frameLength)))
    }
}

/// One stretch of speech from one source, cut where the speaker paused.
struct SpeechTurn: Sendable {
    let audio: [Float]
    /// The few seconds before the turn: short replies ("Prima", "Nee") are much easier to hear in context.
    let context: [Float]
    /// Uptime (ProcessInfo.systemUptime) of the last speech in the turn.
    let speechEndedAt: TimeInterval
    /// False when the turn was cut because it got too long: the speaker is still talking.
    let speakerPaused: Bool

    var duration: TimeInterval { Double(audio.count) / Double(WhisperKit.sampleRate) }
}

/// Splits one live source into turns by loudness: a turn ends after `pauseLength` of quiet.
/// Short pauses are what make live help fast; Whisper does the real speech/no-speech judgement.
final class TurnDetector: @unchecked Sendable {
    static let frameLength = WhisperKit.sampleRate * 30 / 1000  // 30 ms
    static let pauseLength = 0.7
    static let maxTurnLength = 25.0  // Whisper reads 30 s at a time
    static let minSpeech = 0.4
    static let contextLength = 6.0

    private let queue: DispatchQueue
    private let onTurn: @Sendable (SpeechTurn) -> Void
    private var resampler: Resampler?
    private var resamplerRate = 0.0
    private var pending: [Float] = []
    private var preRoll: [Float] = []
    /// The last few seconds of everything, for the next turn's context.
    private var history: [Float] = []
    private var context: [Float] = []
    private var turn: [Float] = []
    private var inTurn = false
    private var loudFrames = 0
    private var speechFrames = 0
    private var quietFrames = 0
    private var noiseFloor: Float = 0.0003
    /// Last sample of the previous frame, for the high-pass filter.
    private var lastSample: Float = 0

    init(label: String, onTurn: @escaping @Sendable (SpeechTurn) -> Void) {
        queue = DispatchQueue(label: "Recorder.Turns.\(label)", qos: .userInitiated)
        self.onTurn = onTurn
    }

    var sink: SampleSink {
        { [weak self] samples, stride, count, sampleRate in
            var copy = [Float](repeating: 0, count: count)
            for index in 0..<count { copy[index] = samples[index * stride] }
            self?.queue.async { self?.consume(copy, sampleRate: sampleRate) }
        }
    }

    private func consume(_ samples: [Float], sampleRate: Double) {
        if resampler == nil || resamplerRate != sampleRate {
            resampler = Resampler(sampleRate: sampleRate)
            resamplerRate = sampleRate
        }
        guard let resampler else { return }
        pending += resampler.process(samples)
        while pending.count >= Self.frameLength {
            let frame = Array(pending.prefix(Self.frameLength))
            pending.removeFirst(Self.frameLength)
            process(frame)
        }
    }

    private func process(_ frame: [Float]) {
        // Loudness of the frame without its low tones: a fan, heating or traffic hums low and can be as loud as
        // a soft voice, but speech has much more in the higher frequencies (pre-emphasis, as speech
        // recognisers use).
        var energy: Float = 0
        for sample in frame {
            let high = sample - 0.97 * lastSample
            energy += high * high
            lastSample = sample
        }
        let rms = (energy / Float(frame.count)).squareRoot()
        // At least a soft voice across the room, and clearly above the background noise.
        let loud = rms > max(0.0002, noiseFloor * 4)
        // The floor drops to real quiet quickly but rises only over ~10 s, so the short dips between
        // words in continuous speech don't push it up until the speech itself counts as noise.
        noiseFloor = rms < noiseFloor ? noiseFloor * 0.8 + rms * 0.2 : noiseFloor + (rms - noiseFloor) * 0.003

        let framesPerSecond = Double(WhisperKit.sampleRate) / Double(Self.frameLength)
        history += frame
        let historyLength = Int(Self.contextLength * Double(WhisperKit.sampleRate)) + WhisperKit.sampleRate
        if history.count > historyLength { history.removeFirst(history.count - historyLength) }
        if !inTurn {
            preRoll += frame
            if preRoll.count > WhisperKit.sampleRate * 3 / 10 { preRoll.removeFirst(preRoll.count - WhisperKit.sampleRate * 3 / 10) }
            loudFrames = loud ? loudFrames + 1 : 0
            // Three loud frames in a row (90 ms) start a turn, so clicks and pops don't.
            if loudFrames >= 3 {
                inTurn = true
                turn = preRoll
                context = Array(history.dropLast(preRoll.count)
                    .suffix(Int(Self.contextLength * Double(WhisperKit.sampleRate))))
                speechFrames = loudFrames
                quietFrames = 0
            }
            return
        }

        turn += frame
        if loud {
            speechFrames += 1
            quietFrames = 0
        } else {
            quietFrames += 1
        }
        let now = ProcessInfo.processInfo.systemUptime
        if Double(quietFrames) / framesPerSecond >= Self.pauseLength {
            finish(paused: true, speechEndedAt: now - Double(quietFrames) / framesPerSecond, framesPerSecond: framesPerSecond)
        } else if Double(turn.count) / Double(WhisperKit.sampleRate) >= Self.maxTurnLength {
            finish(paused: false, speechEndedAt: now, framesPerSecond: framesPerSecond)
        }
    }

    /// Ends the turn in progress right away (someone asked for help mid-sentence) and returns once every
    /// turn so far has been handed to `onTurn`. The cut turn counts as not paused.
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.inTurn {
                    let framesPerSecond = Double(WhisperKit.sampleRate) / Double(Self.frameLength)
                    self.finish(paused: false, speechEndedAt: ProcessInfo.processInfo.systemUptime,
                                framesPerSecond: framesPerSecond)
                }
                continuation.resume()
            }
        }
    }

    private func finish(paused: Bool, speechEndedAt: TimeInterval, framesPerSecond: Double) {
        // Keep 0.2 s of the trailing quiet; Whisper cuts off the last word without it.
        let keep = max(0, quietFrames - Int(0.2 * framesPerSecond)) * Self.frameLength
        let audio = Array(turn.dropLast(min(keep, turn.count)))
        if Double(speechFrames) / framesPerSecond >= Self.minSpeech {
            onTurn(SpeechTurn(audio: audio, context: context, speechEndedAt: speechEndedAt, speakerPaused: paused))
        }
        inTurn = false
        turn = []
        context = []
        preRoll = []
        loudFrames = 0
        speechFrames = 0
        quietFrames = 0
    }
}
