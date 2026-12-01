//
//  MCPClient.swift
//  MLX Code
//
//  A small Model Context Protocol client (stdio transport, tools): starts a configured server as a child process,
//  does the initialize handshake, lists its tools and calls them over newline-delimited JSON-RPC 2.0.
//
//  MCP servers are untrusted:
//  - they run with a minimal environment (PATH, HOME, TMPDIR + the variables configured for that server, whose
//    values live in the Keychain), and by default under sandbox-exec with file writes limited to the project
//    folder, the system temp folder and package caches;
//  - every message is size-limited, every request has a timeout, stderr is drained but never logged;
//  - tool output is truncated and handed to the model labelled as untrusted;
//  - their tools always need the user's approval unless the user marked that one tool "always allow".
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

enum MCPError: LocalizedError, Equatable {
    case invalidConfig(String)
    case launchFailed(String)
    case notRunning
    case timeout(String)
    case protocolError(String)
    case server(code: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidConfig(let s): return "MCP server configuration: \(s)"
        case .launchFailed(let s): return "Could not start the MCP server: \(s)"
        case .notRunning: return "The MCP server is not running."
        case .timeout(let m): return "The MCP server did not answer \(m) in time."
        case .protocolError(let s): return "MCP protocol error: \(s)"
        case .server(let code, let message): return "MCP server error \(code): \(message)"
        }
    }
}

/// A tool advertised by a server.
struct MCPToolInfo: Equatable, @unchecked Sendable {
    let name: String
    let description: String
    /// JSON Schema of the arguments (as decoded JSON).
    let inputSchema: [String: Any]
    let readOnlyHint: Bool
    let destructiveHint: Bool

    static func == (a: MCPToolInfo, b: MCPToolInfo) -> Bool {
        a.name == b.name && a.description == b.description && a.readOnlyHint == b.readOnlyHint && a.destructiveHint == b.destructiveHint
    }
}

