//
//  CheckpointTests.swift
//  MLX Code Tests
//
//  Checkpoints and rewind: per-turn file capture (first capture wins), multi-turn rewind to the state at the start
//  of a turn, created files removed, tool integration, the chat's rewind (conversation cut + input restored), and
//  session restore of the open conversation. Temp folders and a private UserDefaults suite only.
//

import XCTest
@testable import MLX_Code

@MainActor
final class CheckpointTests: XCTestCase {
    private var dir: URL!
    private var store: CheckpointStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ckpt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("work"), withIntermediateDirectories: true)
        store = CheckpointStore(root: dir.appendingPathComponent("store"))
    }

    override func tearDownWithError() throws {
        CheckpointStore.shared.currentTurn = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func path(_ name: String) -> String { dir.appendingPathComponent("work/\(name)").path }
    private func write(_ name: String, _ text: String) throws { try text.write(toFile: path(name), atomically: true, encoding: .utf8) }
    private func read(_ name: String) -> String? { try? String(contentsOfFile: path(name), encoding: .utf8) }

    func testRewindRestoresStartOfTurnAcrossLaterTurns() throws {
        let t1 = UUID(), t2 = UUID()
        try write("a.txt", "v0")
        store.record(path("a.txt"), turn: t1); try write("a.txt", "v1")
        store.record(path("a.txt"), turn: t1); try write("a.txt", "v1b")      // second capture in t1 ignored
        store.record(path("new.txt"), turn: t1); try write("new.txt", "created")
        store.record(path("a.txt"), turn: t2); try write("a.txt", "v2")
        XCTAssertEqual(store.entries(turn: t1).count, 2)

        // Rewind to the start of t2 → a.txt as it was after t1.
        let r2 = try store.rewind(turns: [t2])
        XCTAssertEqual(read("a.txt"), "v1b")
        XCTAssertEqual(r2.restored.count, 1)

        // Rewind to the start of t1 → original content, created file gone.
        let r1 = try store.rewind(turns: [t1])
        XCTAssertEqual(read("a.txt"), "v0")
        XCTAssertNil(read("new.txt"))
        XCTAssertEqual(r1.deleted, [path("new.txt")])
        XCTAssertTrue(store.entries(turn: t1).isEmpty, "rewound checkpoints are removed")
    }

    func testMultiTurnRewindUsesEarliestCapture() throws {
        let t1 = UUID(), t2 = UUID()
        try write("b.txt", "start")
        store.record(path("b.txt"), turn: t1); try write("b.txt", "after-1")
        store.record(path("b.txt"), turn: t2); try write("b.txt", "after-2")
        _ = try store.rewind(turns: [t1, t2])
        XCTAssertEqual(read("b.txt"), "start")
    }

    func testBinaryAndOversizeFiles() throws {
        let t = UUID()
        let bytes = Data([0, 255, 1, 254, 10, 13])
        try bytes.write(to: URL(fileURLWithPath: path("bin.dat")))
        store.record(path("bin.dat"), turn: t)
        try Data([1]).write(to: URL(fileURLWithPath: path("bin.dat")))
        let big = Data(count: CheckpointStore.maxFileBytes + 1)
        try big.write(to: URL(fileURLWithPath: path("big.dat")))
        store.record(path("big.dat"), turn: t)
        let r = try store.rewind(turns: [t])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path("bin.dat"))), bytes)
        XCTAssertEqual(r.skipped, [path("big.dat")])
    }

    func testCheckpointFilesAreOwnerOnly() throws {
        let t = UUID()
        try write("c.txt", "x")
        store.record(path("c.txt"), turn: t)
        let manifest = dir.appendingPathComponent("store/\(t.uuidString)/manifest.json").path
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: manifest)[.posixPermissions] as? Int, 0o600)
    }

    func testFileOperationsToolRecordsUnderCurrentTurn() async throws {
        let turn = UUID()
        try write("tool.txt", "before")
        CheckpointStore.shared.currentTurn = turn
        defer { _ = try? CheckpointStore.shared.rewind(turns: [turn]) }
        let context = ToolContext(workingDirectory: dir.appendingPathComponent("work").path, settings: AppSettings.shared)
        let result = try await FileOperationsTool().execute(parameters: ["operation": "write", "path": "tool.txt", "content": "after"], context: context)
        XCTAssertTrue(result.success)
        XCTAssertEqual(read("tool.txt"), "after")
        XCTAssertEqual(CheckpointStore.shared.entries(turn: turn).map(\.path), [path("tool.txt")])
        _ = try CheckpointStore.shared.rewind(turns: [turn])
        XCTAssertEqual(read("tool.txt"), "before")
    }

    func testChatRewindCutsConversationAndRestoresInput() throws {
        let vm = ChatViewModel(conversationsDirectory: nil)
        let first = Message.user("make a file")
        let second = Message.user("change it again")
        var conversation = Conversation(title: "t")
        conversation.messages = [first, .assistant("done"), second, .assistant("done again")]
        vm.currentConversation = conversation
        try write("chat.txt", "orig")
        store.record(path("chat.txt"), turn: second.id); try write("chat.txt", "changed")

        let result = vm.rewind(to: second, checkpoints: store)
        XCTAssertEqual(result?.restored, [path("chat.txt")])
        XCTAssertEqual(read("chat.txt"), "orig")
        XCTAssertEqual(vm.currentConversation?.messages.map(\.content), ["make a file", "done"])
        XCTAssertEqual(vm.userInput, "change it again")
    }

    func testSessionRestoreReopensLastConversation() throws {
        let suite = "ckpt-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let convDir = dir.appendingPathComponent("conversations")

        let first = ChatViewModel(conversationsDirectory: convDir, sessionDefaults: defaults)
        var conversation = Conversation(title: "Keep me")
        conversation.messages = [.user("hello"), .assistant("hi")]
        first.currentConversation = conversation
        first.saveConversation(conversation)
        XCTAssertEqual(defaults.string(forKey: ChatViewModel.lastConversationKey), conversation.id.uuidString)

        let relaunched = ChatViewModel(conversationsDirectory: convDir, sessionDefaults: defaults)
        XCTAssertEqual(relaunched.currentConversation?.id, conversation.id)
        XCTAssertEqual(relaunched.currentConversation?.messages.count, 2)
    }
}
