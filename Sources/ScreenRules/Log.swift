import Foundation

enum SRLog {
    private static let maxBytes = 512 * 1024
    private static var writeCount = 0

    static let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScreenRules", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("debug.log")
    }()

    static func truncateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, size > maxBytes else { return }
        // 保留尾部最近约 128 KB，避免整份清空丢失刚发生的上下文
        if let data = try? Data(contentsOf: url), data.count > 128 * 1024 {
            let tail = data.suffix(128 * 1024)
            if let newline = tail.firstIndex(of: UInt8(ascii: "\n")) {
                try? tail.suffix(from: tail.index(after: newline)).write(to: url, options: .atomic)
                return
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    static func log(_ message: @autoclosure () -> String) {
        writeCount += 1
        if writeCount % 100 == 0 {
            truncateIfNeeded()
        }
        let msg = message()
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg)\n"
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
        NSLog("ScreenRules: %@", msg)
    }
}
