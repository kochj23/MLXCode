//
//  ChatViewModel.swift
//  MLX Code
//
//  Created on 2025-11-18.
//  Copyright © 2025. All rights reserved.
//

import Foundation
import Combine
import AppKit
import NovaAIKit

/// Main view model for the chat interface
/// Manages conversation state and MLX model interactions
@MainActor
class ChatViewModel: ObservableObject {
    // MARK: - Published Properties

    /// Current conversation
    @Published var currentConversation: Conversation?

    /// All saved conversations
    @Published var conversations: [Conversation] = []

    /// Current user input
    @Published var userInput: String = ""

    /// Whether the model is currently generating
    @Published var isGenerating: Bool = false

    /// Whether a model is loaded
    @Published var isModelLoaded: Bool = false

    /// Current status message
    @Published var statusMessage: String = "Ready"

    /// Error message to display
    @Published var errorMessage: String?

    /// Progress indicator (0.0 to 1.0)
    @Published var progress: Double = 0.0

    /// Current token count for user input
    @Published var inputTokenCount: Int = 0

    /// Maximum context window size
    @Published var maxTokens: Int = 8192

    /// Tokens per second performance metric
    @Published var tokensPerSecond: Double = 0.0

    /// Total tokens generated in current response
    @Published var currentTokenCount: Int = 0

    /// Whether to show performance metrics in status bar
    @Published var showPerformanceMetrics: Bool = true

    /// Whether we're waiting for the first token (initial thinking phase)
    @Published var isWaitingForFirstToken: Bool = false

    /// Total tokens generated in the entire conversation
    @Published var conversationTotalTokens: Int = 0

    /// Average tokens per second for the conversation
    @Published var conversationAverageTokensPerSecond: Double = 0.0

    /// Pending tool calls awaiting user approval
    @Published var pendingToolCalls: [PendingToolCall] = []

    /// Tool approval policy (default: auto-approve read-only tools)
    @Published var toolApprovalPolicy: ToolApprovalPolicy = .autoApproveRead

    /// Set to open plan mode (from the toolbar or `/plan <task>`); the value is the initial task text.
    @Published var planTask: String?

    // MARK: - Private Properties

    private var cancellables = Set<AnyCancellable>()
    /// Where conversations are persisted. `nil` disables persistence (tests).
    private let conversationsDirectory: URL?
    /// Where the open conversation's id is remembered for session restore (injectable for tests).
    private let sessionDefaults: UserDefaults
    /// Inference backend (MLXService.shared in the app; injectable for tests)
    let inference: MLXService
    /// The in-flight generation. Cancelling it stops token generation in MLXService.
    private(set) var generationTask: Task<String, Error>?
    /// Set by `stopGeneration()`; blocks the agentic tool loop from continuing until
    /// the user starts a new request.
    var stopRequested = false
    /// The app's NovaAIKit instance (injectable for tests).
    var ai: NovaAI = AppAI.shared
    private var streamingMessageId: UUID?
    private var generationStartTime: Date?
    private var tokenCount: Int = 0
    private var repetitionDetector: RepetitionDetector?
    private var conversationStartTime: Date?
    private var totalGenerationTime: TimeInterval = 0.0

    // MARK: - Initialization

