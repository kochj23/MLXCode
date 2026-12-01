//
//  ProjectIndex.swift
//  MLX Code
//
//  Local embeddings index of a project for automatic context retrieval. Source files are cut into chunks of about
//  40 lines; each chunk is embedded on-device with Apple's NaturalLanguage sentence embedding (nothing leaves the
//  Mac) and ranked against a query by cosine similarity plus a keyword bonus for exact identifier matches.
//
//  Rebuilds are incremental (unchanged size + modification date → reuse the stored chunks). The index is saved as
//  JSON in Application Support/MLX Code/ProjectIndex, like the app's conversations and sessions, owner-only.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import NaturalLanguage
import Accelerate
import CryptoKit

struct CodeChunk: Codable, Equatable {
    let path: String        // relative to the project root
    let startLine: Int      // 1-based
    let endLine: Int
    let text: String
    let vector: [Float]     // unit length; empty when the embedding knew no words in the chunk
}

struct IndexedSourceFile: Codable, Equatable {
    let size: Int
    let modified: Double
    let chunks: [CodeChunk]
}

struct ProjectIndexSnapshot: Codable {
    var root: String
    var builtAt: Date
    var files: [String: IndexedSourceFile]
}

struct ProjectSearchHit: Equatable {
    let chunk: CodeChunk
    let score: Float
}

struct ProjectIndexStats: Equatable {
    var files = 0
    var chunks = 0
    var reused = 0
    var embedded = 0
    var removed = 0
}

