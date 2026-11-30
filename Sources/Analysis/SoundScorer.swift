import Foundation

/// Scores recordings against a sentence or against another recording using their stored sound vectors (DCLAP).
///
/// Decoupled from `Store` and `SoundWorker` via explicit lookup/embed closures so `Analysis` stays free of
/// upward `Storage` or `Planner` dependencies.
enum SoundScorer {
    struct Failure: LocalizedError { let errorDescription: String? }

    /// A recording that sounds like a reference, with the passage of it that matches best.
    struct SimilarRecording: Sendable {
        var asset: Asset
        var score: Float
        var startSeconds: Double
    }

    /// Text vectors by query, so planning the same request twice does not reload the text tower or run it again.
    private final class TextCache: @unchecked Sendable {
        static let shared = TextCache()
        private let lock = NSLock()
        private var vectors: [String: [Float]] = [:]

        func lookup(_ texts: [String]) -> [String: [Float]] {
            lock.lock(); defer { lock.unlock() }
            return vectors.filter { texts.contains($0.key) }
        }

        func store(_ new: [String: [Float]]) {
            lock.lock(); defer { lock.unlock() }
            vectors.merge(new) { _, latest in latest }
        }
    }

    /// Vectors for `texts`, taken from the cache or embedded via `embedTexts` (e.g. `analyzeR`'s `embed.text` RPC).
    static func queryVectors(
        _ texts: [String],
        embedTexts: ([String]) async throws -> (model: String, vectors: [[Float]])
    ) async throws -> [String: [Float]] {
        var found = TextCache.shared.lookup(texts)
        let missing = Array(Set(texts).subtracting(found.keys)).sorted()
        if !missing.isEmpty {
            let reply = try await embedTexts(missing)
            guard reply.model == SoundEmbedding.currentModel else {
                throw Failure(errorDescription: "The sound plugin runs \(reply.model), expected \(SoundEmbedding.currentModel)")
            }
            var fresh: [String: [Float]] = [:]
            for (text, vector) in zip(missing, reply.vectors) { fresh[text] = vector }
            TextCache.shared.store(fresh)
            found.merge(fresh) { _, latest in latest }
        }
        return found
    }

    /// Synchronous variant used by legacy offline tests with a blocking embedder.
    static func queryVectors(
        _ texts: [String],
        embedSync: ([String]) throws -> (model: String, vectors: [[Float]])
    ) throws -> [String: [Float]] {
        var found = TextCache.shared.lookup(texts)
        let missing = Array(Set(texts).subtracting(found.keys)).sorted()
        if !missing.isEmpty {
            let reply = try embedSync(missing)
            guard reply.model == SoundEmbedding.currentModel else {
                throw Failure(errorDescription: "The sound worker runs \(reply.model), expected \(SoundEmbedding.currentModel)")
            }
            var fresh: [String: [Float]] = [:]
            for (text, vector) in zip(missing, reply.vectors) { fresh[text] = vector }
            TextCache.shared.store(fresh)
            found.merge(fresh) { _, latest in latest }
        }
        return found
    }

    /// For each track revision, the best-window score for each query, in `queries` order.
    static func scores(
        tracks: [PlanningTrack],
        queries: [String],
        embeddingFor: (String) -> SoundEmbedding?,
        embedTexts: ([String]) async throws -> (model: String, vectors: [[Float]])
    ) async throws -> [String: [Double?]] {
        guard !queries.isEmpty else { return [:] }
        let vectors = try await queryVectors(queries, embedTexts: embedTexts)
        return scoreTracks(tracks, queries: queries, vectors: vectors, embeddingFor: embeddingFor)
    }

    /// Synchronous scoring helper for offline tests.
    static func scoresSync(
        tracks: [PlanningTrack],
        queries: [String],
        embeddingFor: (String) -> SoundEmbedding?,
        embedSync: ([String]) throws -> (model: String, vectors: [[Float]])
    ) throws -> [String: [Double?]] {
        guard !queries.isEmpty else { return [:] }
        let vectors = try queryVectors(queries, embedSync: embedSync)
        return scoreTracks(tracks, queries: queries, vectors: vectors, embeddingFor: embeddingFor)
    }

    private static func scoreTracks(
        _ tracks: [PlanningTrack],
        queries: [String],
        vectors: [String: [Float]],
        embeddingFor: (String) -> SoundEmbedding?
    ) -> [String: [Double?]] {
        var result: [String: [Double?]] = [:]
        let queryRows = queries.map { vectors[$0] ?? [] }
        for track in tracks where result[track.revision] == nil {
            let embedding = embeddingFor(track.revision)
            result[track.revision] = embedding.map { $0.bestMatches(for: queryRows).map { $0.map { Double($0.score) } } }
                ?? Array(repeating: nil, count: queries.count)
        }
        return result
    }

    /// Recordings whose best window sounds most like the reference recording as a whole.
    static func similar(
        to revision: String,
        among assets: [Asset],
        embeddingFor: (String) -> SoundEmbedding?,
        takeStem: (String) -> String,
        limit: Int
    ) -> [SimilarRecording] {
        guard let reference = embeddingFor(revision),
              let centroid = reference.centroid() else { return [] }
        let referenceStem = assets.first { $0.audioRevision == revision }.map { takeStem($0.name) }
        var seenRevisions: Set<String> = [revision]
        var bestPerTake: [String: SimilarRecording] = [:]
        for asset in assets where asset.isAvailable && seenRevisions.insert(asset.audioRevision).inserted {
            let stem = takeStem(asset.name)
            if stem == referenceStem { continue }
            guard let candidate = embeddingFor(asset.audioRevision),
                  let best = candidate.best(for: centroid) else { continue }
            if let existing = bestPerTake[stem], existing.score >= best.score { continue }
            bestPerTake[stem] = SimilarRecording(asset: asset, score: best.score, startSeconds: best.startSeconds)
        }
        return Array(bestPerTake.values.sorted { $0.score > $1.score }.prefix(limit))
    }
}

extension SoundEmbedding {
    /// The unit vector along the mean of all windows, or nil when there are none.
    func centroid() -> [Float]? {
        let rows = vectors
        guard let first = rows.first else { return nil }
        var sum = [Float](repeating: 0, count: first.count)
        for row in rows { for index in row.indices { sum[index] += row[index] } }
        let length = sum.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? sum.map { $0 / length } : nil
    }
}
