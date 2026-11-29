import Foundation

/// Appends timestamped lines to ~/Library/Logs/Recorder.log (viewable in Console.app).
enum Log {
    static let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Recorder.log")
    private static let queue = DispatchQueue(label: "Recorder.Log")

    static func info(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) [\(Thread.isMainThread ? "main" : "bg")] \(message)\n"
        queue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