/// A configured server. Non-secret; environment values are stored in the Keychain under `envKeys`.
struct MCPServerConfig: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var command: String
    var args: [String] = []
    /// Names of environment variables passed to the server (values in the Keychain).
    var envKeys: [String] = []
    /// Run under sandbox-exec with file writes limited to the project, temp and package caches.
    var restrictWrites = true
    var enabled = true
    /// Tools (by MCP tool name) the user allowed to run without asking each time.
    var alwaysAllowed: Set<String> = []

    static func validName(_ s: String) -> Bool {
        s.range(of: #"^[A-Za-z0-9_-]{1,32}$"#, options: .regularExpression) != nil
    }

    static func validEnvKey(_ s: String) -> Bool {
        s.range(of: #"^[A-Za-z_][A-Za-z0-9_]{0,63}$"#, options: .regularExpression) != nil
            && !["PATH", "HOME", "TMPDIR", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH"].contains(s)
    }

    func validate() throws {
        guard Self.validName(name) else { throw MCPError.invalidConfig("name must be 1-32 letters, digits, '-' or '_'") }
        guard !command.trimmingCharacters(in: .whitespaces).isEmpty, !command.contains("\0") else { throw MCPError.invalidConfig("command is empty") }
        guard args.allSatisfy({ !$0.contains("\0") }) else { throw MCPError.invalidConfig("arguments contain NUL") }
        guard envKeys.allSatisfy(Self.validEnvKey) else { throw MCPError.invalidConfig("invalid environment variable name") }
    }
}

enum MCPLaunch {
    static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    /// Resolves a bare command name on `searchPath` (+ ~/.local/bin); absolute paths must exist and be executable.
    static func resolve(_ command: String, home: String = NSHomeDirectory()) throws -> String {
        let fm = FileManager.default
        if command.hasPrefix("/") {
            guard fm.isExecutableFile(atPath: command) else { throw MCPError.launchFailed("\(command) is not executable") }
            return command
        }
        guard !command.contains("/") else { throw MCPError.invalidConfig("use an absolute path or a bare command name") }
        for dir in (searchPath + ":\(home)/.local/bin").split(separator: ":") {
            let candidate = "\(dir)/\(command)"
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        throw MCPError.launchFailed("\(command) not found on PATH")
    }

    /// The environment a server gets: nothing inherited from the app except the basics.
    static func environment(extra: [String: String], home: String = NSHomeDirectory()) -> [String: String] {
        var env = ["PATH": searchPath + ":\(home)/.local/bin", "HOME": home, "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
        for (k, v) in extra where MCPServerConfig.validEnvKey(k) { env[k] = v }
        return env
    }

    /// SBPL profile: everything allowed except file writes, which are limited to `writable` folders.
    static func sandboxProfile(writable: [String]) -> String {
        func quote(_ p: String) -> String { "\"" + p.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let allowed = writable.map { "(subpath \(quote($0)))" }.joined(separator: " ")
        return """
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write* \(allowed) (literal "/dev/null") (literal "/dev/stdout") (literal "/dev/stderr") (regex "^/dev/tty") (regex "^/dev/fd/"))
        """
    }

    /// Folders a restricted server may write: the project, temp folders and common package-manager caches.
    static func writableFolders(project: String?, home: String = NSHomeDirectory()) -> [String] {
        var out = [NSTemporaryDirectory(), "/private/tmp", "/private/var/folders",
                   "\(home)/.npm", "\(home)/.cache", "\(home)/Library/Caches"]
        if let project, !project.isEmpty { out.append((project as NSString).expandingTildeInPath) }
        return out.map(realPath)
    }

    /// The kernel's path (keeps /private/…; Foundation's symlink resolution strips it, and the sandbox needs it).
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// One running server.
actor MCPConnection {
    static let protocolVersion = "2025-06-18"
    static let maxMessageBytes = 4 * 1024 * 1024

    let config: MCPServerConfig
    private let env: [String: String]
    private let projectPath: String?
    private let timeout: TimeInterval

    private var process: Process?
    private var stdin: FileHandle?
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var buffer = Data()
    private var reader: Task<Void, Never>?
    private(set) var serverName: String?
    private(set) var tools: [MCPToolInfo] = []

    init(config: MCPServerConfig, env: [String: String] = [:], projectPath: String?, timeout: TimeInterval = 30) {
        self.config = config
        self.env = env
        self.projectPath = projectPath
        self.timeout = timeout
    }

    var isRunning: Bool { process?.isRunning ?? false }

    // MARK: Lifecycle

    func start() async throws {
        try config.validate()
        let executable = try MCPLaunch.resolve(config.command)
        let p = Process()
        if config.restrictWrites {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            p.arguments = ["-p", MCPLaunch.sandboxProfile(writable: MCPLaunch.writableFolders(project: projectPath)), executable] + config.args
        } else {
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = config.args
        }
        p.environment = MCPLaunch.environment(extra: env)
        if let projectPath, FileManager.default.fileExists(atPath: projectPath) {
            p.currentDirectoryURL = URL(fileURLWithPath: projectPath)
        } else {
            p.currentDirectoryURL = FileManager.default.temporaryDirectory
        }
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        // Chunks go through one ordered stream so messages are reassembled in the order they arrived.
        let (chunks, sink) = AsyncStream<Data>.makeStream()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; sink.finish() } else { sink.yield(data) }
        }
        reader = Task { [weak self] in
            for await data in chunks { await self?.receive(data) }
        }
        // Drain stderr so the server never blocks on it; its content is not logged (it may echo secrets).
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        p.terminationHandler = { [weak self] _ in Task { await self?.failAll(MCPError.notRunning) } }
        do { try p.run() } catch { throw MCPError.launchFailed(error.localizedDescription) }
        process = p
        stdin = inPipe.fileHandleForWriting
        // A server that exits must not take MLX Code down with SIGPIPE on the next write.
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let result = try await request("initialize", params: [
            "protocolVersion": Self.protocolVersion,
            "capabilities": [String: Any](),
            "clientInfo": ["name": "MLX Code", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"],
        ])
        serverName = (result["serverInfo"] as? [String: Any])?["name"] as? String
        try notify("notifications/initialized")
        tools = try await listTools()
    }

    func stop() {
        stdin = nil
        reader?.cancel()
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        failAll(MCPError.notRunning)
    }

    // MARK: Tools

    func listTools() async throws -> [MCPToolInfo] {
        var out: [MCPToolInfo] = []
        var cursor: String?
        repeat {
            var params: [String: Any] = [:]
            if let cursor { params["cursor"] = cursor }
            let result = try await request("tools/list", params: params)
            for t in result["tools"] as? [[String: Any]] ?? [] {
                guard let name = t["name"] as? String, !name.isEmpty, name.count <= 64 else { continue }
                let annotations = t["annotations"] as? [String: Any] ?? [:]
                out.append(MCPToolInfo(name: name,
                                       description: String((t["description"] as? String ?? "").prefix(1000)),
                                       inputSchema: t["inputSchema"] as? [String: Any] ?? ["type": "object"],
                                       readOnlyHint: annotations["readOnlyHint"] as? Bool ?? false,
                                       destructiveHint: annotations["destructiveHint"] as? Bool ?? true))
            }
            cursor = result["nextCursor"] as? String
        } while cursor != nil && out.count < 500
        return out
    }

    /// Calls a tool; returns its text content and whether the server flagged it as an error.
    func callTool(_ name: String, arguments: [String: Any]) async throws -> (text: String, isError: Bool) {
        let result = try await request("tools/call", params: ["name": name, "arguments": arguments])
        let parts = (result["content"] as? [[String: Any]] ?? []).map { item -> String in
            switch item["type"] as? String {
            case "text": return item["text"] as? String ?? ""
            case "image", "audio": return "[\(item["type"] as? String ?? "binary") content omitted]"
            case "resource", "resource_link":
                let r = item["resource"] as? [String: Any] ?? item
                return (r["text"] as? String) ?? "[resource \(r["uri"] as? String ?? "")]"
            default: return ""
            }
        }
        var text = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        if text.isEmpty, let structured = result["structuredContent"],
           let data = try? JSONSerialization.data(withJSONObject: structured), let s = String(data: data, encoding: .utf8) {
            text = s
        }
        return (text, result["isError"] as? Bool ?? false)
    }

    // MARK: JSON-RPC

    private func send(_ object: [String: Any]) throws {
        guard let stdin, isRunning else { throw MCPError.notRunning }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try stdin.write(contentsOf: data)
    }

    private func notify(_ method: String) throws {
        try send(["jsonrpc": "2.0", "method": method])
    }

    func request(_ method: String, params: [String: Any]) async throws -> [String: Any] {
        let id = nextID
        nextID += 1
        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let seconds = timeout
        let timer = Task { [weak self] in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            await self?.fail(id, MCPError.timeout(method))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do { try send(message) } catch { fail(id, error) }
        }
    }

    private func fail(_ id: Int, _ error: Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func failAll(_ error: Error) {
        let all = pending
        pending = [:]
        all.values.forEach { $0.resume(throwing: error) }
    }

    private func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            handle(Data(line))
        }
        if buffer.count > Self.maxMessageBytes {
            // A runaway server: drop the partial message and fail what is waiting.
            buffer.removeAll()
            failAll(MCPError.protocolError("message larger than \(Self.maxMessageBytes) bytes"))
        }
    }

    private func handle(_ line: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let id = obj["id"] as? Int, obj["method"] == nil {
            guard let continuation = pending.removeValue(forKey: id) else { return }
            if let err = obj["error"] as? [String: Any] {
                continuation.resume(throwing: MCPError.server(code: err["code"] as? Int ?? -1,
                                                              message: String((err["message"] as? String ?? "").prefix(500))))
            } else {
                continuation.resume(returning: obj["result"] as? [String: Any] ?? [:])
            }
        } else if let id = obj["id"], let method = obj["method"] as? String {
            // Server → client requests (sampling, roots, elicitation…) are not offered by this client.
            if method == "ping" {
                try? send(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
            } else {
                try? send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not supported by MLX Code"]])
            }
        }
        // Notifications (logging, progress, list_changed) are ignored.
    }
}
