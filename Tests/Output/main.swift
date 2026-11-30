import Foundation
import Network

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let runtimeDir = ProcessInfo.processInfo.environment["MPR_RUNTIME"] ?? root.appendingPathComponent("worker/runtime").path
let pyExe = runtimeDir + "/python/bin/python3"
if FileManager.default.isExecutableFile(atPath: pyExe) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: pyExe)
    process.arguments = [root.appendingPathComponent("Tests/Output/stream.py").path]
    process.environment = ["PYTHONPATH": runtimeDir + "/site-packages",
                           "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1"]
    try process.run()
    process.waitUntilExit()
    precondition(process.terminationStatus == 0, "streaming smoke test failed")

    // Every netaudio module imports and every backend builds under the bundled interpreter.
    for folder in [root.appendingPathComponent("Resources/plugins/streamr/src").path, runtimeDir] {
        let backends = Process()
        backends.executableURL = URL(fileURLWithPath: pyExe)
        backends.arguments = [root.appendingPathComponent("Tests/Output/backends.py").path, folder]
        backends.environment = process.environment
        try backends.run()
        backends.waitUntilExit()
        precondition(backends.terminationStatus == 0, "netaudio backend import test failed for \(folder)")
    }
} else {
    print("  note: no local runtime Python at \(runtimeDir); skipping netaudio smoke test")
}

// Real loopback peer for Swift's bounded PCMFeed (not the Python ingress).
let queue = DispatchQueue(label: "mpr.output.test")
let ready = DispatchSemaphore(value: 0), delivered = DispatchSemaphore(value: 0)
let listener = try NWListener(using: .tcp, on: .any)
let payload = Data((0..<8192).map { UInt8($0 % 251) })
var received = Data()
listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
listener.newConnectionHandler = { conn in
    conn.start(queue: queue)
    func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
            if let data { received.append(data) }
            if received.count >= payload.count { delivered.signal() }
            else { read() }
        }
    }
    read()
}
listener.start(queue: queue)
precondition(ready.wait(timeout: .now() + 3) == .success)
let feed = PCMFeed()
feed.connect(port: Int(listener.port!.rawValue))
Thread.sleep(forTimeInterval: 0.2)
feed.write(payload)
precondition(delivered.wait(timeout: .now() + 3) == .success, "Swift PCM feed did not deliver")
precondition(received == payload, "Swift PCM feed corrupted or duplicated bytes")
feed.stop(); listener.cancel()
print("PASS: Swift PCMFeed sends the exact processed buffer over loopback")
