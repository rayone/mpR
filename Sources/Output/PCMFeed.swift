import Foundation
import Network
import Synchronization

/// Lock-free single-producer / single-consumer byte ring that decouples audio tap callbacks
/// from `NWConnection.send` so the audio thread never takes a mutex or allocates network state.
final class PCMFeed: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mpr.pcmfeed")
    private let stateLock = NSLock()
    private var connection: NWConnection?
    private var generation: UInt64 = 0
    private let isReady = Atomic<Bool>(false)
    private let dropped = Atomic<Int>(0)
    private let drainScheduled = Atomic<Bool>(false)
    private var inFlight = 0
    private let maxBacklog = 1_152_000

    private let ring: UnsafeMutablePointer<UInt8>
    private let capacity = 1_152_000
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)

    var droppedBytes: Int { dropped.load(ordering: .relaxed) }

    init() {
        ring = .allocate(capacity: capacity)
        ring.initialize(repeating: 0, count: capacity)
    }

    deinit {
        ring.deallocate()
    }

    func connect(port: Int) {
        guard let value = UInt16(exactly: port), let endpointPort = NWEndpoint.Port(rawValue: value) else { return }
        stop()
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        stateLock.lock()
        let gen = generation
        let conn = NWConnection(host: "127.0.0.1", port: endpointPort, using: params)
        connection = conn
        stateLock.unlock()
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.stateLock.lock()
            let current = self.generation == gen
            self.stateLock.unlock()
            guard current else { return }
            switch state {
            case .ready:
                self.isReady.store(true, ordering: .releasing)
                self.scheduleDrain()
            case .failed, .cancelled:
                self.isReady.store(false, ordering: .releasing)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    /// Producer (tap/render thread): lock-free bounded write into SPSC byte ring.
    func write(_ data: Data) {
        guard isReady.load(ordering: .acquiring), !data.isEmpty else {
            dropped.add(data.count, ordering: .relaxed)
            return
        }
        let rd = readIndex.load(ordering: .acquiring)
        let wr = writeIndex.load(ordering: .relaxed)
        let avail = wr - rd
        guard avail + data.count <= capacity else {
            dropped.add(data.count, ordering: .relaxed)
            return
        }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var done = 0
            while done < data.count {
                let off = (wr + done) % capacity
                let n = min(data.count - done, capacity - off)
                (ring + off).update(from: base + done, count: n)
                done += n
            }
        }
        writeIndex.store(wr + data.count, ordering: .releasing)
        scheduleDrain()
    }

    func stop() {
        isReady.store(false, ordering: .releasing)
        stateLock.lock()
        generation &+= 1
        let old = connection
        connection = nil
        inFlight = 0
        stateLock.unlock()
        readIndex.store(writeIndex.load(ordering: .acquiring), ordering: .releasing)
        old?.cancel()
    }

    private func scheduleDrain() {
        if drainScheduled.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged {
            queue.async { [weak self] in self?.drainOnQueue() }
        }
    }

    private func drainOnQueue() {
        drainScheduled.store(false, ordering: .releasing)
        while isReady.load(ordering: .acquiring) {
            stateLock.lock()
            let conn = connection
            let gen = generation
            let room = maxBacklog - inFlight
            stateLock.unlock()
            guard let conn, room > 0 else { return }

            let rd = readIndex.load(ordering: .relaxed)
            let wr = writeIndex.load(ordering: .acquiring)
            let available = wr - rd
            guard available > 0 else { return }

            let take = min(available, min(room, 65_536))
            var chunk = Data(count: take)
            chunk.withUnsafeMutableBytes { raw in
                guard let dst = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var copied = 0
                while copied < take {
                    let off = (rd + copied) % capacity
                    let n = min(take - copied, capacity - off)
                    (dst + copied).update(from: ring + off, count: n)
                    copied += n
                }
            }
            readIndex.store(rd + take, ordering: .releasing)

            stateLock.lock()
            guard generation == gen else { stateLock.unlock(); return }
            inFlight += take
            stateLock.unlock()

            conn.send(content: chunk, completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                self.stateLock.lock()
                if self.generation == gen { self.inFlight = max(0, self.inFlight - take) }
                self.stateLock.unlock()
                self.scheduleDrain()
            })
        }
    }
}
