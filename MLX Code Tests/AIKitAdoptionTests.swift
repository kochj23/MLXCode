//
//  AIKitAdoptionTests.swift
//  MLX Code Tests
//
//  MLX Code's NovaAIKit contract, in the 7 categories (unit, security, retry, performance, integration,
//  functional, frame/UI-state). NovaAIKit's own suite covers its transports; these cover the app: the in-process
//  MLX engine as the `mlx` backend, chat routing, AI off, fallbacks, validators, legacy migration.
//  No real network (stub URLProtocol), no real Keychain (memory key store), no real model (mock generator).
//

import XCTest
import SwiftUI
import NovaAIKit
import MLXLMCommon
@testable import MLX_Code

// MARK: - Support

/// Canned HTTP replies; anything not handled fails with "cannot connect".
final class AIStubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status = 200
        var body = Data()
        var error: URLError.Code?
        static func ollama(_ text: String) -> Reply {
            let obj: [String: Any] = ["model": "m", "message": ["role": "assistant", "content": text], "done": true]
            return Reply(body: try! JSONSerialization.data(withJSONObject: obj))
        }
        static func status(_ code: Int) -> Reply { Reply(status: code, body: Data("{}".utf8)) }
        static let refused = Reply(error: .cannotConnectToHost)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest, Int) -> Reply)?
    nonisolated(unsafe) private static var seen: [URLRequest] = []

    static func respond(_ h: (@Sendable (URLRequest, Int) -> Reply)?) {
        lock.lock(); handler = h; seen = []; lock.unlock()
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return seen }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.seen.append(request)
        let n = Self.seen.count
        let h = Self.handler
        Self.lock.unlock()
        let reply = h?(request, n) ?? .refused
        if let e = reply.error {
            client?.urlProtocol(self, didFailWithError: URLError(e))
            return
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [AIStubProtocol.self]
        return URLSession(configuration: c)
    }
}

enum AIKitTestSupport {
    static let ollamaOnly: NovaAISettings = {
        var s = NovaAISettings(backend: .ollama)
        s.setURL("http://ollama.test:11434", for: .ollama)
        return s
    }()

    @MainActor
    static func makeAI(_ settings: NovaAISettings = AppAI.defaultSettings,
                       keys: NovaAIMemoryKeyStore = NovaAIMemoryKeyStore(),
                       localModel: (any NovaAILocalModel)? = nil) -> NovaAI {
        NovaAI(configuration: AppAI.configuration, storage: NovaAIMemoryStorage(settings), keyStore: keys,
               session: AIStubProtocol.session(), sleep: { _ in }, localModel: localModel)
    }

    static func mockService(_ events: [InferenceEvent]) -> (MLXService, MockInferenceGenerator) {
        let mock = MockInferenceGenerator(events: events)
        let model = MLXModel(name: "Mock", path: "/dev/null/mock", isDownloaded: true)
        return (MLXService(generator: mock, model: model, contextWindow: 4096), mock)
    }

    static func defaults() -> UserDefaults {
        let name = "mlxcode-aikit-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    static func sourceRoot() throws -> URL {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MLX Code")
        guard FileManager.default.fileExists(atPath: src.path) else { throw XCTSkip("sources not found") }
        return src
    }

    @MainActor
    static func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }
}

class AIKitTestCase: XCTestCase {
    override func setUp() {
        super.setUp()
        AIStubProtocol.respond(nil)
    }
}

// MARK: - Unit

@MainActor
final class AIKitUnitTests: AIKitTestCase {
    func testKeychainServiceNames() {
        let c = AppAI.configuration
        XCTAssertEqual(c.appID, "mlxcode")
        XCTAssertEqual(c.keychainService(for: .openRouter), "com.jkoch.mlxcode.openrouter")
        XCTAssertEqual(c.keychainService(for: .openAI), "com.jkoch.mlxcode.openai")
        XCTAssertEqual(NovaAIConfiguration.keychainAccount, "apiKey")
    }

