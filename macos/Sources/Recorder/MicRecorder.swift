import AVFoundation
import Foundation

/// Records the default microphone (you) to an AAC file.
final class MicRecorder {
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    let level = AudioLevel()
    /// Also gets the samples as they are recorded (for live assist). Set before start().
    var liveSink: SampleSink?

    static func requestPermission() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
        default:
            break
        }
        throw RecorderError.permission("Microphone access is off. Turn it on in System Settings → Privacy & Security → Microphone.")
    }

    func start(writingTo url: URL) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw RecorderError.audio("No microphone input available.")
        }
        // Mono is enough for speech and keeps the file small.
        let settings = aacSettings(for: AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1)!)
        let file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        self.file = file

        let monoFormat = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1)!
        let level = self.level
        let liveSink = self.liveSink
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
                  let source = buffer.floatChannelData, let target = mono.floatChannelData else { return }
            mono.frameLength = buffer.frameLength
            // Use the first channel; multi-channel interfaces otherwise come out loud or phased.
            target[0].update(from: source[0], count: Int(buffer.frameLength))
            level.record(source[0], stride: 1, count: Int(buffer.frameLength))
            liveSink?(source[0], 1, Int(buffer.frameLength), format.sampleRate)
            try? file.write(from: mono)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil
    }
}
