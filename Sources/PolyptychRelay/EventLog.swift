import Foundation
import QuartzCore

/// Line-oriented relay log. Writes immediately so a crash or forced quit still
/// leaves the timing/focus/cursor history on disk.
final class EventLog: @unchecked Sendable {
    let outDir: URL
    private let lock = NSLock()
    private var logHandle: FileHandle?
    private var logLines: [String] = []

    init(outDir: String) {
        self.outDir = URL(fileURLWithPath: outDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: self.outDir, withIntermediateDirectories: true)
        let url = self.outDir.appendingPathComponent("relay.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        logHandle = try? FileHandle(forWritingTo: url)
    }

    func log(_ message: String) {
        let line = String(format: "%.6f %@", CACurrentMediaTime(), message)
        lock.lock()
        logLines.append(line)
        if let data = (line + "\n").data(using: .utf8) {
            try? logHandle?.write(contentsOf: data)
        }
        lock.unlock()
        fputs("[polyptych-relay] \(line)\n", stderr)
    }

    func flush() {
        lock.lock()
        let lines = logLines
        try? logHandle?.close()
        logHandle = nil
        lock.unlock()
        let logText = lines.joined(separator: "\n") + "\n"
        try? logText.write(to: outDir.appendingPathComponent("relay.log"), atomically: true, encoding: .utf8)
    }
}