    /// Replaces the old `LLMBackendType.allCases.count == 4` check: the full NovaAIKit backend set.
    func testFullBackendSetAndInProcessDefault() {
        XCTAssertEqual(NovaAIBackend.allCases.count, 9)
        for b in [NovaAIBackend.auto, .ollama, .mlx, .tinyLLM, .tinyChat, .openWebUI, .novaGateway, .openRouter, .openAI] {
            XCTAssertTrue(NovaAIBackend.selectable.contains(b), "\(b) must be selectable on macOS")
        }
        XCTAssertEqual(AppAI.defaultSettings.backend, .mlx, "MLX Code starts on its in-process engine")
        XCTAssertTrue(AppAI.defaultSettings.enabled)
        XCTAssertTrue(AppAI.usesInProcessMLX(AIKitTestSupport.makeAI()))
        XCTAssertFalse(AppAI.usesInProcessMLX(AIKitTestSupport.makeAI(NovaAISettings(backend: .auto))))
    }

    func testMessageMappingRoundTrip() {
        let msgs = [Message(role: .system, content: "s"), Message.user("u"), Message.assistant("a")]
        let nova = AppAI.novaMessages(msgs)
        XCTAssertEqual(nova, [.system("s"), .user("u"), .assistant("a")])
        let back = nova.map(AppAI.message(from:))
        XCTAssertEqual(back.map(\.role), [.system, .user, .assistant])
        XCTAssertEqual(back.map(\.content), ["s", "u", "a"])
    }

    func testBuiltInSummary() {
        XCTAssertEqual(AppAI.builtInSummary("Fix the build. Then run tests."), "Fix the build.")
        XCTAssertEqual(AppAI.builtInSummary("  \n "), "(empty message)")
        XCTAssertEqual(AppAI.builtInSummary(String(repeating: "x", count: 500)).count, 160)
        XCTAssertEqual(AppAI.builtInSummary("first line\nsecond line"), "first line")
    }

    func testSummaryValidator() throws {
        XCTAssertThrowsError(try AppAI.summaryValidator("   "))
        XCTAssertEqual(try AppAI.summaryValidator("  Adds a test.  "), "Adds a test.")
        XCTAssertLessThanOrEqual(try AppAI.summaryValidator(String(repeating: "word ", count: 200)).count, 241)
    }
}

// MARK: - Security

@MainActor
final class AIKitSecurityTests: AIKitTestCase {
    /// The v6.4 balancer's OpenRouter key moves to com.jkoch.mlxcode.openrouter; the old item is deleted.
    func testLegacyOpenRouterKeyMigratesAndOldItemIsDeleted() {
        let legacy = NovaAIMemoryKeyStore()
        legacy.write("sk-or-test-not-real", service: AppAI.legacyOpenRouterService, account: "apiKey")
        let keys = NovaAIMemoryKeyStore()
        let ai = AIKitTestSupport.makeAI(keys: keys)
        AppAI.migrateLegacy(ai, defaults: AIKitTestSupport.defaults(), legacyStore: legacy)
        XCTAssertTrue(ai.hasAPIKey(for: .openRouter))
        XCTAssertEqual(keys.read(service: "com.jkoch.mlxcode.openrouter", account: "apiKey"), "sk-or-test-not-real")
        XCTAssertNil(legacy.read(service: AppAI.legacyOpenRouterService, account: "apiKey"), "old item removed")
    }

    /// Plaintext secrets of the removed clouds are deleted from UserDefaults; an OpenAI key moves to the Keychain.
    func testPlaintextDefaultsSecretsAreRemoved() {
        let d = AIKitTestSupport.defaults()
        let plainKey = ["AIBackend", "OpenAI", "Key"].joined(separator: "_")   // the old plaintext key name
        d.set("sk-plain-not-real", forKey: plainKey)
        d.set("google-not-real", forKey: "AIBackend_GoogleCloud_Key")
        let keys = NovaAIMemoryKeyStore()
        let ai = AIKitTestSupport.makeAI(keys: keys)
        AppAI.migrateLegacy(ai, defaults: d, legacyStore: NovaAIMemoryKeyStore())
        XCTAssertNil(d.object(forKey: plainKey))
        XCTAssertNil(d.object(forKey: "AIBackend_GoogleCloud_Key"))
        XCTAssertTrue(ai.hasAPIKey(for: .openAI))
    }

