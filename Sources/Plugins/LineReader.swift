import Foundation

/// Reassembles newline-delimited output from a child process pipe.
///
/// A pipe delivers arbitrary chunks, so one line can arrive split across reads and several lines can arrive in one read.
/// Only whole lines are passed on; the unterminated tail is held until its newline arrives, or delivered when the writer
/// closes the pipe.
final class LineReader: @unchecked Sendable {
    // Touched only from the pipe's readabilityHandler, which FileHandle invokes serially.
    private var pending = Data()
    private var scanOffset = 0

    /// Splits off every complete line (without its newline) and keeps the rest.
    func lines(appending data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        let startScan = pending.count
        pending.append(data)
        var out: [String] = []
        var lineStart = pending.startIndex
        var cursor = pending.index(pending.startIndex, offsetBy: min(max(scanOffset, startScan), pending.count))
        while let newline = pending[cursor...].firstIndex(of: 0x0A) {
            if newline > lineStart {
                out.append(String(decoding: pending[lineStart..<newline], as: UTF8.self))
            }
            lineStart = pending.index(after: newline)
            cursor = lineStart
        }
        if lineStart > pending.startIndex {
            pending = Data(pending[lineStart...])
        }
        scanOffset = pending.count
        return out
    }

    /// The unterminated tail, if any. Called once the writer has closed the pipe.
    func remainder() -> [String] {
        defer { pending.removeAll(); scanOffset = 0 }
        return pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
    }

    /// Reads `pipe` until EOF and delivers its lines, in order, on the main queue. `onEnd` runs on the main queue after the
    /// last line, once the writer has closed the pipe.
    static func attach(to pipe: Pipe, onLines: @escaping @MainActor @Sendable ([String]) -> Void,
                       onEnd: (@MainActor @Sendable () -> Void)? = nil) {
        let reader = LineReader()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                // EOF. Detach, otherwise the handler keeps firing with empty reads.
                handle.readabilityHandler = nil
                let rest = reader.remainder()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if !rest.isEmpty { onLines(rest) }
                        onEnd?()
                    }
                }
                return
            }
            let lines = reader.lines(appending: data)
            guard !lines.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { onLines(lines) } }
        }
    }
}
