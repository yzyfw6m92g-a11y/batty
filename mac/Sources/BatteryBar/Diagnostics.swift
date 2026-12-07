import Foundation

/// A small log Batron keeps for itself at ~/Library/Logs/Batron/Batron.log: things that shouldn't
/// happen and what was done about them (an impossible reading thrown away, the desktop widget
/// repaired). macOS's own log is too busy to rely on: it drops messages.
enum Diagnostics {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Batron/Batron.log")

    private static let queue = DispatchQueue(label: "batron.diagnostics", qos: .utility)
    /// When the file passes this size, only the newest part is kept.
    private static let maxBytes = 200_000

    static func log(_ message: String) {
        NSLog("Batron: %@", message)
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        queue.async {
            let manager = FileManager.default
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let existing = try? Data(contentsOf: url), existing.count > maxBytes {
                let kept = existing.suffix(maxBytes / 2)
                let fromLine = kept.firstIndex(of: 0x0A).map { kept.index(after: $0) } ?? kept.startIndex
                try? Data(kept[fromLine...]).write(to: url)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