    /// A key is never sent over plain http (refused before any request).
    func testKeyNeverSentOverHTTP() async {
        let keys = NovaAIMemoryKeyStore()
        var s = NovaAISettings(backend: .openRouter)
        s.setURL("http://openrouter.example.test/api/v1", for: .openRouter)
        let ai = AIKitTestSupport.makeAI(s, keys: keys)
        ai.setAPIKey("sk-or-test-not-real", for: .openRouter)
        AIStubProtocol.respond { _, _ in .ollama("should not happen") }
        do {
            _ = try await ai.complete(NovaAIRequest(prompt: "hi"))
            XCTFail("expected insecureTransport")
        } catch {
            XCTAssertEqual(error as? NovaAIError, .insecureTransport("openrouter.example.test"))
        }
        XCTAssertTrue(AIStubProtocol.requests.isEmpty)
    }

    /// A keyed backend without a key sends nothing.
    func testNoKeyNoRequest() async {
        let ai = AIKitTestSupport.makeAI(NovaAISettings(backend: .openAI))
        do { _ = try await ai.complete(NovaAIRequest(prompt: "hi")); XCTFail("expected missingKey") } catch {
            XCTAssertEqual(error as? NovaAIError, .missingKey(.openAI))
        }
        XCTAssertTrue(AIStubProtocol.requests.isEmpty)
    }

    /// No old AI client code or environment keys remain in the app's sources.
    func testNoLegacyAIClientInSources() throws {
        let root = try AIKitTestSupport.sourceRoot()
        let manager = "AIBackend" + "Manager"   // split so this file passes the same source scan
        let banned = [manager, "Ethical" + "AIGuardian", "OPENAI" + "_API_KEY", "LLMBalancer", "OpenRouterProvider",
                      "KeychainStore(", "ModelRegistry.", "/v1/chat/completions"]
        var hits: [String] = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift", let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for b in banned where text.contains(b) {
                if b == manager, !text.replacingOccurrences(of: "migrateFromLegacy" + manager, with: "").contains(b) { continue }
                hits.append("\(url.lastPathComponent): \(b)")
            }
        }
        XCTAssertEqual(hits, [])
    }
}

// MARK: - Retry / failover

@MainActor
final class AIKitRetryTests: AIKitTestCase {
    /// A transient 503 is retried, then succeeds.
    func testTransientErrorIsRetried() async throws {
        AIStubProtocol.respond { _, n in n == 1 ? .status(503) : .ollama("ok after retry") }
        let ai = AIKitTestSupport.makeAI(AIKitTestSupport.ollamaOnly)
        let r = try await ai.complete(NovaAIRequest(prompt: "hi"))
        XCTAssertEqual(r.text, "ok after retry")
        XCTAssertEqual(r.attempts, 2)
    }

    /// Auto: Ollama down → fails over to the in-process MLX engine.
    func testAutoFailsOverToInProcessMLX() async throws {
        AIStubProtocol.respond(nil)   // every HTTP backend refuses
        let (service, mock) = AIKitTestSupport.mockService([.chunk("from MLX")])
        let ai = AIKitTestSupport.makeAI(NovaAISettings(backend: .auto), localModel: AppAI.inProcessMLX(service))
        let r = try await ai.complete(NovaAIRequest(prompt: "hi"))
        XCTAssertEqual(r.backend, .mlx)
        XCTAssertEqual(r.text, "from MLX")
        XCTAssertEqual(mock.requests.count, 1)
    }
}

// MARK: - Performance