    /// Default on-disk location for saved conversations.
    nonisolated static var defaultConversationsDirectory: URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            fatalError("Application Support directory unavailable")
        }
        return appSupport.appendingPathComponent("MLX Code/Conversations", isDirectory: true)
    }

    /// - Parameters:
    ///   - conversationsDirectory: Persistence location; `nil` disables saving/loading.
    ///   - inference: Inference backend.
    init(
        conversationsDirectory: URL? = ChatViewModel.defaultConversationsDirectory,
        inference: MLXService = .shared,
        sessionDefaults: UserDefaults = .standard
    ) {
        self.conversationsDirectory = conversationsDirectory
        self.inference = inference
        self.sessionDefaults = sessionDefaults

        // Create directory if needed
        if let conversationsDirectory {
            try? FileManager.default.createDirectory(at: conversationsDirectory, withIntermediateDirectories: true)
        }

        // Load conversations
        loadConversations()

        // Session restore: reopen the conversation that was open when the app quit.
        if conversationsDirectory != nil, let last = sessionDefaults.string(forKey: Self.lastConversationKey),
           let conversation = conversations.first(where: { $0.id.uuidString == last }) {
            currentConversation = conversation
        }

        // Setup auto-save
        setupAutoSave()

        // Load model status
        Task { [weak self] in
            await self?.updateModelStatus()
        }

        // Observe model selection changes
        setupModelObserver()

        // Observe input changes for token counting
        setupTokenCounter()
    }

    /// Updates model status when the selected model changes in settings.
    /// Debounced by 5 seconds to batch rapid changes.
    private func setupModelObserver() {
        AppSettings.shared.$selectedModel
            .debounce(for: .seconds(5), scheduler: DispatchQueue.main)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { [weak self] in
                    await self?.updateModelStatus()
                }
            }
            .store(in: &cancellables)
    }

    /// Sets up token counter for user input
    private func setupTokenCounter() {
        $userInput
            .sink { [weak self] text in
                self?.inputTokenCount = self?.estimateTokenCount(text) ?? 0
            }
            .store(in: &cancellables)
    }

    /// Estimates token count using word-based heuristic (words * 1.3 + punctuation count).
    /// More accurate for code than the naive chars/4 approach.
    private func estimateTokenCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        let punctuationCount = text.filter { $0.isPunctuation || $0.isSymbol }.count
        return max(1, Int(Double(words) * 1.3) + punctuationCount)
    }

    // MARK: - Public Methods

    /// Sends a message to the model
    func sendMessage() async {
        guard !userInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        // `/plan <task>` opens plan mode (multi-file plan, per-hunk approval) instead of chatting.
        let trimmedInput = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedInput == "/plan" || trimmedInput.hasPrefix("/plan ") {
            planTask = String(trimmedInput.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            userInput = ""
            return
        }

        // Sanitize input
        let sanitizedInput = SecurityUtils.sanitizeUserInput(userInput)

        // Validate input by estimated tokens against model context window
        let estimatedTokens = estimateTokenCount(sanitizedInput)
        let contextWindowSize = AppSettings.shared.selectedModel?.contextWindowSize ?? 8192
        // Reserve 25% of context window for response, allow input up to 75%
        let maxInputTokens = Int(Double(contextWindowSize) * 0.75)
        guard estimatedTokens <= maxInputTokens else {
            errorMessage = "Message is too long. Estimated \(estimatedTokens) tokens exceeds limit of \(maxInputTokens) (75% of \(contextWindowSize) context window)."
            return
        }

        let userMessage = Message.user(sanitizedInput)

        if currentConversation == nil {
            currentConversation = Conversation.new(withFirstMessage: sanitizedInput)

            if toolModeEnabled {
                let systemPrompt = generateSystemPrompt()
                let systemMessage = Message.system(systemPrompt)
                if let conv = currentConversation {
                    var messages = conv.messages
                    messages.insert(systemMessage, at: 0)
                    currentConversation?.messages = messages
                }
            }
        } else {
            currentConversation?.addMessage(userMessage)
        }

        userInput = ""
        stopRequested = false
        await generateResponse()
    }

    func newConversation() {
        if let current = currentConversation, !current.isEmpty {
            saveConversation(current)
        }

        currentConversation = Conversation(title: "New Conversation")
        conversationTotalTokens = 0
        conversationAverageTokensPerSecond = 0.0
        totalGenerationTime = 0.0
        conversationStartTime = Date()
    }

    func loadConversation(_ conversation: Conversation) {
        if let current = currentConversation, !current.isEmpty, current.id != conversation.id {
            saveConversation(current)
        }
        currentConversation = conversation
    }

    func deleteConversation(_ conversation: Conversation) {
        conversations.removeAll { $0.id == conversation.id }
        if let conversationsDirectory {
            let fileURL = conversationsDirectory.appendingPathComponent("\(conversation.id.uuidString).json")
            try? FileManager.default.removeItem(at: fileURL)
        }
        if currentConversation?.id == conversation.id {
            currentConversation = nil
        }
    }

    /// Loads an MLX model
    /// - Parameter model: The model to load
    func loadModel(_ model: MLXModel) async {
        statusMessage = "Loading model..."
        errorMessage = nil

        do {
            try await inference.loadModel(model)
            isModelLoaded = true
            statusMessage = "Model loaded: \(model.name)"
            await attachDraftModel()

            logInfo("Model loaded: \(model.name)", category: "ChatViewModel")
        } catch {
            errorMessage = "Failed to load model: \(error.localizedDescription)"
            isModelLoaded = false
            statusMessage = "Model load failed"

            logError("Failed to load model: \(error.localizedDescription)", category: "ChatViewModel")
        }
    }

    /// Attaches (or detaches) the draft model chosen in Settings for speculative decoding. A draft that can't be
    /// used leaves the main model running alone and says why.
    func attachDraftModel() async {
        let settings = AppSettings.shared
        guard isModelLoaded, let draft = settings.draftModel, draft.isDownloaded else {
            await inference.unloadDraftModel()
            return
        }
        do {
            try await inference.loadDraftModel(draft, numDraftTokens: settings.numDraftTokens)
            statusMessage += " · draft: \(draft.name)"
        } catch {
            statusMessage += " · no speculative decoding"
            errorMessage = error.localizedDescription
            logError("Draft model not attached: \(error.localizedDescription)", category: "ChatViewModel")
        }
    }

    /// Unloads the current model
    func unloadModel() async {
        await inference.unloadModel()
        isModelLoaded = false
        statusMessage = "Model unloaded"

        logInfo("Model unloaded", category: "ChatViewModel")
    }

    /// Continues a generation that was stopped mid-response
    func continueGeneration() {
        var nudge = Message.system("[Continue the response — do not repeat what was already written above]")
        nudge.metadata = ["collapsible": "true", "collapsed": "true"]
        currentConversation?.addMessage(nudge)
        stopRequested = false
        Task { await generateResponse() }
    }

    /// Stops the current generation.
    ///
    /// Cancels the in-flight generation task, which stops token generation inside
    /// MLXService (and mlx-swift-lm) and frees it for the next request. The partial
    /// response is kept, and the agentic tool loop does not continue.
    func stopGeneration() {
        guard isGenerating || generationTask != nil else { return }
        stopRequested = true
        generationTask?.cancel()
        isGenerating = false
        isWaitingForFirstToken = false
        statusMessage = "Generation stopped"
    }

    /// Regenerates the last assistant response
    func regenerateLastResponse() async {
        guard let conversation = currentConversation else {
            LogManager.shared.warning("No conversation to regenerate", category: "Chat")
            return
        }

        // Find the last assistant message
        guard let lastAssistantIndex = conversation.messages.lastIndex(where: { $0.role == .assistant }) else {
            LogManager.shared.warning("No assistant message to regenerate", category: "Chat")
            return
        }

        // Remove the last assistant message
        currentConversation?.messages.remove(at: lastAssistantIndex)

        // Regenerate response
        stopRequested = false
        await generateResponse()
        LogManager.shared.info("Regenerated last response", category: "Chat")
    }

    /// Exports a conversation to JSON
    /// - Parameter conversation: The conversation to export
    /// - Returns: JSON data or nil
    func exportConversation(_ conversation: Conversation) -> Data? {
        return conversation.toJSONData()
    }

    /// Imports a conversation from JSON data
    /// - Parameter data: JSON data to import
    func importConversation(from data: Data) {
        guard let conversation = Conversation.fromJSONData(data) else {
            errorMessage = "Failed to import conversation: Invalid format"
            return
        }

        // Add to conversations list
        conversations.append(conversation)

        // Save to disk
        saveConversation(conversation)

        logInfo("Imported conversation: \(conversation.title)", category: "ChatViewModel")
    }

    // MARK: - Private Methods

    /// Why an in-flight generation was cut short
    private enum EarlyStop {
        /// User pressed Stop
        case user
        /// Repetition / length guard tripped — keep the truncated response
        case limit
    }

    /// Generates a response from the model
    func generateResponse() async {
        guard let conversation = currentConversation else { return }

        // The user pressed Stop: don't let the agentic loop start another turn.
        guard !stopRequested else { return }

        // Chat runs in-process (MLX backend: native streaming, tool specs, Stop) or through NovaAIKit (Auto and
        // every HTTP backend). AI off: answer with a notice, send nothing.
        let ai = self.ai
        let inProcess = AppAI.usesInProcessMLX(ai)
        guard ai.isEnabled else {
            currentConversation?.addMessage(Message.assistant(AppAI.disabledNotice))
            statusMessage = "AI is off"
            if let conversation = currentConversation { saveConversation(conversation) }
            return
        }

        guard isModelLoaded || !inProcess else {
            errorMessage = "No model is loaded. Please load a model first, or pick another backend in Settings › AI."
            return
        }

        // Make sure any previous generation has fully wound down so MLXService is free.
        if let previous = generationTask {
            previous.cancel()
            _ = try? await previous.value
        }

        isGenerating = true
        isWaitingForFirstToken = true
        statusMessage = "Preparing response..."
        errorMessage = nil

        // Reset performance metrics
        tokenCount = 0
        currentTokenCount = 0
        tokensPerSecond = 0.0
        generationStartTime = Date()

        // Initialize repetition detector
        repetitionDetector = RepetitionDetector(
            minPatternLength: 15,
            maxPatternLength: 300,
            repetitionThreshold: 3,
            maxBufferSize: 2000
        )

        // Create placeholder assistant message
        let assistantMessage = Message.assistant("")
        streamingMessageId = assistantMessage.id
        currentConversation?.addMessage(assistantMessage)

        var accumulatedResponse = ""
        var shouldStopGeneration = false
        var earlyStop: EarlyStop?

        do {
            // Build context budget from loaded model
            let selectedModel = AppSettings.shared.selectedModel
            let daemonContextWindow = await inference.loadedModelContextWindow
            let budget = ContextBudget.forModel(selectedModel, daemonContextWindow: daemonContextWindow)

            // Assemble optimized context within budget
            let systemPrompt = generateSystemPrompt()
            let optimizedMessages = await ContextManager.shared.assembleContext(
                messages: conversation.messages,
                systemPrompt: systemPrompt,
                projectPath: AppSettings.shared.projectPath,
                budget: budget
            )

            // Native tool calling: advertise the registry's tools to the chat template.
            let toolSpecs = toolModeEnabled ? ToolSpecBuilder.specs(for: toolRegistry.getAllTools()) : nil

            // Shared streaming token handler. Used by both the single-model MLX
            // path and the multi-model load-balanced path so behavior is identical.
            let streamHandler: (String) -> Void = { [weak self] token in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }

                    // Check if we should stop generation
                    guard !shouldStopGeneration, earlyStop == nil else { return }

                    // First token received - update status
                    if self.isWaitingForFirstToken {
                        self.isWaitingForFirstToken = false
                        self.statusMessage = "Generating..."
                    }

                    accumulatedResponse += token

                    // Update token count
                    self.tokenCount += 1
                    self.currentTokenCount = self.tokenCount

                    // Calculate tokens per second
                    if let startTime = self.generationStartTime {
                        let elapsed = Date().timeIntervalSince(startTime)
                        if elapsed > 0 {
                            self.tokensPerSecond = Double(self.tokenCount) / elapsed
                        }
                    }

                    // Check for repetition
                    if let detector = self.repetitionDetector {
                        let hasRepetition = detector.addToken(token)
                        let hasExcessiveRepetition = detector.detectExcessiveRepetition()

                        if hasRepetition || hasExcessiveRepetition {
                            shouldStopGeneration = true

                            if accumulatedResponse.count > 500 {
                                let keepLength = Int(Double(accumulatedResponse.count) * 0.8)
                                let truncateIndex = accumulatedResponse.index(accumulatedResponse.startIndex, offsetBy: keepLength)
                                accumulatedResponse = String(accumulatedResponse[..<truncateIndex])
                                accumulatedResponse += "\n\n[Response truncated due to repetition detection]"
                            }
                        }
                    }

                    // Check for maximum length
                    if accumulatedResponse.count > ChatViewModel.maxResponseLength {
                        shouldStopGeneration = true
                        accumulatedResponse += "\n\n[Response truncated: maximum length reached]"
                    }

                    // Check for maximum token count
                    if self.tokenCount > ChatViewModel.maxResponseTokens {
                        shouldStopGeneration = true
                        accumulatedResponse += "\n\n[Response truncated: maximum tokens reached]"
                    }

                    // A guard tripped: actually stop the model instead of discarding tokens.
                    if shouldStopGeneration {
                        logWarning("⚠️ Stopping generation due to repetition/length limit", category: "ChatViewModel")
                        earlyStop = .limit
                        self.generationTask?.cancel()
                    }

                    // Update the message content
                    if let messageId = self.streamingMessageId,
                       let index = self.currentConversation?.messages.firstIndex(where: { $0.id == messageId }) {
                        self.currentConversation?.messages[index].content = accumulatedResponse
                    }
                }
            }

            // Get response. MLX backend: the in-process engine with real token streaming and native tool specs.
            // Any other backend (or Auto): NovaAIKit streams the reply with failover, timeouts and retries; tool
            // calls still work through the text `<tool>` protocol parsed from the reply.
            //
            // Runs in a stored Task so Stop can cancel it (cancellation propagates into MLXService, which ends
            // the mlx-swift-lm token stream, or into NovaAIKit, which closes the HTTP stream).
            let inference = self.inference
            let parameters = selectedModel?.parameters ?? ModelParameters()
            let request = NovaAIRequest(messages: AppAI.novaMessages(optimizedMessages),
                                        temperature: parameters.temperature, maxTokens: parameters.maxTokens)
            let task = Task<String, Error> { @MainActor in
                if inProcess {
                    return try await inference.chatCompletion(
                        messages: optimizedMessages,
                        parameters: selectedModel?.parameters,
                        tools: toolSpecs,
                        streamHandler: streamHandler
                    )
                }
                var text = ""
                for try await delta in ai.stream(request) {
                    text += delta
                    streamHandler(delta)
                }
                return text
            }
            generationTask = task

            let response: String
            do {
                response = try await task.value
            } catch is CancellationError {
                if stopRequested { earlyStop = .user }
                guard earlyStop == .limit else { throw CancellationError() }
                // Repetition/length guard: keep the truncated text as the final answer.
                response = accumulatedResponse
            }
            generationTask = nil

            // A Stop that raced with normal completion still counts as a stop.
            if stopRequested { throw CancellationError() }

            // Update final message
            if let messageId = streamingMessageId,
               let index = currentConversation?.messages.firstIndex(where: { $0.id == messageId }) {
                currentConversation?.messages[index].content = response
            }

            isGenerating = false
            isWaitingForFirstToken = false
            statusMessage = "Ready"
            streamingMessageId = nil

            // In-process MLX reports exact decode speed (and draft acceptance when speculative decoding is on).
            if inProcess, let stats = await inference.lastGenerationStats, stats.generatedTokens > 0 {
                tokensPerSecond = stats.tokensPerSecond
                if let rate = stats.acceptanceRate {
                    statusMessage = String(format: "Ready · %.1f tok/s · %.0f%% of drafted tokens accepted", stats.tokensPerSecond, rate * 100)
                }
            }

            // Update conversation totals
            if let startTime = generationStartTime {
                let elapsed = Date().timeIntervalSince(startTime)
                totalGenerationTime += elapsed
                conversationTotalTokens += tokenCount

                // Calculate average tokens per second for conversation
                if totalGenerationTime > 0 {
                    conversationAverageTokensPerSecond = Double(conversationTotalTokens) / totalGenerationTime
                }
            }

            // Save conversation
            if let conversation = currentConversation {
                saveConversation(conversation)
            }

            logInfo("Response generated successfully", category: "ChatViewModel")

            // Check for tool calls and execute them if tools are enabled
            if toolModeEnabled && containsToolCalls(response) {
                logInfo("🔧 Tool calls detected in response", category: "ChatViewModel")
                await handleToolCallsInResponse(response)
            }
        } catch is CancellationError {
            // User pressed Stop: keep whatever was streamed so far.
            generationTask = nil
            isGenerating = false
            isWaitingForFirstToken = false
            statusMessage = "Generation stopped"

            if let messageId = streamingMessageId,
               let index = currentConversation?.messages.firstIndex(where: { $0.id == messageId }) {
                if accumulatedResponse.isEmpty {
                    currentConversation?.messages.remove(at: index)
                } else {
                    currentConversation?.messages[index].content = accumulatedResponse
                }
            }
            streamingMessageId = nil

            if let conversation = currentConversation {
                saveConversation(conversation)
            }
            logInfo("Generation stopped by user", category: "ChatViewModel")
        } catch {
            generationTask = nil
            errorMessage = "Failed to generate response: \(error.localizedDescription)"
            isGenerating = false
            isWaitingForFirstToken = false
            statusMessage = "Generation failed"

            // Keep the transcript usable: the reply slot shows why it failed (key-free NovaAIKit description).
            if let messageId = streamingMessageId,
               let index = currentConversation?.messages.firstIndex(where: { $0.id == messageId }) {
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                let partial = accumulatedResponse.isEmpty ? "" : accumulatedResponse + "\n\n"
                currentConversation?.messages[index].content = partial + "⚠️ No reply: \(reason)"
            }
            streamingMessageId = nil

            logError("Failed to generate response: \(error.localizedDescription)", category: "ChatViewModel")
        }
    }

    /// Updates the model loaded status and syncs the context window size
    private func updateModelStatus() async {
        isModelLoaded = await inference.isLoaded()

        if let model = await inference.getCurrentModel() {
            statusMessage = "Model loaded: \(model.name)"
        } else {
            statusMessage = "No model loaded"
        }

        // Sync actual context window from the loaded model
        if let contextWindow = await inference.loadedModelContextWindow {
            maxTokens = contextWindow
        }
    }

    /// Loads all saved conversations
    private func loadConversations() {
        let fileManager = FileManager.default

        guard let conversationsDirectory,
              let files = try? fileManager.contentsOfDirectory(at: conversationsDirectory, includingPropertiesForKeys: nil) else {
            return
        }

        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let conversation = Conversation.fromJSONData(data) {
                conversations.append(conversation)
            }
        }

        // Sort by last activity
        conversations.sort { $0.lastActivity > $1.lastActivity }

        logInfo("Loaded \(conversations.count) conversations", category: "ChatViewModel")
    }

    /// Saves a conversation to disk
    /// - Parameter conversation: The conversation to save
    func saveConversation(_ conversation: Conversation) {
        guard conversation.isValid() else {
            logWarning("Attempted to save invalid conversation", category: "ChatViewModel")
            return
        }

        if let data = conversation.toJSONData() {
            if let conversationsDirectory {
                let fileURL = conversationsDirectory.appendingPathComponent("\(conversation.id.uuidString).json")
                try? data.write(to: fileURL)
            }

            // Update in conversations list
            if let index = conversations.firstIndex(where: { $0.id == conversation.id }) {
                conversations[index] = conversation
            } else {
                conversations.append(conversation)
            }

            // Re-sort
            conversations.sort { $0.lastActivity > $1.lastActivity }
        }
    }

    /// Sets up auto-save for current conversation
    static let lastConversationKey = "lastConversationId"

    private func setupAutoSave() {
        // Remember which conversation is open (its id only) for session restore.
        $currentConversation
            .map { $0?.id }
            .removeDuplicates()
            .sink { [weak self] id in
                guard self?.conversationsDirectory != nil else { return }
                self?.sessionDefaults.set(id?.uuidString, forKey: Self.lastConversationKey)
            }
            .store(in: &cancellables)

        // Auto-save when conversation changes
        $currentConversation
            .debounce(for: .seconds(2.0), scheduler: DispatchQueue.main)
            .sink { [weak self] conversation in
                guard let conversation = conversation, !conversation.isEmpty else { return }
                self?.saveConversation(conversation)
            }
            .store(in: &cancellables)
    }

    // MARK: - Logging Helpers

    private func logInfo(_ message: String, category: String) {
        Task {
            LogManager.shared.info(message, category: category)
        }
    }

    private func logWarning(_ message: String, category: String) {
        Task {
            LogManager.shared.warning(message, category: category)
        }
    }

    private func logError(_ message: String, category: String) {
        Task {
            LogManager.shared.error(message, category: category)
        }
    }

    // MARK: - Memory Safety

    deinit {
        cancellables.removeAll()
    }
}

// MARK: - File Operations

extension ChatViewModel {
    /// Reads a file using FileService
    /// - Parameter path: Path to the file
    /// - Returns: File contents
    func readFile(at path: String) async throws -> String {
        return try await FileService.shared.read(path: path)
    }

    /// Writes content to a file
    /// - Parameters:
    ///   - content: Content to write
    ///   - path: Destination path
    func writeFile(content: String, to path: String) async throws {
        try await FileService.shared.write(content: content, to: path)
    }

    /// Searches files with a pattern
    /// - Parameters:
    ///   - pattern: Glob pattern
    ///   - directory: Base directory
    /// - Returns: Matching file paths
    func searchFiles(pattern: String, in directory: String) async throws -> [String] {
        return try await FileService.shared.glob(pattern: pattern, in: directory)
    }
}
