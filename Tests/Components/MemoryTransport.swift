import Foundation

/// Serves fixed bytes from memory. `cutAfter` ends the first response early with an error, as a dropped connection does.
/// `ignoreRange` answers every request with the whole file, as a server without range support does. `stall` pauses after
/// each chunk so a test can cancel mid-download.
final class MemoryTransport: PackTransport, @unchecked Sendable {
    struct Dropped: Error {}
    private let lock = NSLock()
    private let bodies: [URL: Data]
    private var cutAfter: Int?
    private let ignoreRange: Bool
    private let stall: Bool
    private var opened: [Int64] = []
    /// The offset of every request, in order. Empty means nothing was downloaded.
    var offsets: [Int64] { lock.lock(); defer { lock.unlock() }; return opened }

    init(_ bodies: [URL: Data], cutAfter: Int? = nil, ignoreRange: Bool = false, stall: Bool = false) {
        self.bodies = bodies; self.cutAfter = cutAfter; self.ignoreRange = ignoreRange; self.stall = stall
    }

    func open(_ url: URL, from offset: Int64) async throws -> (honoured: Bool, body: AsyncThrowingStream<Data, Error>) {
        lock.lock()
        opened.append(offset)
        let whole = bodies[url] ?? Data()
        let start = ignoreRange ? 0 : Int(offset)
        let cut = cutAfter; cutAfter = nil
        lock.unlock()
        let rest = whole.subdata(in: start..<whole.count)
        let pause = stall
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let producer = Task {
                var sent = 0
                while sent < rest.count {
                    if let cut, sent >= cut { continuation.finish(throwing: Dropped()); return }
                    let size = min(700, rest.count - sent)
                    continuation.yield(rest.subdata(in: sent..<sent + size))
                    sent += size
                    if pause { try? await Task.sleep(for: .seconds(30)) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
        return (offset == 0 || !ignoreRange, stream)
    }
}