@MainActor
final class AIKitPerformanceTests: AIKitTestCase {
    /// Everything down: the summary falls back quickly (no hang).
    func testOfflineFallbackIsFast() async {
        let ai = AIKitTestSupport.makeAI(NovaAISettings(backend: .auto))
        let started = Date()
        let r = await ai.text(NovaAIRequest(prompt: "summarize"), validate: AppAI.summaryValidator) { AppAI.builtInSummary("Hello. World.") }
        XCTAssertFalse(r.isAI)
        XCTAssertEqual(r.value, "Hello.")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testBuiltInSummaryPerformance() {
        let text = String(repeating: "This is a long line of code commentary ", count: 2000)
        measure { for _ in 0..<200 { _ = AppAI.builtInSummary(text) } }
    }
}

// MARK: - Integration

@MainActor
final class AIKitIntegrationTests: AIKitTestCase {
    /// The in-process engine answers through NovaAIKit's `mlx` backend with the request's temperature/max tokens.
    func testInProcessMLXBackend() async throws {
        let (service, mock) = AIKitTestSupport.mockService([.chunk("Hello"), .chunk(" there")])
        let ai = AIKitTestSupport.makeAI(localModel: AppAI.inProcessMLX(service))
        let r = try await ai.complete(NovaAIRequest(prompt: "hi", system: "sys", temperature: 0.3, maxTokens: 77))
        XCTAssertEqual(r.text, "Hello there")
        XCTAssertEqual(r.backend, .mlx)
        XCTAssertEqual(mock.requests.count, 1)
        XCTAssertEqual(mock.requests.first?.parameters.maxTokens, 77)
        let probe = await ai.testConnection(.mlx)
        XCTAssertTrue(probe.reachable)
    }

    /// Chat on a remote backend streams through NovaAIKit into the transcript.
    func testChatViewModelUsesRemoteBackend() async {
        AIStubProtocol.respond { req, _ in
            req.url?.path == "/api/chat" ? .ollama("Remote answer") : .refused
        }
        let (service, mock) = AIKitTestSupport.mockService([.chunk("local")])
        let vm = ChatViewModel(conversationsDirectory: nil, inference: service)
        vm.ai = AIKitTestSupport.makeAI(AIKitTestSupport.ollamaOnly)
        vm.isModelLoaded = false   // no local model needed for a remote backend
        vm.currentConversation = Conversation.new(withFirstMessage: "hello")
        await vm.generateResponse()
        XCTAssertEqual(vm.currentConversation?.messages.last?.content, "Remote answer")
        XCTAssertEqual(mock.requests.count, 0, "in-process engine not used")
        XCTAssertFalse(vm.isGenerating)
        XCTAssertEqual(vm.ai.status.activeBackend, .ollama)
    }
}

// MARK: - Functional

@MainActor
final class AIKitFunctionalTests: AIKitTestCase {
    /// AI off: chat answers with the notice, nothing reaches any model; summaries use the built-in result.
    func testEveryFeatureWorksWithAIOff() async {
        let (service, mock) = AIKitTestSupport.mockService([.chunk("should not run")])
        let ai = AIKitTestSupport.makeAI(NovaAISettings(enabled: false, backend: .mlx), localModel: AppAI.inProcessMLX(service))
        let vm = ChatViewModel(conversationsDirectory: nil, inference: service)
        vm.ai = ai
        vm.isModelLoaded = true
        vm.currentConversation = Conversation.new(withFirstMessage: "hello")
        await vm.generateResponse()
        XCTAssertEqual(vm.currentConversation?.messages.last?.content, AppAI.disabledNotice)
        XCTAssertEqual(mock.requests.count, 0)
        XCTAssertFalse(vm.isGenerating)

        let summary = await ai.text(NovaAIRequest(prompt: "x"), validate: AppAI.summaryValidator) { AppAI.builtInSummary("Done. More.") }
        XCTAssertEqual(summary.value, "Done.")
        XCTAssertEqual(summary.source, .fallback(.disabled))

        do { _ = try await ai.generate(prompt: "x"); XCTFail("expected disabled") } catch {
            XCTAssertEqual(error as? NovaAIError, .disabled)
        }
        XCTAssertEqual(ai.status.state, .off)
    }

    /// Every backend down: the transcript says why and the UI stays usable.
    func testEveryFeatureFallsBackWhenOffline() async {
        let (service, _) = AIKitTestSupport.mockService([])
        let vm = ChatViewModel(conversationsDirectory: nil, inference: service)
        vm.ai = AIKitTestSupport.makeAI(AIKitTestSupport.ollamaOnly)
        vm.currentConversation = Conversation.new(withFirstMessage: "hello")
        await vm.generateResponse()
        let last = vm.currentConversation?.messages.last
        XCTAssertEqual(last?.role, .assistant)
        XCTAssertTrue(last?.content.hasPrefix("⚠️ No reply:") ?? false, last?.content ?? "nil")
        XCTAssertFalse(vm.isGenerating)
        XCTAssertNil(vm.generationTask)
        XCTAssertEqual(vm.ai.status.state, .offline)
    }

