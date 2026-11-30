import Foundation

/// Per-window sound vectors for one audio revision (DCLAP trial, see `worker/semantic.py`).
///
/// Every window is 10 s of audio with a 5 s hop and carries a unit vector in the shared audio-text space, so a
/// sentence can be scored against a passage by a dot product. Windows keep their start and end in seconds of the
/// source file: a result is a passage the player can seek to, and a track that changes character (trance into
/// ambient) is not described by one average.
///
/// Vectors are stored as float16 little-endian, `windows x dimensions`. Unit vectors lose about 1e-3 of cosine
/// precision at half precision, far below the gap between a matching and a non-matching passage.
struct SoundEmbedding: Sendable, Equatable {
    /// The model and preprocessing this build of the worker produces (`worker/semantic.py`). A row stored under other
    /// values is ignored, so a new model re-embeds the library instead of mixing two vector spaces.
    static let currentModel = "dclap-v1-epoch36"
    static let currentPreprocessing = "dclap-mel-v1"

    /// The window that scores highest against a query, and where it sits in the file.
    struct PassageMatch: Sendable, Equatable {
        var score: Float
        var startSeconds: Double
        var endSeconds: Double
    }

    var model: String
    var preprocessing: String
    var dimensions: Int
    var starts: [Double]
    var ends: [Double]
    private var packed: Data

    var windowCount: Int { starts.count }

    init(model: String, preprocessing: String, dimensions: Int, starts: [Double], ends: [Double], packed: Data) {
        self.model = model
        self.preprocessing = preprocessing
        self.dimensions = dimensions
        self.starts = starts
        self.ends = ends
        self.packed = packed
    }

    /// Builds from the worker's `embed` reply, where `vectors` is the base64 of the float16 bytes.
    /// Returns nil when a field is missing or the byte count does not match `windows x dimensions`.
    init?(workerReply reply: [String: Any]) {
        guard let model = reply["model"] as? String,
              let preprocessing = reply["preprocessing"] as? String,
              let dimensions = reply["dimensions"] as? Int,
              let starts = reply["starts"] as? [Double],
              let ends = reply["ends"] as? [Double],
              let text = reply["vectors"] as? String,
              let data = Data(base64Encoded: text),
              starts.count == ends.count,
              data.count == starts.count * dimensions * MemoryLayout<Float16>.size else { return nil }
        self.init(model: model, preprocessing: preprocessing, dimensions: dimensions,
                  starts: starts, ends: ends, packed: data)
    }

    func packedVectors() -> Data { packed }

    /// Decodes a worker vector block (rows of `dimensions` float16 values, base64) into rows of Float.
    static func rows(base64 text: String, dimensions: Int) -> [[Float]]? {
        guard dimensions > 0, let data = Data(base64Encoded: text),
              data.count % (dimensions * MemoryLayout<Float16>.size) == 0 else { return nil }
        return decode(data, dimensions: dimensions)
    }

    private static func decode(_ data: Data, dimensions: Int) -> [[Float]] {
        guard dimensions > 0 else { return [] }
        let count = data.count / MemoryLayout<Float16>.size
        var halves = [Float16](repeating: 0, count: count)
        // The stored bytes are little-endian, which is also the byte order of arm64, so they copy straight in.
        _ = halves.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        let rowCount = count / dimensions
        return (0..<rowCount).map { row in
            (0..<dimensions).map { column in Float(halves[row * dimensions + column]) }
        }
    }

    /// The vector of every window.
    var vectors: [[Float]] { Self.decode(packed, dimensions: dimensions) }

    /// Cosine similarity of every window with `query`. Both are unit vectors, so it is a dot product.
    /// Empty when the query has a different number of dimensions.
    func similarities(to query: [Float]) -> [Float] {
        guard query.count == dimensions else { return [] }
        return vectors.map { window in zip(window, query).reduce(Float(0)) { $0 + $1.0 * $1.1 } }
    }

    /// The best-matching window for `query`, or nil when there is nothing to compare.
    func best(for query: [Float]) -> PassageMatch? {
        let scores = similarities(to: query)
        guard let index = scores.indices.max(by: { scores[$0] < scores[$1] }) else { return nil }
        return PassageMatch(score: scores[index], startSeconds: starts[index], endSeconds: ends[index])
    }

    /// The best window for each of several queries, decoding the stored vectors once instead of once per query. A query with the
    /// wrong number of dimensions gets nil.
    func bestMatches(for queries: [[Float]]) -> [PassageMatch?] {
        let windows = vectors
        return queries.map { query in
            guard query.count == dimensions, !windows.isEmpty else { return nil }
            var bestIndex = 0, bestScore = -Float.infinity
            for (index, window) in windows.enumerated() {
                let score = zip(window, query).reduce(Float(0)) { $0 + $1.0 * $1.1 }
                if score > bestScore { bestScore = score; bestIndex = index }
            }
            return PassageMatch(score: bestScore, startSeconds: starts[bestIndex], endSeconds: ends[bestIndex])
        }
    }
}
