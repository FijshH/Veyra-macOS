// SPDX-License-Identifier: GPL-3.0-only
// Optional low-overhead CSV frame trace helper (requested in issue #3).
// Disabled unless `VEYRA_FRAME_LOG=/path/to/file.csv` is set in the environment.

import Foundation

public final class FrameTraceLogger: @unchecked Sendable {
    public static let shared = FrameTraceLogger()

    public let isEnabled: Bool
    private let queue: DispatchQueue?
    private var fileHandle: FileHandle?
    private var buffer: [String] = []
    private let flushThreshold = 64

    public init(path: String? = ProcessInfo.processInfo.environment["VEYRA_FRAME_LOG"]) {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            self.isEnabled = false
            self.queue = nil
            return
        }
        let url = URL(fileURLWithPath: trimmed)
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            self.isEnabled = false
            self.queue = nil
            return
        }
        self.fileHandle = handle
        self.queue = DispatchQueue(label: "com.veyra.trace", qos: .utility)
        self.isEnabled = true
        let header = "event,host_ms,pts_ms,seq,interp,interval_ms,fg_e2e_ms,fg_proc_ms,refresh_ms,note\n"
        if let data = header.data(using: .utf8) {
            try? handle.write(contentsOf: data)
        }
        NSLog("[Veyra] CSV frame trace enabled -> %@", url.path)
    }

    public func log(
        event: String,
        hostTime: Double,
        ptsSec: Double = 0,
        seq: UInt64 = 0,
        isInterpolated: Bool = false,
        intervalMs: Double = 0,
        fgEndToEndMs: Double = 0,
        fgProcessMs: Double = 0,
        refreshMs: Double = 0,
        note: String = ""
    ) {
        guard isEnabled, let queue else { return }
        let safeNote = note.replacingOccurrences(of: ",", with: ";").replacingOccurrences(of: "\n", with: " ")
        let line = String(
            format: "%@,%.3f,%.3f,%llu,%d,%.3f,%.3f,%.3f,%.3f,%@\n",
            event,
            hostTime * 1000.0,
            ptsSec * 1000.0,
            seq,
            isInterpolated ? 1 : 0,
            intervalMs,
            fgEndToEndMs,
            fgProcessMs,
            refreshMs,
            safeNote
        )
        queue.async { [weak self] in
            guard let self else { return }
            self.buffer.append(line)
            if self.buffer.count >= self.flushThreshold {
                self.flushLocked()
            }
        }
    }

    public func flush() {
        guard isEnabled, let queue else { return }
        queue.sync {
            self.flushLocked()
        }
    }

    private func flushLocked() {
        guard !buffer.isEmpty, let handle = fileHandle else { return }
        let joined = buffer.joined()
        buffer.removeAll(keepingCapacity: true)
        if let data = joined.data(using: .utf8) {
            try? handle.write(contentsOf: data)
        }
    }

    deinit {
        if let queue {
            queue.sync {
                flushLocked()
                try? fileHandle?.close()
                fileHandle = nil
            }
        }
    }
}