    /// The MLX backend without a loaded model asks the user to load one (and sends nothing).
    func testInProcessBackendNeedsLoadedModel() async {
        let (service, mock) = AIKitTestSupport.mockService([.chunk("x")])
        let vm = ChatViewModel(conversationsDirectory: nil, inference: service)
        vm.ai = AIKitTestSupport.makeAI()
        vm.isModelLoaded = false
        vm.currentConversation = Conversation.new(withFirstMessage: "hello")
        await vm.generateResponse()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertEqual(mock.requests.count, 0)
    }

    /// v6.4 balancer toggles migrate once: any toggle on → Auto, custom gateway URL kept, old keys removed.
    func testLegacyBalancerSettingsMigrate() {
        let d = AIKitTestSupport.defaults()
        d.set(true, forKey: "useAllLocalModels")
        d.set("http://nova.example.test:18792", forKey: "novaGatewayURL")
        d.set("Ollama", forKey: "AIBackend_Active")
        let ai = AIKitTestSupport.makeAI()
        AppAI.migrateLegacy(ai, defaults: d, legacyStore: NovaAIMemoryKeyStore())
        XCTAssertEqual(ai.settings.url(for: .novaGateway), "http://nova.example.test:18792")
        XCTAssertNotEqual(ai.settings.backend, .mlx)
        for k in AppAI.LegacyKeys.all { XCTAssertNil(d.object(forKey: k), k) }

        // Once only: a later change is not overwritten.
        ai.settings.backend = .mlx
        d.set(true, forKey: "useNovaGateway")
        AppAI.migrateLegacy(ai, defaults: d, legacyStore: NovaAIMemoryKeyStore())
        XCTAssertEqual(ai.settings.backend, .mlx)
    }

    /// Without legacy toggles the in-process default is kept.
    func testNoLegacySettingsKeepsInProcessDefault() {
        let ai = AIKitTestSupport.makeAI()
        AppAI.migrateLegacy(ai, defaults: AIKitTestSupport.defaults(), legacyStore: NovaAIMemoryKeyStore())
        XCTAssertEqual(ai.settings.backend, .mlx)
        XCTAssertTrue(ai.settings.enabled)
    }
}

// MARK: - Frame / UI state

@MainActor
final class AIKitFrameTests: AIKitTestCase {
    func testSettingsAndStatusViewsRender() {
        let ai = AIKitTestSupport.makeAI()
        let settings = NSHostingView(rootView: NovaAISettingsView(ai: ai, footer: AppAI.settingsFooter).frame(width: 600, height: 500))
        settings.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(settings.fittingSize.width, 0)
        let status = NSHostingView(rootView: NovaAIStatusIndicator(ai: ai, checksOnAppear: false))
        status.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(status.fittingSize.width, 0)
    }

    func testStatusStateFollowsToggle() {
        let ai = AIKitTestSupport.makeAI()
        XCTAssertNotEqual(ai.status.state, .off)
        ai.isEnabled = false
        XCTAssertEqual(ai.status.state, .off)
        XCTAssertNil(ai.status.activeBackend)
        ai.isEnabled = true
        XCTAssertEqual(ai.status.state, .unknown)
    }

    func testChatViewModelDefaultsToSharedAI() {
        let vm = ChatViewModel(conversationsDirectory: nil)
        XCTAssertTrue(vm.ai === AppAI.shared)
        XCTAssertEqual(AppAI.shared.configuration.appID, "mlxcode")
        XCTAssertNotNil(AppAI.shared.localModel, "in-process MLX engine is plugged in")
    }

    func testFooterMentionsFallback() {
        XCTAssertTrue(AppAI.settingsFooter.contains("When AI is off"))
        XCTAssertFalse(AppAI.disabledNotice.isEmpty)
    }
}
