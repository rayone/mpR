import Foundation

extension Store {
    func analysisFailures() throws -> [UUID: String] {
        let rows = try db.query("SELECT f.asset,f.reason FROM analysis_failure f JOIN asset a ON a.id=f.asset AND a.revision=f.revision") {
            ($0.text(0), $0.text(1))
        }
        var result: [UUID: String] = [:]
        for (id, reason) in rows { if let id = UUID(uuidString: id) { result[id] = reason } }
        return result
    }

    func recordAnalysisFailure(asset: UUID, revision: String, reason: String?) throws {
        if let reason {
            try db.run("INSERT OR REPLACE INTO analysis_failure(asset,revision,reason) VALUES(?,?,?)",
                       [.text(asset.uuidString), .text(revision), .text(reason)])
        } else {
            try db.run("DELETE FROM analysis_failure WHERE asset=?", [.text(asset.uuidString)])
        }
    }
}
