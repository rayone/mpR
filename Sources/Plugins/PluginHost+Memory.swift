import Darwin
import Foundation

/// What each plugin used on this Mac (`measurements.json`), and making room before a job starts (docs/PLUGINS.md, "Memory").
extension PluginHost {
    /// The file format is fixed by docs/PLUGINS.md ("Memory"), so the JSON keys stay snake_case.
    struct Measurements: Codable, Equatable {
        var jobPeakBytes: UInt64
        var idleResidentBytes: UInt64
        var measuredAt: String
        var machine: String

        private enum CodingKeys: String, CodingKey {
            case machine
            case jobPeakBytes = "job_peak_bytes"
            case idleResidentBytes = "idle_resident_bytes"
            case measuredAt = "measured_at"
        }
    }

    /// Bytes a job of this plugin needs: the measured peak, else the manifest estimate.
    func memoryNeed(_ id: String) -> UInt64 {
        if let measured = measurements(id)?.jobPeakBytes, measured > 0 { return measured }
        return UInt64(max(installed[id]?.memoryEstimateBytes ?? 0, 0))
    }

    func measurements(_ id: String) -> Measurements? {
        guard let manifest = installed[id], let data = try? Data(contentsOf: measurementsURL(manifest)) else { return nil }
        return try? JSONDecoder().decode(Measurements.self, from: data)
    }

    /// Before a job starts: if its need exceeds free memory, end other idle plugins' processes and wait briefly
    /// for them to exit so their memory is actually reclaimed before launching the next heavy model.
    func makeRoom(for id: String) async {
        let need = memoryNeed(id)
        guard need > 0 else { return }
        var stopped: [PluginSession] = []
        for other in sessions.keys.sorted() where other != id && runningJob?.pluginId != other && !batches.contains(other) {
            if memoryAvailable() >= need { return }
            stopTokens[other] = nil
            if let session = sessions.removeValue(forKey: other) {
                session.shutdown()
                stopped.append(session)
                log("Stopped \(other) to free memory for \(id)")
            }
        }
        guard !stopped.isEmpty else { return }
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline, stopped.contains(where: \.isRunning), memoryAvailable() < need {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// After a job: the process's lifetime peak and current footprint, kept as the largest peak seen on this machine.
    func recordMemory(_ id: String) {
        guard let manifest = installed[id], let pid = sessions[id]?.processIdentifier, pid > 0,
              let usage = Self.footprint(pid) else { return }
        let previous = measurements(id)
        guard previous == nil || usage.peak > previous!.jobPeakBytes else { return }
        let record = Measurements(jobPeakBytes: usage.peak, idleResidentBytes: usage.current,
                                  measuredAt: ISO8601DateFormatter().string(from: Date()), machine: Self.machineModel)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(record) { try? data.write(to: measurementsURL(manifest), options: .atomic) }
    }

    private func measurementsURL(_ manifest: PluginManifest) -> URL {
        versionFolder(manifest).appendingPathComponent("measurements.json")
    }

    /// Physical footprint now and its lifetime peak across the plugin and its child processes
    /// (for example `mpr-analysis`'s worker pool), as Activity Monitor's "Memory" counts it.
    nonisolated static func footprint(_ pid: Int32) -> (current: UInt64, peak: UInt64)? {
        guard let root = singleFootprint(pid) else { return nil }
        var current = root.current
        var peak = root.peak
        for child in descendantPIDs(of: pid) {
            if let usage = singleFootprint(child) {
                current += usage.current
                peak += usage.peak
            }
        }
        return (current, peak)
    }

    nonisolated private static func singleFootprint(_ pid: Int32) -> (current: UInt64, peak: UInt64)? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return nil }
        return (info.ri_phys_footprint, info.ri_lifetime_max_phys_footprint)
    }

    /// Every living child and grandchild PID under `root`, discovered via `proc_listchildpids`.
    nonisolated static func descendantPIDs(of root: Int32) -> [Int32] {
        guard root > 0 else { return [] }
        var seen: Set<Int32> = [root]
        var queue: [Int32] = [root]
        var found: [Int32] = []
        while !queue.isEmpty {
            let parent = queue.removeFirst()
            let bytes = proc_listchildpids(parent, nil, 0)
            guard bytes > 0 else { continue }
            var buffer = [Int32](repeating: 0, count: Int(bytes) / MemoryLayout<Int32>.size + 8)
            let actual = buffer.withUnsafeMutableBytes { ptr in
                proc_listchildpids(parent, ptr.baseAddress, Int32(ptr.count))
            }
            let count = max(0, Int(actual) / MemoryLayout<Int32>.size)
            for pid in buffer.prefix(count) where pid > 0 && seen.insert(pid).inserted {
                found.append(pid)
                queue.append(pid)
            }
        }
        return found
    }

    nonisolated static var machineModel: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &bytes, &size, nil, 0)
        return String(cString: bytes)
    }
}
