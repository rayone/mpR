import Foundation
import CryptoKit

/// An optional set of model files that mpR downloads on request instead of shipping them in the app. Each file is pinned by
/// size and SHA-256, so a truncated or swapped download is refused. The pins also exist in `worker/semantic.py`, which checks
/// them again before it loads a model; `Tests/Components` compares the two lists so they cannot drift apart.
struct ModelPack: Sendable {
    struct File: Sendable, Equatable {
        let name: String
        let url: URL
        let sha256: String
        let bytes: Int64
    }

    let id: String
    let directory: URL
    let files: [File]

    /// Files that are absent or the wrong size. Cheap on purpose (no hashing), because the Library status bar asks on every redraw;
    /// the installer hashes every download and the worker hashes again at load time.
    var missing: [File] {
        files.filter { file in
            let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file.name).path)
            return (attributes?[.size] as? NSNumber)?.int64Value != file.bytes
        }
    }

    var isInstalled: Bool { missing.isEmpty }
    var downloadBytes: Int64 { missing.reduce(0) { $0 + $1.bytes } }

    /// The DCLAP sound-similarity pack (research trial). `MPR_MODEL_PACK` overrides the folder, as in `worker/semantic.py`.
    /// Licences and pinned revisions are recorded in `THIRD_PARTY_NOTICES.md`.
    static var dclap: ModelPack {
        let folder = ProcessInfo.processInfo.environment["MPR_MODEL_PACK"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("mpR/models/dclap", isDirectory: true)
        let release = "https://github.com/NeptuneHub/AudioMuse-AI-DCLAP/releases/download/v1/"   // repo commit d194981f2530b2ef1376f9a6f89c2eb7f8766f4c
        let tokenizer = "https://huggingface.co/FacebookAI/roberta-base/resolve/e2da8e2f811d1448a5b465c236feacd80ffbac7b/tokenizer.json"
        return ModelPack(id: "dclap", directory: folder, files: [
            .init(name: "model_epoch_36.onnx", url: URL(string: release + "model_epoch_36.onnx")!,
                  sha256: "17860403f8fc90aff8ac0632a0741eb5e58d8c0b0ad2fce5ced967274b0ea971", bytes: 1_243_778),
            .init(name: "model_epoch_36.onnx.data", url: URL(string: release + "model_epoch_36.onnx.data")!,
                  sha256: "2a735b23c2aad7b12d9ffc85334cebcc659c07696d2ff60e2e378da28b6df657", bytes: 21_168_128),
            .init(name: "clap_text_model.onnx", url: URL(string: release + "clap_text_model.onnx")!,
                  sha256: "200d48f3905ff1f272af5006dd9851f94071a7dde4eafd9c07bc09c5ac65a714", bytes: 501_445_503),
            .init(name: "tokenizer.json", url: URL(string: tokenizer)!,
                  sha256: "847bbeab6174d66a88898f729d52fa8d355fafe1bea101cf960dd404581df70e", bytes: 1_355_863),
        ])
    }
}

/// Opens one download from a byte offset. A protocol so tests can serve bytes from memory and cut the connection at a chosen point.
protocol PackTransport: Sendable {
    /// `honoured` is false when the server ignored `offset` and is sending the whole file from the start.
    func open(_ url: URL, from offset: Int64) async throws -> (honoured: Bool, body: AsyncThrowingStream<Data, Error>)
}

enum ModelPackInstaller {
    struct Failure: LocalizedError { let errorDescription: String? }

    /// Downloads every missing file of `pack`, checks each against its pinned SHA-256 and publishes it atomically. A file that
    /// was only partly fetched stays as `<name>.part` and the next call resumes it. `progress` gets (bytes done, bytes total)
    /// across all missing files, at most a few times a second. Cancelling the task throws `CancellationError` and keeps the partial file.
    static func install(_ pack: ModelPack, transport: PackTransport,
                        progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        try FileManager.default.createDirectory(at: pack.directory, withIntermediateDirectories: true)
        let todo = pack.missing
        let total = todo.reduce(0) { $0 + $1.bytes }
        let throttle = Throttle(every: 0.25)
        var finished: Int64 = 0
        for file in todo {
            let before = finished
            try await fetch(file, in: pack.directory, transport: transport) { got in
                if throttle.due() { progress(before + got, total) }
            }
            finished += file.bytes
        }
        progress(total, total)
    }

