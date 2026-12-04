import Accelerate
import AVFoundation
import CoreAudio
import Foundation

/// Records everything the Mac plays (the other meeting participants) using a
/// Core Audio process tap (macOS 14.4+). Needs NSAudioCaptureUsageDescription.
final class SystemAudioRecorder {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var file: AVAudioFile?
    private let queue = DispatchQueue(label: "Recorder.SystemAudio", qos: .userInitiated)
    /// Without the System Audio Recording permission macOS delivers silence instead of an error.
    private(set) var heardAudio = false
    let level = AudioLevel()
    /// Also gets the samples as they are recorded (for live assist). Set before start().
    var liveSink: SampleSink?

    func start(writingTo url: URL) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = "Recorder system audio"

        try check(AudioHardwareCreateProcessTap(description, &tapID), "create process tap")

        var streamDescription = AudioStreamBasicDescription()
        try getProperty(tapID, kAudioTapPropertyFormat, &streamDescription)
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw RecorderError.audio("Unsupported system audio format")
        }

        let outputUID = try defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Recorder Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "create aggregate device")

        let file = try AVAudioFile(forWriting: url, settings: aacSettings(for: format),
                                   commonFormat: .pcmFormatFloat32, interleaved: format.isInterleaved)
        self.file = file
        let liveSink = self.liveSink

        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) { [weak self] _, inputData, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inputData, deallocator: nil) else { return }
            if let self, !self.heardAudio, let samples = buffer.floatChannelData?[0] {
                self.heardAudio = (0..<Int(buffer.frameLength)).contains { samples[$0] != 0 }
            }
            if let samples = buffer.floatChannelData?[0] {
                self?.level.record(samples, stride: buffer.stride, count: Int(buffer.frameLength))
                liveSink?(samples, buffer.stride, Int(buffer.frameLength), format.sampleRate)
            }
            try? file.write(from: buffer)
        }, "create IO proc")
        try check(AudioDeviceStart(aggregateID, ioProcID), "start capture")
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            if let ioProcID { AudioDeviceDestroyIOProcID(aggregateID, ioProcID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        // Wait for any in-flight IO callback before closing the file.
        queue.sync {}
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        file = nil
    }

    private func defaultOutputDeviceUID() throws -> String {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        try getProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, &deviceID)
        // Core Audio hands back a +1 retained CFString.
        var uid: Unmanaged<CFString>?
        try getProperty(deviceID, kAudioDevicePropertyDeviceUID, &uid)
        guard let uid else { throw RecorderError.audio("Could not read the output device.") }
        return uid.takeRetainedValue() as String
    }

    private func getProperty<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) throws {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value), "read property \(selector)")
    }

    private func check(_ status: OSStatus, _ action: String) throws {
        guard status == noErr else {
            throw RecorderError.audio("Could not \(action) (OSStatus \(status)). Check System Settings → Privacy & Security → Screen & System Audio Recording.")
        }
    }
}

func aacSettings(for format: AVAudioFormat) -> [String: Any] {
    [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: format.sampleRate,
        AVNumberOfChannelsKey: min(format.channelCount, 2),
        AVEncoderBitRateKey: 96_000,
    ]
}

/// How loud a recording source is right now, for the level meters. Written from the audio thread,
/// read by the UI. Peaks show at once and then fall back slowly, so short sounds stay visible.
final class AudioLevel: @unchecked Sendable {
    private static let fallPerSecond = 0.8
    private let lock = NSLock()
    private var level = 0.0
    private var updated = 0.0

    func record(_ samples: UnsafePointer<Float>, stride: Int, count: Int) {
        guard count > 0 else { return }
        var peak: Float = 0
        vDSP_maxmgv(samples, stride, &peak, vDSP_Length(count))
        // -60 dB (or silence) to 0 dB, as 0 to 1.
        let new = peak > 0 ? min(1, max(0, (20 * Double(log10(peak)) + 60) / 60)) : 0
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            level = max(new, decayed(at: now))
            updated = now
        }
    }

    /// 0 (silent, -60 dB or less) to 1 (full scale).
    var current: Double {
        lock.withLock { decayed(at: ProcessInfo.processInfo.systemUptime) }
    }

    private func decayed(at now: Double) -> Double {
        max(0, level - (now - updated) * Self.fallPerSecond)
    }
}

enum RecorderError: LocalizedError {
    case audio(String)
    case permission(String)

    var errorDescription: String? {
        switch self {
        case .audio(let message), .permission(let message): message
        }
    }
}
