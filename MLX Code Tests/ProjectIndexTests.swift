//
//  ProjectIndexTests.swift
//  MLX Code Tests
//
//  The local embeddings project index: chunking, identifier splitting, incremental rebuilds, persistence,
//  ranking with the real on-device NaturalLanguage embedding, symlink safety and the context block that chat uses.
//

import XCTest
@testable import MLX_Code

final class ProjectIndexTests: XCTestCase {
    private var root: URL!
    private var store: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pidx-\(UUID().uuidString)")
        root = base.appendingPathComponent("Project")
        store = base.appendingPathComponent("Store")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func write(_ rel: String, _ text: String) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Counts embedder calls so incremental rebuilds can be checked.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func hit() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    private func project() throws {
        try write("Sources/ModelLoader.swift", """
        import Foundation
        /// Loads model weights from disk and prepares the tokenizer.
        func loadModelWeights(from directory: URL) throws -> Data {
            let weights = directory.appendingPathComponent("model.safetensors")
            return try Data(contentsOf: weights)
        }
        """)
        try write("Sources/ThemeColors.swift", """
        import SwiftUI
        /// Colors for the dark theme: background, accent and text.
        enum ThemeColors {
            static let background = Color.black
            static let accent = Color.orange
        }
        """)
        try write("README.md", "# Example\nA sample project used by tests.\n")
        try write("build/Generated.swift", "func generatedNoise() {}\n")
    }

    func testWordsSplitsIdentifiers() {
        XCTAssertEqual(ProjectIndex.words("loadModelWeights(from_dir)"), "load model weights from dir")
    }

    func testChunksCoverFileAndSkipBlankRuns() {
        let text = (1...90).map { "line \($0)" }.joined(separator: "\n")
        let chunks = ProjectIndex.chunks(of: text, path: "a.swift", lines: 40)
        XCTAssertEqual(chunks.map(\.start), [1, 41, 81])
        XCTAssertEqual(chunks.last?.end, 90)
        XCTAssertTrue(ProjectIndex.chunks(of: "\n\n\n", path: "x").isEmpty)
    }

    func testRealEmbeddingRanksTheRelevantFileFirst() async throws {
        try project()
        let index = ProjectIndex(storeDirectory: store)
        let stats = try await index.build(root: root.path)
        XCTAssertEqual(stats.files, 3, "build/ is skipped")
        let hits = await index.search("where do we read the weights of the model", root: root.path)
        XCTAssertEqual(hits.first?.chunk.path, "Sources/ModelLoader.swift")
        let theme = await index.search("dark color scheme for the UI", root: root.path)
        XCTAssertEqual(theme.first?.chunk.path, "Sources/ThemeColors.swift")
    }

    func testIncrementalRebuildEmbedsOnlyChangedFilesAndDropsDeleted() async throws {
        try project()
        let counter = Counter()
        let index = ProjectIndex(storeDirectory: store, embedder: { _ in counter.hit(); return [1, 0, 0] })
        _ = try await index.build(root: root.path)
        let first = counter.value
        XCTAssertEqual(first, 3)

        let again = try await index.build(root: root.path)
        XCTAssertEqual(counter.value, first, "nothing changed, nothing re-embedded")
        XCTAssertEqual(again.reused, 3)

        try write("Sources/ThemeColors.swift", "enum ThemeColors { static let accent = 1 }\n// changed size\n")
        try FileManager.default.removeItem(at: root.appendingPathComponent("README.md"))
        let third = try await index.build(root: root.path)
        XCTAssertEqual(third.embedded, 1)
        XCTAssertEqual(third.removed, 1)
        XCTAssertEqual(third.files, 2)
    }

    func testIndexPersistsOwnerOnlyAndReloads() async throws {
        try project()
        _ = try await ProjectIndex(storeDirectory: store, embedder: { _ in [0, 1] }).build(root: root.path)
        let file = store.appendingPathComponent(ProjectIndex.key(root.path) + ".json")
        let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
        let reloaded = ProjectIndex(storeDirectory: store, embedder: { _ in [0, 1] })
        let stats = await reloaded.stats(root: root.path)
        XCTAssertEqual(stats?.files, 3)
    }

    func testSymlinkedFilesOutsideTheProjectAreNotIndexed() async throws {
        try project()
        let outside = root.deletingLastPathComponent().appendingPathComponent("secret.swift")
        try "let token = \"do-not-index\"\n".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Sources/link.swift"), withDestinationURL: outside)
        let index = ProjectIndex(storeDirectory: store, embedder: { _ in [1] })
        _ = try await index.build(root: root.path)
        let hits = await index.search("do-not-index token", root: root.path, limit: 50)
        XCTAssertFalse(hits.contains { $0.chunk.text.contains("do-not-index") })
    }

    func testContextBlockStartsBuildThenReturnsRelevantCode() async throws {
        try project()
        let index = ProjectIndex(storeDirectory: store)
        let empty = await index.contextBlock(for: "load the model weights", root: root.path, maxCharacters: 4000)
        XCTAssertEqual(empty, "", "first call only starts the background build")
        for _ in 0..<100 where await index.stats(root: root.path) == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        let block = await index.contextBlock(for: "load the model weights", root: root.path, maxCharacters: 4000)
        XCTAssertTrue(block.contains("Sources/ModelLoader.swift:1-"))
        XCTAssertLessThanOrEqual(block.count, 4000)
    }

    func testAssembleContextAddsRelevantCode() async throws {
        try project()
        let index = ProjectIndex(storeDirectory: store)
        try await index.build(root: root.path)
        let budget = ContextBudget(totalBudget: 8192, systemPromptBudget: 500, fewShotBudget: 150, outputReservation: 1024)
        let assembled = await ContextManager.shared.assembleContext(
            messages: [Message.user("How does loadModelWeights read the weights?")],
            systemPrompt: "sys", projectPath: root.path, budget: budget, projectIndex: index)
        XCTAssertTrue(assembled.contains { $0.role == .system && $0.content.contains("[Relevant code from the project index]")
            && $0.content.contains("loadModelWeights") })
    }
}
