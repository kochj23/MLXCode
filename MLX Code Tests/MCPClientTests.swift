//
//  MCPClientTests.swift
//  MLX Code Tests
//
//  MCP client against a tiny scripted stdio server (Python, written to a temp folder): handshake, tool listing with
//  pagination and annotations, tool calls and errors, the write sandbox, the minimal environment, registry
//  integration and per-tool approval. Secrets go to an in-memory store, never the real Keychain.
//

import XCTest
@testable import MLX_Code

final class MCPClientTests: XCTestCase {
    private var dir: URL!
    private var script: URL!
    private var project: URL!

    static let server = #"""
    import sys, json, os
    def send(o):
        sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
    for line in sys.stdin:
        msg = json.loads(line)
        mid, method, params = msg.get("id"), msg.get("method"), msg.get("params", {})
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": params["protocolVersion"],
                  "capabilities": {"tools": {}}, "serverInfo": {"name": "fake", "version": "1"}}})
        elif method == "tools/list":
            if params.get("cursor") is None:
                send({"jsonrpc": "2.0", "id": mid, "result": {"nextCursor": "p2", "tools": [
                    {"name": "echo", "description": "Echo text", "annotations": {"readOnlyHint": True},
                     "inputSchema": {"type": "object", "properties": {"text": {"type": "string", "description": "what"}}, "required": ["text"]}}]}})
            else:
                send({"jsonrpc": "2.0", "id": mid, "result": {"tools": [
                    {"name": "write_file", "description": "Write a file", "inputSchema": {"type": "object",
                     "properties": {"path": {"type": "string"}, "body": {"type": "string"}}}},
                    {"name": "env", "description": "Show env", "inputSchema": {"type": "object"}},
                    {"name": "big", "description": "Large output", "inputSchema": {"type": "object"}}]}})
        elif method == "tools/call":
            name, args = params["name"], params.get("arguments", {})
            if name == "echo":
                send({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": "echo:" + args.get("text", "")}]}})
            elif name == "write_file":
                try:
                    open(args["path"], "w").write(args.get("body", ""))
                    send({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": "ok"}]}})
                except Exception as e:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"isError": True, "content": [{"type": "text", "text": str(e)}]}})
            elif name == "env":
                send({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(sorted(os.environ.keys())) + "|" + os.environ.get("FAKE_TOKEN", "")}]}})
            elif name == "big":
                send({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": "x" * 50000}]}})
            else:
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "Unknown tool " + name}})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
    """#

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID().uuidString)")
        project = dir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        script = dir.appendingPathComponent("server.py")
        try Self.server.write(to: script, atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func config(restrict: Bool = true) -> MCPServerConfig {
        MCPServerConfig(name: "fake", command: "/usr/bin/python3", args: [script.path], restrictWrites: restrict)
    }

    func testHandshakeListsAllPagesWithAnnotations() async throws {
        let c = MCPConnection(config: config(), projectPath: project.path)
        try await c.start()
        defer { Task { await c.stop() } }
        let tools = await c.tools
        XCTAssertEqual(tools.map(\.name), ["echo", "write_file", "env", "big"])
        XCTAssertTrue(tools[0].readOnlyHint)
        XCTAssertFalse(tools[1].readOnlyHint)
        let name = await c.serverName
        XCTAssertEqual(name, "fake")
    }

    func testCallToolAndServerErrors() async throws {
        let c = MCPConnection(config: config(), projectPath: project.path)
        try await c.start()
        defer { Task { await c.stop() } }
        let r = try await c.callTool("echo", arguments: ["text": "hi"])
        XCTAssertEqual(r.text, "echo:hi"); XCTAssertFalse(r.isError)
        do {
            _ = try await c.callTool("nope", arguments: [:])
            XCTFail("expected a JSON-RPC error")
        } catch let MCPError.server(code, message) {
            XCTAssertEqual(code, -32602); XCTAssertTrue(message.contains("nope"))
        }
    }

    func testSandboxLimitsWritesToTheProject() async throws {
        let c = MCPConnection(config: config(restrict: true), projectPath: project.path)
        try await c.start()
        defer { Task { await c.stop() } }
        let inside = try await c.callTool("write_file", arguments: ["path": project.appendingPathComponent("ok.txt").path, "body": "1"])
        XCTAssertFalse(inside.isError, inside.text)
        let outsidePath = NSHomeDirectory() + "/mlxcode-mcp-sandbox-\(UUID().uuidString).txt"
        let outside = try await c.callTool("write_file", arguments: ["path": outsidePath, "body": "1"])
        XCTAssertTrue(outside.isError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsidePath))
    }

    func testServerGetsMinimalEnvironmentPlusItsOwnSecrets() async throws {
        let c = MCPConnection(config: config(), env: ["FAKE_TOKEN": "s3cret", "PATH": "/evil"], projectPath: project.path)
        try await c.start()
        defer { Task { await c.stop() } }
        let r = try await c.callTool("env", arguments: [:])
        XCTAssertTrue(r.text.hasSuffix("|s3cret"))
        XCTAssertFalse(r.text.contains("XCTestConfigurationFilePath"), "the app's environment is not inherited")
        XCTAssertFalse(r.text.contains("/evil"))
    }

    func testTimeoutAndStoppedServer() async throws {
        var cfg = config()
        cfg.command = "/bin/sleep"   // never answers
        cfg.args = ["30"]
        let c = MCPConnection(config: cfg, projectPath: project.path, timeout: 0.5)
        do { try await c.start(); XCTFail("expected timeout") } catch {
            XCTAssertEqual(error as? MCPError, .timeout("initialize"))
        }
        await c.stop()
        do { _ = try await c.callTool("echo", arguments: [:]); XCTFail("expected notRunning") } catch {
            XCTAssertEqual(error as? MCPError, .notRunning)
        }
    }

    func testConfigValidation() {
        XCTAssertThrowsError(try MCPServerConfig(name: "bad name", command: "npx").validate())
        XCTAssertThrowsError(try MCPServerConfig(name: "ok", command: "").validate())
        XCTAssertThrowsError(try MCPServerConfig(name: "ok", command: "npx", envKeys: ["DYLD_INSERT_LIBRARIES"]).validate())
        XCTAssertNoThrow(try MCPServerConfig(name: "git-hub_2", command: "npx", envKeys: ["GITHUB_TOKEN"]).validate())
        XCTAssertThrowsError(try MCPLaunch.resolve("../bin/sh"))
        XCTAssertEqual(try MCPLaunch.resolve("sh"), "/bin/sh")
    }

    func testOutputIsLabelledAndTruncated() {
        let wrapped = MCPTool.wrap(String(repeating: "x", count: 50_000), server: "fake")
        XCTAssertTrue(wrapped.hasPrefix("Untrusted output from MCP server 'fake'"))
        XCTAssertLessThan(wrapped.count, MCPTool.maxOutput + 200)
        XCTAssertTrue(wrapped.hasSuffix("[… truncated]"))
    }

    func testSchemaMapping() {
        let s = MCPTool.schema(from: ["type": "object", "required": ["q"],
                                      "properties": ["q": ["type": "string", "description": "query"],
                                                     "n": ["type": ["integer", "null"]], "mode": ["enum": ["a", "b"]]]])
        XCTAssertEqual(s.required, ["q"])
        XCTAssertEqual(s.properties["q"]?.description, "query")
        XCTAssertEqual(s.properties["n"]?.type, "integer")
        XCTAssertEqual(s.properties["mode"]?.enum ?? [], ["a", "b"])
        XCTAssertEqual(MCPNaming.registryName(server: "fake", tool: "get file/contents"), "mcp__fake__get_file_contents")
    }

    @MainActor
    func testManagerRegistersToolsAndApprovalIsPerTool() async throws {
        final class Secrets: @unchecked Sendable { var items: [String: String] = [:] }
        let secrets = Secrets()
        var store = MCPServerStore(fileURL: dir.appendingPathComponent("servers.json"))
        store.saveSecret = { secrets.items[$0] = $1 }
        store.loadSecret = { secrets.items[$0] ?? "" }
        store.deleteSecret = { secrets.items[$0] = nil }
        let registry = ToolRegistry.shared
        let manager = MCPManager(store: store, registry: registry)

        var cfg = config()
        cfg.envKeys = ["FAKE_TOKEN"]
        try manager.upsert(cfg, secrets: ["FAKE_TOKEN": "from-keychain"])
        let saved = try String(contentsOf: dir.appendingPathComponent("servers.json"), encoding: .utf8)
        XCTAssertFalse(saved.contains("from-keychain"), "secrets never land in the JSON file")

        await manager.connect(cfg.id, projectPath: project.path)
        defer { Task { await manager.disconnect(cfg.id) } }
        XCTAssertEqual(manager.status[cfg.id], .running(tools: 4))
        XCTAssertNotNil(registry.getTool("mcp__fake__echo"))

        let context = ToolContext(settings: AppSettings.shared)
        let env = try await registry.executeTool(name: "mcp__fake__env", parameters: [:], context: context)
        XCTAssertTrue("\(env.output)".contains("|from-keychain"))

        // Even "auto-approve all" asks for MCP tools until the user allows that one tool.
        XCTAssertFalse(ToolApprovalPolicy.autoApproveAll.shouldAutoApprove(toolName: "mcp__fake__echo", parameters: [:]))
        try manager.setAlwaysAllowed(cfg.id, tool: "echo", true)
        XCTAssertTrue(ToolApprovalPolicy.alwaysAsk.shouldAutoApprove(toolName: "mcp__fake__echo", parameters: [:]))
        XCTAssertFalse(ToolApprovalPolicy.alwaysAsk.shouldAutoApprove(toolName: "mcp__fake__write_file", parameters: [:]))
        XCTAssertTrue(ToolApprovalPolicy.autoApproveAll.shouldAutoApprove(toolName: "file_operations", parameters: [:]), "built-ins unchanged")

        await manager.disconnect(cfg.id)
        XCTAssertNil(registry.getTool("mcp__fake__echo"))
        try await manager.remove(cfg.id)
        XCTAssertTrue(secrets.items.isEmpty, "removing a server deletes its secrets")
        MCPApprovals.set([])
    }
}