    private static func fetch(_ file: ModelPack.File, in directory: URL, transport: PackTransport,
                              report: @Sendable (Int64) -> Void) async throws {
        let fm = FileManager.default
        let part = directory.appendingPathComponent(file.name + ".part")
        let final = directory.appendingPathComponent(file.name)
        var hasher = SHA256()
        var have: Int64 = 0
        if fm.fileExists(atPath: part.path) {
            // What an earlier attempt stored is hashed again, so the digest covers the whole file.
            have = try absorb(part, into: &hasher)
            if have > file.bytes { try fm.removeItem(at: part); hasher = SHA256(); have = 0 }
        }
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        if have < file.bytes {
            let (honoured, body) = try await transport.open(file.url, from: have)
            let handle = try FileHandle(forWritingTo: part)
            defer { try? handle.close() }
            if honoured {
                try handle.seekToEnd()
            } else {
                try handle.truncate(atOffset: 0); hasher = SHA256(); have = 0
            }
            for try await chunk in body {
                try Task.checkCancellation()
                have += Int64(chunk.count)
                guard have <= file.bytes else {
                    try? fm.removeItem(at: part)
                    throw Failure(errorDescription: "\(file.name) is longer than expected; the partial download was discarded")
                }
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                report(have)
            }
            try Task.checkCancellation()
        }
        guard have == file.bytes else {
            throw Failure(errorDescription: "\(file.name) stopped at \(have) of \(file.bytes) bytes; it will resume next time")
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == file.sha256 else {
            try? fm.removeItem(at: part)
            throw Failure(errorDescription: "\(file.name) does not match its pinned checksum (got \(digest.prefix(12))…); it was discarded")
        }
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        try fm.moveItem(at: part, to: final)
    }

    /// Feeds a file into `hasher` in 1 MiB reads and returns its length.
    private static func absorb(_ url: URL, into hasher: inout SHA256) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var length: Int64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            length += Int64(chunk.count)
        }
        return length
    }

    /// Lets one report through every `interval` seconds.
    private final class Throttle: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date.distantPast
        private let interval: TimeInterval
        init(every interval: TimeInterval) { self.interval = interval }
        func due() -> Bool {
            lock.lock(); defer { lock.unlock() }
            let now = Date()
            guard now.timeIntervalSince(last) >= interval else { return false }
            last = now
            return true
        }
    }
}

/// Downloads over HTTPS with `URLSession`, delivering the body in the chunks the system hands over.
struct URLSessionTransport: PackTransport {
    func open(_ url: URL, from offset: Int64) async throws -> (honoured: Bool, body: AsyncThrowingStream<Data, Error>) {
        let delegate = Delegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        var request = URLRequest(url: url)
        // A compressed transfer would make byte offsets mean something else, so ask for the file as stored.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        let body = AsyncThrowingStream<Data, Error> { continuation in
            delegate.body = continuation
            continuation.onTermination = { _ in task.cancel(); session.finishTasksAndInvalidate() }
        }
        let status: Int = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (response: CheckedContinuation<Int, Error>) in
                delegate.response = response
                task.resume()
            }
        } onCancel: { task.cancel() }
        return (offset == 0 || status == 206, body)
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _body: AsyncThrowingStream<Data, Error>.Continuation?
        private var _response: CheckedContinuation<Int, Error>?

        var body: AsyncThrowingStream<Data, Error>.Continuation? {
            get { lock.lock(); defer { lock.unlock() }; return _body }
            set { lock.lock(); defer { lock.unlock() }; _body = newValue }
        }

        var response: CheckedContinuation<Int, Error>? {
            get { lock.lock(); defer { lock.unlock() }; return _response }
            set { lock.lock(); defer { lock.unlock() }; _response = newValue }
        }

        private func takeResponse() -> CheckedContinuation<Int, Error>? {
            lock.lock(); defer { lock.unlock() }
            let r = _response; _response = nil
            return r
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 || status == 206 {
                takeResponse()?.resume(returning: status)
                completionHandler(.allow)
            } else {
                takeResponse()?.resume(throwing: ModelPackInstaller.Failure(errorDescription: "The server answered HTTP \(status)"))
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            body?.yield(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let pending = takeResponse() {
                pending.resume(throwing: error ?? ModelPackInstaller.Failure(errorDescription: "The server closed the connection without a response"))
            }
            if let error { body?.finish(throwing: error) } else { body?.finish() }
        }
    }
}

/// An optional part of mpR that is downloaded, not built in.
enum Component: String, CaseIterable, Identifiable, Sendable {
    case soundPack, songBench, analysisPlugin
    var id: String { rawValue }
}

enum ComponentPlan {
    /// Which optional parts an analysis request would use but the Mac does not have yet, minus the ones the listener already turned
    /// down in this session. SongBench is offered only when some requested recording is an MP3 without a score, because it
    /// scores nothing else. The analysis plugin is offered whenever it is missing: without it nothing is analysed.
    static func needed(soundPackInstalled: Bool, songBenchInstalled: Bool, analysisInstalled: Bool, mp3ScoresMissing: Bool,
                       declined: Set<Component>) -> [Component] {
        var out: [Component] = []
        if !analysisInstalled, !declined.contains(.analysisPlugin) { out.append(.analysisPlugin) }
        if !soundPackInstalled, !declined.contains(.soundPack) { out.append(.soundPack) }
        if !songBenchInstalled, mp3ScoresMissing, !declined.contains(.songBench) { out.append(.songBench) }
        return out
    }

    /// What the approval sheet switches on at first. SongBench starts off: it writes `SB_*` tags into the listener's MP3 files,
    /// so it must be chosen on purpose. The analysis plugin and the sound pack start on.
    static func defaultChoice(_ offered: [Component]) -> Set<Component> { Set(offered.filter { $0 != .songBench }) }
}