actor ProjectIndex {
    static let shared = ProjectIndex()

    typealias Embedder = @Sendable (String) -> [Float]?

    static let extensions: Set<String> = ["swift", "m", "mm", "h", "c", "cc", "cpp", "py", "js", "ts", "tsx", "jsx", "go", "rs",
                                          "java", "kt", "rb", "sh", "md", "json", "yml", "yaml", "toml"]
    static let skippedDirectories: Set<String> = ["build", "DerivedData", ".build", "Pods", "node_modules", "Carthage", ".swiftpm"]
    static let maxFileBytes = 512 * 1024
    static let chunkLines = 40

    private let storeDirectory: URL?
    private let embed: Embedder
    private var snapshots: [String: ProjectIndexSnapshot] = [:]
    private var building: Set<String> = []

    /// `storeDirectory` nil = Application Support/MLX Code/ProjectIndex. `embedder` nil = NaturalLanguage.
    init(storeDirectory: URL? = nil, embedder: Embedder? = nil) {
        self.storeDirectory = storeDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MLX Code/ProjectIndex", isDirectory: true)
        self.embed = embedder ?? Self.naturalLanguageEmbedder()
    }

    // MARK: Embedding

    static func naturalLanguageEmbedder() -> Embedder {
        let model = NLEmbedding.sentenceEmbedding(for: .english)
        let lock = NSLock()   // NLEmbedding is not documented as thread-safe
        return { text in
            lock.lock(); defer { lock.unlock() }
            guard let v = model?.vector(for: text) else { return nil }
            return v.map(Float.init)
        }
    }

    /// Code → words the sentence embedding knows: identifiers split on camelCase/snake_case, punctuation dropped.
    static func words(_ code: String) -> String {
        var out = ""
        var prev: Character = " "
        for ch in code {
            if ch.isLetter || ch.isNumber {
                if ch.isUppercase, prev.isLowercase { out.append(" ") }
                out.append(ch)
            } else if out.last != " " {
                out.append(" ")
            }
            prev = ch
        }
        return out.lowercased().split(separator: " ").prefix(400).joined(separator: " ")
    }

    static func normalized(_ v: [Float]) -> [Float] {
        var norm: Float = 0
        vDSP_svesq(v, 1, &norm, vDSP_Length(v.count))
        norm = norm.squareRoot()
        guard norm > 0 else { return [] }
        return vDSP.divide(v, norm)
    }

    static func chunks(of text: String, path: String, lines per: Int = chunkLines) -> [(start: Int, end: Int, text: String)] {
        let lines = text.components(separatedBy: "\n")
        var out: [(Int, Int, String)] = []
        var i = 0
        while i < lines.count {
            let end = min(i + per, lines.count)
            let body = lines[i..<end].joined(separator: "\n")
            if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append((i + 1, end, body)) }
            i = end
        }
        return out
    }

    // MARK: Build

    func isBuilding(_ root: String) -> Bool { building.contains(Self.key(root)) }

    /// Indexes (or incrementally refreshes) `root`. Returns what was done.
    @discardableResult
    func build(root: String) throws -> ProjectIndexStats {
        let rootURL = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        let key = Self.key(rootURL.path)
        guard !building.contains(key) else { return ProjectIndexStats() }
        building.insert(key); defer { building.remove(key) }

        let previous = snapshot(for: rootURL.path)?.files ?? [:]
        var files: [String: IndexedSourceFile] = [:]
        var stats = ProjectIndexStats()
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: rootURL, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return stats }
        for case let url as URL in walker {
            if Self.skippedDirectories.contains(url.lastPathComponent) { walker.skipDescendants(); continue }
            guard Self.extensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,   // never follow links out of the project
                  let size = values.fileSize, size <= Self.maxFileBytes else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(rootURL.path.count + 1))
            let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let old = previous[rel], old.size == size, old.modified == modified {
                files[rel] = old; stats.reused += 1; continue
            }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let chunks = Self.chunks(of: text, path: rel).map { c in
                CodeChunk(path: rel, startLine: c.start, endLine: c.end, text: c.text,
                          vector: Self.normalized(embed(Self.words(rel + " " + c.text)) ?? []))
            }
            files[rel] = IndexedSourceFile(size: size, modified: modified, chunks: chunks)
            stats.embedded += 1
            if files.count >= 20_000 { break }   // ponytail: hard cap for giant trees; per-folder scoping if needed
        }
        stats.removed = Set(previous.keys).subtracting(files.keys).count
        stats.files = files.count
        stats.chunks = files.values.reduce(0) { $0 + $1.chunks.count }
        let snap = ProjectIndexSnapshot(root: rootURL.path, builtAt: Date(), files: files)
        snapshots[key] = snap
        try save(snap)
        return stats
    }

    // MARK: Search

    /// The best chunks for `query`: cosine similarity of the embeddings plus 0.1 per query identifier found
    /// verbatim in the chunk (capped at 0.3), so exact names win over vague similarity.
    func search(_ query: String, root: String, limit: Int = 8) -> [ProjectSearchHit] {
        let rootPath = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
        guard let snap = snapshot(for: rootPath) else { return [] }
        let q = Self.normalized(embed(Self.words(query)) ?? [])
        let terms = Set(query.split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init).filter { $0.count >= 3 })
        var hits: [ProjectSearchHit] = []
        for file in snap.files.values {
            for chunk in file.chunks {
                var score: Float = 0
                if !q.isEmpty, chunk.vector.count == q.count { score = vDSP.dot(q, chunk.vector) }
                let bonus = terms.reduce(Float(0)) { acc, t in
                    acc + (chunk.text.range(of: t, options: .caseInsensitive) != nil || chunk.path.localizedCaseInsensitiveContains(t) ? 0.1 : 0)
                }
                score += min(bonus, 0.3)
                if score > 0 { hits.append(ProjectSearchHit(chunk: chunk, score: score)) }
            }
        }
        return Array(hits.sorted { $0.score == $1.score ? ($0.chunk.path, $0.chunk.startLine) < ($1.chunk.path, $1.chunk.startLine) : $0.score > $1.score }.prefix(limit))
    }

    /// Relevant code for a chat message, formatted for the context window and kept under `maxCharacters`. When the
    /// project has no index yet, starts building one in the background and returns "" this time.
    func contextBlock(for query: String, root: String, maxCharacters: Int) -> String {
        guard maxCharacters > 200, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let snap = snapshot(for: root)
        // No index yet, or one older than 10 minutes: (re)build incrementally in the background.
        if (snap == nil || Date().timeIntervalSince(snap!.builtAt) > 600), !isBuilding(root) {
            Task.detached(priority: .utility) { _ = try? await self.build(root: root) }
        }
        guard snap != nil else { return "" }
        var out = ""
        for hit in search(query, root: root, limit: 6) where hit.score >= 0.35 {
            let block = "\(hit.chunk.path):\(hit.chunk.startLine)-\(hit.chunk.endLine)\n```\n\(hit.chunk.text)\n```\n"
            if out.count + block.count > maxCharacters { break }
            out += block
        }
        return out
    }

    func stats(root: String) -> (files: Int, chunks: Int, builtAt: Date)? {
        guard let s = snapshot(for: root) else { return nil }
        return (s.files.count, s.files.values.reduce(0) { $0 + $1.chunks.count }, s.builtAt)
    }

    // MARK: Persistence

    static func key(_ root: String) -> String {
        let path = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
        return SHA256.hash(data: Data(path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(_ key: String) -> URL? { storeDirectory?.appendingPathComponent("\(key).json") }

    private func snapshot(for root: String) -> ProjectIndexSnapshot? {
        let key = Self.key(root)
        if let s = snapshots[key] { return s }
        guard let url = fileURL(key), let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(ProjectIndexSnapshot.self, from: data) else { return nil }
        snapshots[key] = s
        return s
    }

    private func save(_ snap: ProjectIndexSnapshot) throws {
        guard let dir = storeDirectory, let url = fileURL(Self.key(snap.root)) else { return }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(snap).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
