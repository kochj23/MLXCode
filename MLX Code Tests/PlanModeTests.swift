//
//  PlanModeTests.swift
//  MLX Code Tests
//
//  Plan mode: parsing the model's plan, line diffs and per-hunk application, path validation, and the git branch +
//  commit that holds the accepted hunks. Uses temporary folders and a throwaway git repository; no model.
//

import XCTest
import NovaAIKit
@testable import MLX_Code

final class PlanModeTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("plan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ rel: String, _ text: String) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ rel: String) -> String? { try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8) }

    @discardableResult
    private func git(_ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"] + args
        p.currentDirectoryURL = root
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    static let reply = """
    Sure, here is the plan.
    SUMMARY: Rename greet and add a farewell
    STEPS:
    1. Rename greet to hello
    2. Add farewell.swift
    FILE: `Sources/Greeter.swift`
    ```swift
    func hello() {
        print("hi")
    }
    ```
    FILE: Sources/Farewell.swift
    ```
    func bye() {}
    ```
    DELETE: Old.swift
    """

    // MARK: Parsing

    func testParsesSummaryStepsFilesAndDeletes() throws {
        let p = try PlanParser.parse(Self.reply)
        XCTAssertEqual(p.summary, "Rename greet and add a farewell")
        XCTAssertEqual(p.steps, ["Rename greet to hello", "Add farewell.swift"])
        XCTAssertEqual(p.changes.map(\.path), ["Sources/Greeter.swift", "Sources/Farewell.swift", "Old.swift"])
        XCTAssertEqual(p.changes[0].newContent, "func hello() {\n    print(\"hi\")\n}\n")
        XCTAssertEqual(p.changes[2].kind, .delete)
    }

    func testReplyWithoutFilesIsAnError() {
        XCTAssertThrowsError(try PlanParser.parse("SUMMARY: nothing\nSTEPS:\n1. think")) {
            XCTAssertEqual($0 as? PlanParseError, .noChanges)
        }
    }

    func testDuplicatePathIsAnError() {
        let r = "FILE: a.txt\n```\nx\n```\nFILE: a.txt\n```\ny\n```"
        XCTAssertThrowsError(try PlanParser.parse(r)) { XCTAssertEqual($0 as? PlanParseError, .duplicatePath("a.txt")) }
    }

    // MARK: Diff

    func testDiffProducesSeparateHunksAndAppliesAnySubset() {
        let old = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"]
        let new = ["a", "B", "c", "d", "e", "f", "g", "h", "I", "j", "k"]
        let diff = LineDiff.diff(old: old, new: new)
        XCTAssertEqual(diff.hunks.count, 3)
        XCTAssertEqual(diff.hunks[0].oldLines, ["b"]); XCTAssertEqual(diff.hunks[0].newLines, ["B"])
        XCTAssertEqual(diff.hunks[1].oldLines, ["i"]); XCTAssertEqual(diff.hunks[1].newLines, ["I"])
        XCTAssertEqual(diff.hunks[2].oldLines, []); XCTAssertEqual(diff.hunks[2].newLines, ["k"])
        XCTAssertEqual(diff.apply(accepted: []), old)
        XCTAssertEqual(diff.apply(accepted: Set(diff.hunks.map(\.id))), new)
        let onlyFirst = diff.apply(accepted: [diff.hunks[0].id])
        XCTAssertEqual(onlyFirst[1], "B")
        XCTAssertEqual(onlyFirst[8], "i")
        XCTAssertEqual(diff.hunks[0].header, "@@ -2,1 +2,1 @@")
        XCTAssertEqual(diff.hunks[0].contextBefore, ["a"])
        XCTAssertEqual(diff.hunks[0].contextAfter, ["c", "d", "e"])
    }

    func testAllSubsetsReproduceEitherSide() {
        let old = LineDiff.lines("one\ntwo\nthree\nfour\nfive\n")
        let new = LineDiff.lines("zero\none\nTWO\nthree\nfive\nsix\n")
        let diff = LineDiff.diff(old: old, new: new)
        XCTAssertEqual(diff.apply(accepted: Set(diff.hunks.map(\.id))), new)
        XCTAssertEqual(diff.apply(accepted: []), old)
        XCTAssertGreaterThanOrEqual(diff.hunks.count, 3)
    }

    func testIdenticalFilesHaveNoHunks() {
        XCTAssertTrue(LineDiff.diff(old: ["x"], new: ["x"]).hunks.isEmpty)
    }

    // MARK: Paths

    func testRejectsTraversalAbsoluteGitAndSymlinkEscapes() throws {
        XCTAssertThrowsError(try PlanWorkspace.resolve("../x", in: root.path))
        XCTAssertThrowsError(try PlanWorkspace.resolve("a/../../x", in: root.path))
        XCTAssertThrowsError(try PlanWorkspace.resolve("/etc/hosts", in: root.path))
        XCTAssertThrowsError(try PlanWorkspace.resolve("~/x", in: root.path))
        XCTAssertThrowsError(try PlanWorkspace.resolve(".git/config", in: root.path))
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("plan-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertThrowsError(try PlanWorkspace.resolve("link/new.txt", in: root.path)) {
            XCTAssertEqual($0 as? PlanPathError, .outsideProject("link/new.txt"))
        }
        XCTAssertNoThrow(try PlanWorkspace.resolve("Sources/New/File.swift", in: root.path))
    }

    // MARK: Apply

    func testApplyWritesOnlyAcceptedHunksWithoutGit() async throws {
        try write("Sources/Greeter.swift", "func greet() {\n    print(\"hi\")\n}\n")
        try write("Old.swift", "old\n")
        let reviews = try PlanWorkspace.review(try PlanParser.parse(Self.reply), root: root.path)
        XCTAssertEqual(reviews.map(\.change.kind), [.modify, .create, .delete])
        // Accept the Greeter hunk and the new file; reject the deletion.
        var accepted: [String: Set<Int>] = [:]
        for r in reviews where r.change.kind != .delete { accepted[r.change.path] = Set(r.diff.hunks.map(\.id)) }
        let result = try await PlanWorkspace.apply(reviews, accepted: accepted, root: root.path, commitMessage: "x", useGit: false)
        XCTAssertEqual(read("Sources/Greeter.swift"), "func hello() {\n    print(\"hi\")\n}\n")
        XCTAssertEqual(read("Sources/Farewell.swift"), "func bye() {}\n")
        XCTAssertEqual(read("Old.swift"), "old\n", "rejected deletion keeps the file")
        XCTAssertEqual(result.hunksRejected, 1)
        XCTAssertNil(result.branch)
    }

    func testApplyWithNothingAcceptedChangesNothing() async throws {
        try write("Sources/Greeter.swift", "func greet() {}\n")
        let reviews = try PlanWorkspace.review(try PlanParser.parse(Self.reply), root: root.path)
        let result = try await PlanWorkspace.apply(reviews, accepted: [:], root: root.path, commitMessage: "x")
        XCTAssertEqual(read("Sources/Greeter.swift"), "func greet() {}\n")
        XCTAssertNotNil(result.note)
    }

    func testApplyInGitCreatesBranchAndCommitsOnlyPlanFiles() async throws {
        try git(["init", "-q", "-b", "main"])
        try write("Sources/Greeter.swift", "func greet() {\n    print(\"hi\")\n}\n")
        try write("Old.swift", "old\n")
        try write("Unrelated.txt", "keep\n")
        try git(["add", "-A"]); try git(["commit", "-qm", "base"])
        try write("Unrelated.txt", "user edit, staged but not part of the plan\n")
        try git(["add", "Unrelated.txt"])

        let reviews = try PlanWorkspace.review(try PlanParser.parse(Self.reply), root: root.path)
        let accepted = Dictionary(uniqueKeysWithValues: reviews.map { ($0.change.path, Set($0.diff.hunks.map(\.id))) })
        // Commits go through GitService, which needs the identity from the environment of a real repo.
        try git(["config", "user.name", "Test"]); try git(["config", "user.email", "test@example.com"])
        try git(["config", "commit.gpgsign", "false"])
        let result = try await PlanWorkspace.apply(reviews, accepted: accepted, root: root.path,
                                                   commitMessage: "Plan: rename greet", branch: "mlxcode/plan-test")
        XCTAssertEqual(result.branch, "mlxcode/plan-test")
        XCTAssertTrue(result.committed)
        XCTAssertEqual(try git(["rev-parse", "--abbrev-ref", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines), "mlxcode/plan-test")
        let files = Set(try git(["show", "--name-only", "--format=", "HEAD"]).split(separator: "\n").map(String.init))
        XCTAssertEqual(files, ["Sources/Greeter.swift", "Sources/Farewell.swift", "Old.swift"])
        XCTAssertTrue(try git(["diff", "--cached", "--name-only"]).contains("Unrelated.txt"), "user's staged change stays staged")
        XCTAssertNil(read("Old.swift"))
    }

    // MARK: Session

    @MainActor
    func testSessionWithAIOffSendsNothing() async {
        let ai = AIKitTestSupport.makeAI(NovaAISettings(enabled: false, backend: .ollama))
        let session = PlanSession(task: "do it", root: root.path, ai: ai)
        await session.generate()
        XCTAssertEqual(session.phase, .editing)
        XCTAssertTrue(session.error?.contains("AI is off") ?? false)
    }

    @MainActor
    func testSessionGeneratesFromModelWithNamedFileAsContext() async throws {
        try write("Sources/Greeter.swift", "func greet() {\n    print(\"hi\")\n}\n")
        let replyText = Self.reply
        AIStubProtocol.respond { _, _ in .ollama(replyText) }
        defer { AIStubProtocol.respond(nil) }
        let session = PlanSession(task: "rename greet in Greeter.swift", root: root.path, ai: AIKitTestSupport.makeAI(AIKitTestSupport.ollamaOnly))
        await session.generate()
        XCTAssertNil(session.error)
        XCTAssertEqual(session.phase, .reviewing)
        XCTAssertEqual(session.contextPaths, ["Sources/Greeter.swift"])
        let body = AIStubProtocol.requests.first.flatMap { $0.httpBody ?? $0.httpBodyStream.map(Self.drain) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertTrue(body.contains("func greet()"), "the named file's contents are sent as context")
        XCTAssertEqual(session.acceptedCount, session.hunkCount)
        session.setAll("Sources/Greeter.swift", accepted: false)
        XCTAssertEqual(session.accepted["Sources/Greeter.swift"], [])
    }

    private static func drain(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
        return data
    }
}
