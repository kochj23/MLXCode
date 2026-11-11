//
//  AppAI.swift
//  MLX Code
//
//  The app's one AI object (NovaAIKit 1.0.0). Settings persist in UserDefaults (no secrets); API keys live only in
//  the Keychain under com.jkoch.mlxcode.<backend>.
//
//  MLX Code's own in-process mlx-swift-lm engine (MLXService) is plugged into NovaAIKit's `mlx` backend as the
//  local model, so "MLX (Apple Silicon)" — the default backend — means the model loaded in this app. Every other
//  backend (Auto failover, Ollama, TinyLLM, TinyChat, OpenWebUI, Nova Gateway, OpenRouter, OpenAI) goes through
//  NovaAIKit's engine (timeouts, retries, https-only keys, validation, fallback).
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import NovaAIKit
import NovaAIKitMLX

@MainActor
enum AppAI {
    nonisolated static let appID = "mlxcode"
    nonisolated static let appName = "MLX Code"

    /// MLX Code starts on its own in-process MLX engine (not Auto), exactly like before the migration.
    nonisolated static let defaultSettings = NovaAISettings(backend: .mlx)

    nonisolated static let configuration = NovaAIConfiguration(appID: appID, appName: appName, defaultSettings: defaultSettings)

    static let shared: NovaAI = {
        let ai = NovaAI(configuration: configuration, localModel: inProcessMLX(MLXService.shared))
        AppAI.migrateLegacy(ai)
        return ai
    }()

    /// Footer shown under the AI settings.
    nonisolated static let settingsFooter = "When AI is off, MLX Code sends nothing to any model: chat answers with a short notice, "
        + "and slash commands that need a model say so. Tools, Git/GitHub, Xcode, file and project panels keep working. "
        + "\"MLX (Apple Silicon)\" uses the model loaded in MLX Code (in-process); the other backends are reached over HTTP."

    // MARK: - In-process MLX

    /// Wraps the app's mlx-swift-lm engine as NovaAIKit's `mlx` backend.
    nonisolated static func inProcessMLX(_ service: MLXService) -> NovaAIClosureModel {
        NovaAIClosureModel(
            isAvailable: { await service.isLoaded() },
            complete: { messages, temperature, maxTokens in
                let chat = messages.map(Self.message(from:))
                let parameters = ModelParameters(temperature: temperature, maxTokens: maxTokens)
                return try await service.chatCompletion(messages: chat, parameters: parameters)
            }
        )
    }

    nonisolated static func message(from m: NovaAIMessage) -> Message {
        switch m.role {
        case .system: return Message(role: .system, content: m.content)
        case .user: return Message(role: .user, content: m.content)
        case .assistant: return Message(role: .assistant, content: m.content)
        }
    }

    nonisolated static func novaMessages(_ messages: [Message]) -> [NovaAIMessage] {
        messages.map { m in
            switch m.role {
            case .system: return .system(m.content)
            case .user: return .user(m.content)
            case .assistant: return .assistant(m.content)
            }
        }
    }

    // MARK: - Routing

    /// True when chat should run on the in-process engine with native streaming, tool specs and Stop.
    static func usesInProcessMLX(_ ai: NovaAI) -> Bool {
        ai.settings.backend == .mlx
    }

    /// Shown in the transcript when AI is off.
    nonisolated static let disabledNotice = "AI is off (Settings › AI). MLX Code didn't send this to any model. "
        + "Turn \"Use AI\" on, or keep using tools, slash commands like /search and /index, and the Git, Xcode and project panels."

    /// One-shot generation for slash commands and multi-file operations (throws a readable error when AI is off or
    /// every backend is down).
    static func generate(_ prompt: String, system: String? = nil, maxTokens: Int = 2048) async throws -> String {
        try await shared.complete(NovaAIRequest(prompt: prompt, system: system, temperature: 0.2, maxTokens: maxTokens)).text
    }

    // MARK: - Validators / fallbacks

    /// One-sentence message summary: validated (plain text, one line, ≤ 240 chars), built-in fallback otherwise.
    nonisolated static let summaryValidator: @Sendable (String) throws -> String = { raw in
        let text = NovaAIText.plain(try NovaAI.nonEmpty(raw), max: 240)
        guard !text.isEmpty else { throw NovaAIValidationError("empty summary") }
        return text
    }

    /// Built-in summary: the first sentence (or first 160 characters) of the message.
    nonisolated static func builtInSummary(_ content: String) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "(empty message)" }
        let firstLine = trimmed.components(separatedBy: .newlines).first ?? trimmed
        if let end = firstLine.firstIndex(where: { ".!?".contains($0) }) {
            return String(firstLine[...end].prefix(160))
        }
        return firstLine.count > 160 ? String(firstLine.prefix(157)) + "..." : firstLine
    }

    /// Summarize a message in one sentence (never throws; AI off/down → built-in summary).
    static func summarize(_ content: String) async -> NovaAIResult<String> {
        let prompt = """
        Summarize this message in one concise sentence:

        \(content)

        Focus on the key point or action.
        """
        return await shared.text(NovaAIRequest(prompt: prompt, temperature: 0.2, maxTokens: 120),
                                 validate: summaryValidator) { builtInSummary(content) }
    }
}

// MARK: - Legacy migration (once, at first launch)

extension AppAI {
    /// Old load-balancer toggles (v6.4) and their gateway URL.
    enum LegacyKeys {
        static let useAllLocalModels = "useAllLocalModels"
        static let enableAllFrontierModels = "enableAllFrontierModels"
        static let useNovaGateway = "useNovaGateway"
        static let novaGatewayURL = "novaGatewayURL"
        static let all = [useAllLocalModels, enableAllFrontierModels, useNovaGateway, novaGatewayURL]
        static let marker = "NovaAIKit.mlxcodeBalancerMigrated"
    }

    /// Old Keychain item of the v6.4 balancer (this app's alone).
    nonisolated static let legacyOpenRouterService = "com.jordankoch.mlxcode.openrouter"

    static func migrateLegacy(_ ai: NovaAI, defaults: UserDefaults = .standard, legacyStore: (any NovaAIKeyStore)? = nil) {
        // 3a. Old shared-backend-manager defaults (none expected in MLX Code); also clears obsolete plaintext secrets.
        ai.migrateFromLegacyAIBackendManager(defaults: defaults)

        // 3b. The balancer's OpenRouter key → com.jkoch.mlxcode.openrouter (verified copy, then old item deleted).
        ai.migrateLegacyKey(service: legacyOpenRouterService, account: "apiKey", to: .openRouter,
                            deleteLegacy: true, legacyStore: legacyStore)

        // 3c. The balancer toggles: any toggle on meant "spread across backends" → Auto; keep the gateway URL.
        migrateBalancerToggles(ai, defaults: defaults)
    }

    static func migrateBalancerToggles(_ ai: NovaAI, defaults: UserDefaults) {
        guard !defaults.bool(forKey: LegacyKeys.marker) else { return }
        defaults.set(true, forKey: LegacyKeys.marker)
        let anyOn = [LegacyKeys.useAllLocalModels, LegacyKeys.enableAllFrontierModels, LegacyKeys.useNovaGateway]
            .contains { defaults.bool(forKey: $0) }
        var s = ai.settings
        if let url = defaults.string(forKey: LegacyKeys.novaGatewayURL), !url.isEmpty,
           url != NovaAIBackend.novaGateway.defaultURL {
            s.setURL(url, for: .novaGateway)
        }
        if anyOn, s.backend == .mlx { s.backend = .auto }
        ai.settings = s
        LegacyKeys.all.forEach { defaults.removeObject(forKey: $0) }
    }
}
