//
//  ChatView.swift
//  MLX Code
//
//  Created on 2025-11-18.
//  Copyright © 2025. All rights reserved.
//

import SwiftUI
import NovaAIKit

/// Main chat interface view
struct ChatView: View {
    /// View model for chat logic
    @StateObject private var viewModel = ChatViewModel()

    /// App settings
    @ObservedObject private var settings = AppSettings.shared

    /// Whether settings panel is shown
    @State private var showingSettings = false

    /// Whether conversation list is shown
    @State private var showingConversations = false

    /// Whether Git helper panel is shown
    @State private var showingGitHelper = false

    /// Whether build errors panel is shown
    @State private var showingBuildErrors = false

    /// Whether log viewer panel is shown
    @State private var showingLogViewer = false

    /// Selected right panel tab
    @State private var selectedRightPanel: RightPanelTab = .logs

    /// Whether help viewer is shown
    @State private var showingHelp = false

    /// Current Git status
    @State private var gitStatus: GitStatus?

    /// Current build errors
    @State private var buildErrors: [BuildIssue] = []

    /// Permission error alert
    @State private var showingPermissionAlert = false
    @State private var permissionErrors: [String: String] = [:]

    var body: some View {
        mainView
            .navigationTitle("MLX Code")
            .modifier(SheetsModifier(
                showingSettings: $showingSettings,
                showingGitHelper: $showingGitHelper,
                showingBuildErrors: $showingBuildErrors,
                showingHelp: $showingHelp,
                gitStatus: $gitStatus,
                buildErrors: buildErrors
            ))
            .modifier(AlertsModifier(
                viewModel: viewModel,
                showingPermissionAlert: $showingPermissionAlert,
                permissionErrors: permissionErrors,
                showingSettings: $showingSettings,
                formatPermissionErrors: formatPermissionErrors
            ))
            .modifier(KeyboardShortcutsModifier(viewModel: viewModel))
            .sheet(isPresented: Binding(get: { viewModel.planTask != nil }, set: { if !$0 { viewModel.planTask = nil } })) {
                let root = AppSettings.shared.projectPath ?? AppSettings.shared.workingDirectory
                PlanModeView(session: PlanSession(task: viewModel.planTask ?? "", root: root, retrieve: { query in
                    var seen = Set<String>()
                    return await ProjectIndex.shared.search(query, root: root, limit: 8).map(\.chunk.path).filter { seen.insert($0).inserted }
                }))
            }
            .onAppear {
                checkPermissionsOnStartup()
                Task { await MCPManager.shared.connectEnabled(projectPath: settings.projectPath ?? settings.workingDirectory) }
            }
    }

    private var mainView: some View {
        NavigationSplitView {
            // Sidebar with conversation list
            conversationList
        } detail: {
            // Main chat area with optional log viewer
            HSplitView {
                // Main chat area - wrap entire VStack in ZStack with background
                ZStack {
                    // Glassmorphic background covering ENTIRE window
                    GlassmorphicBackground()

                    VStack(spacing: 0) {
                        // Toolbar
                        toolbar
                            .padding(.top, 8)

                        Divider()

                        // Messages area
                        ZStack {
                            messagesArea

                        // Thinking overlay (shown during initial processing)
                        if viewModel.isWaitingForFirstToken {
                            VStack(spacing: 12) {
                                ProgressView()
                                    .scaleEffect(1.2)
                                Text("Preparing response...")
                                    .font(.system(size: 14, weight: .medium, design: .rounded))
                                    .foregroundColor(ModernColors.textSecondary)
                            }
                            .padding(24)
                            .background(.ultraThinMaterial)
                            .cornerRadius(12)
                            .transition(.opacity)
                        }
                    }

                    Divider()

                    // Input area
                    inputArea

                    // Status bar
                    statusBar
                    }
                    .frame(minWidth: 400)
                }

                // Right panel with tabs
                if showingLogViewer {
                    VStack(spacing: 0) {
                        // Panel tab bar
                        HStack(spacing: 0) {
                            ForEach(RightPanelTab.allCases, id: \.self) { tab in
                                Button(action: { selectedRightPanel = tab }) {
                                    HStack(spacing: 4) {
                                        Image(systemName: tab.icon)
                                            .font(.system(size: 10))
                                        Text(tab.rawValue)
                                            .font(.system(size: 10, weight: selectedRightPanel == tab ? .bold : .medium, design: .rounded))
                                    }
                                    .foregroundColor(selectedRightPanel == tab ? ModernColors.cyan : ModernColors.textTertiary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(selectedRightPanel == tab ? ModernColors.cyan.opacity(0.1) : Color.clear)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .background(Color(white: 0.1))

                        Divider()

                        // Panel content
                        switch selectedRightPanel {
                        case .logs:
                            LogViewerPanel()
                        case .dashboard:
                            ProjectDashboardView()
                        case .build:
                            BuildPanelView()
                        case .github:
                            GitHubPanelView()
                        case .analysis:
                            CodeAnalysisPanelView()
                        }
                    }
                    .frame(minWidth: 350, idealWidth: 450, maxWidth: 700)
                }
            }
            .onChange(of: viewModel.isGenerating) { _, newValue in
                // Auto-open log viewer when generation starts
                if newValue && !showingLogViewer {
                    withAnimation {
                        showingLogViewer = true
                    }
                }
            }
        }
    }

    // MARK: - Computed Properties

    /// Whether the send button should be disabled
    private var sendButtonDisabled: Bool {
        if viewModel.isGenerating {
            return false // Stop button is always enabled
        }
        let hasText = !viewModel.userInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !hasText || !viewModel.isModelLoaded
    }

    /// Color for the send button
    private var sendButtonColor: Color {
        if viewModel.isGenerating { return .red }
        if !viewModel.isModelLoaded { return Color.gray }
        let hasText = !viewModel.userInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasText ? Color.blue : Color.gray
    }

    /// Tooltip for the send button
    private var sendButtonTooltip: String {
        if viewModel.isGenerating { return "Stop generation" }
        if !viewModel.isModelLoaded { return "Load a model first" }
        let hasText = !viewModel.userInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasText ? "Send message (⌘↩)" : "Type a message"
    }

    /// Returns true if the Continue button should be shown on this message.
    /// Only shown on the last assistant message when not currently generating.
    private func shouldShowContinue(_ message: Message, in conversation: Conversation) -> Bool {
        guard message.role == .assistant,
              !message.content.isEmpty,
              !viewModel.isGenerating else { return false }
        return conversation.messages.last(where: { $0.role == .assistant })?.id == message.id
    }

    /// Token usage progress based on conversation total (0.0 to 1.0)
    private var tokenProgress: Double {
        guard viewModel.maxTokens > 0 else { return 0.0 }
        return Double(viewModel.conversationTotalTokens) / Double(viewModel.maxTokens)
    }

    /// Color for the token bar based on usage
    private var tokenBarColor: Color {
        if tokenProgress < 0.5 {
            return .green
        } else if tokenProgress < 0.8 {
            return .orange
        } else {
            return .red
        }
    }

    // MARK: - Subviews

    /// Conversation list sidebar
    private var conversationList: some View {
        List {
            Section {
                Button(action: { viewModel.newConversation() }) {
                    Label("New Conversation", systemImage: "plus.message")
                        .foregroundColor(ModernColors.cyan)
                }
                .buttonStyle(.plain)
            }

            Section {
                ForEach(viewModel.conversations) { conversation in
                    Button(action: { viewModel.loadConversation(conversation) }) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(conversation.title)
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .foregroundColor(ModernColors.textPrimary)
                                .lineLimit(1)

                            Text(conversation.lastMessagePreview)
                                .font(.system(size: 11, design: .rounded))
                                .foregroundColor(ModernColors.textSecondary)
                                .lineLimit(2)
                        }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            viewModel.deleteConversation(conversation)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("Recent")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundColor(ModernColors.textTertiary)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Color.black.opacity(0.2))
        .frame(minWidth: 200)
    }

    /// Toolbar
    private var toolbar: some View {
        HStack(alignment: .center, spacing: 16) {
            // Model selector
            ModelSelectorView()

            // AI backend status (NovaAIKit): dot + active backend; click re-checks
            NovaAIStatusIndicator(ai: AppAI.shared)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .help("AI backend status — change it in Settings › AI")

            Spacer()

            // Status indicator
            HStack(spacing: 8) {
                Circle()
                    .fill(viewModel.isModelLoaded ? ModernColors.statusLow : ModernColors.textTertiary)
                    .frame(width: 8, height: 8)
                    .shadow(color: viewModel.isModelLoaded ? ModernColors.statusLow : .clear, radius: 4)

                Text(viewModel.statusMessage)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundColor(ModernColors.textSecondary)
            }

            Spacer()

            // Plan mode: multi-file plan with per-hunk approval
            Button(action: { viewModel.planTask = "" }) {
                Label("Plan", systemImage: "list.bullet.clipboard")
                    .foregroundColor(ModernColors.textPrimary)
            }
            .buttonStyle(.plain)
            .help("Plan mode: the model proposes a multi-file change; approve it hunk by hunk (also /plan <task>)")

            // Git helper button
            Button(action: {
                Task {
                    await loadGitStatus()
                    showingGitHelper = true
                }
            }) {
                Label("Git", systemImage: "arrow.triangle.branch")
                    .foregroundColor(ModernColors.textPrimary)
            }
            .buttonStyle(.plain)
            .help("Git helper")

            // Build errors button
            if !buildErrors.isEmpty {
                Button(action: { showingBuildErrors = true }) {
                    Label("\(buildErrors.errorCount) errors", systemImage: "exclamationmark.triangle")
                        .foregroundColor(.red)
                }
                .buttonStyle(.plain)
                .help("Show build errors")
            }

            // Panel toggle buttons
            HStack(spacing: 4) {
                panelToggleButton(tab: .dashboard, shortcut: nil)
                panelToggleButton(tab: .build, shortcut: nil)
                panelToggleButton(tab: .github, shortcut: nil)
                panelToggleButton(tab: .analysis, shortcut: nil)
            }

            // Log viewer toggle button
            Button(action: {
                withAnimation {
                    if showingLogViewer && selectedRightPanel == .logs {
                        showingLogViewer = false
                    } else {
                        selectedRightPanel = .logs
                        showingLogViewer = true
                    }
                }
            }) {
                Image(systemName: showingLogViewer && selectedRightPanel == .logs ? "list.bullet.rectangle.fill" : "list.bullet.rectangle")
                    .foregroundColor(showingLogViewer && selectedRightPanel == .logs ? ModernColors.cyan : ModernColors.textPrimary)
            }
            .buttonStyle(.plain)
            .help("Toggle Log Viewer (⌘L)")
            .keyboardShortcut("l", modifiers: .command)

            // Help button
            Button(action: { showingHelp = true }) {
                Image(systemName: "questionmark.circle")
                    .foregroundColor(ModernColors.textPrimary)
            }
            .buttonStyle(.plain)
            .help("Help & Documentation (⌘?)")
            .keyboardShortcut("?", modifiers: .command)

            // Settings button
            Button(action: { showingSettings = true }) {
                Image(systemName: "gear")
                    .foregroundColor(ModernColors.textPrimary)
            }
            .buttonStyle(.plain)
            .help("Settings")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(white: 0.15))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(ModernColors.cyan.opacity(0.3), lineWidth: 1)
                )
        )
    }

    /// Messages display area
    private var messagesArea: some View {
        ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if let conversation = viewModel.currentConversation {
                            ForEach(conversation.messages) { message in
                                MessageRowView(
                                    message: message,
                                    onContinue: shouldShowContinue(message, in: conversation)
                                        ? { viewModel.continueGeneration() } : nil,
                                    onRewind: message.role == .user && !viewModel.isGenerating
                                        ? { viewModel.rewind(to: message) } : nil,
                                    checkpointedFileCount: message.role == .user ? viewModel.checkpointedFiles(for: message).count : 0
                                )
                                .id(message.id)
                            }

                            // Tool approval inline view
                            if !viewModel.pendingToolCalls.isEmpty {
                                ToolApprovalView(
                                    pendingCalls: viewModel.pendingToolCalls,
                                    onApprove: {
                                        Task { await viewModel.approvePendingTools() }
                                    },
                                    onDeny: {
                                        viewModel.denyPendingTools()
                                    }
                                )
                            }
                        } else {
                            // Welcome message - top aligned
                            VStack(alignment: .leading, spacing: 20) {
                                HStack {
                                    Image(systemName: "message.circle.fill")
                                        .font(.system(size: 64))
                                        .foregroundColor(ModernColors.cyan)
                                        .shadow(color: ModernColors.cyan.opacity(0.5), radius: 20)

                                    Spacer()
                                }

                                Text("Welcome to MLX Code")
                                    .modernHeader(size: .large)

                                Text("Start a conversation by typing a message below")
                                    .font(.system(size: 16, design: .rounded))
                                    .foregroundColor(ModernColors.textSecondary)

                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding(40)
                        }
                    }
                    .padding()
                }
                .onChange(of: viewModel.currentConversation?.messages.count) {
                    // Scroll to bottom when new message added
                    if let lastMessage = viewModel.currentConversation?.messages.last {
                        withAnimation {
                            proxy.scrollTo(lastMessage.id, anchor: .bottom)
                        }
                    }
                }
            }
    }

    /// Input area
    private var inputArea: some View {
        VStack(spacing: 8) {
            HStack(alignment: .bottom, spacing: 12) {
                // Text editor with dark background and white text
                TextEditor(text: $viewModel.userInput)
                    .frame(minHeight: 60, maxHeight: 120)
                    .padding(8)
                    .background(Color(white: 0.12))
                    .foregroundColor(ModernColors.textPrimary)
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(ModernColors.cyan.opacity(0.5), lineWidth: 2)
                    )
                    .disabled(viewModel.isGenerating)
                    .onSubmit {
                        // Submit on Enter key
                        if !viewModel.isGenerating && !sendButtonDisabled {
                            Task {
                                await viewModel.sendMessage()
                            }
                        }
                    }

                // Send/Stop button
                Button(action: {
                    if viewModel.isGenerating {
                        viewModel.stopGeneration()
                    } else {
                        Task {
                            await viewModel.sendMessage()
                        }
                    }
                }) {
                    Image(systemName: viewModel.isGenerating ? "stop.fill" : "paperplane.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .background(sendButtonColor)
                        .cornerRadius(22)
                }
                .buttonStyle(.plain)
                .disabled(sendButtonDisabled)
                .keyboardShortcut(.return, modifiers: [.command])
                .help(sendButtonTooltip)
            }

            // Token counter bar
            HStack(spacing: 8) {
                Text("\(viewModel.conversationTotalTokens) / \(viewModel.maxTokens) ctx tokens")
                    .font(.caption)
                    .foregroundColor(.secondary)

                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        // Background
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.gray.opacity(0.2))
                            .frame(height: 4)

                        // Progress bar
                        RoundedRectangle(cornerRadius: 2)
                            .fill(tokenBarColor)
                            .frame(width: min(geometry.size.width * tokenProgress, geometry.size.width), height: 4)
                    }
                }
                .frame(height: 4)
            }
        }
        .padding()
    }

    /// Status bar
    private var statusBar: some View {
        HStack {
            // Message count
            if let conversation = viewModel.currentConversation {
                Text("\(conversation.messageCount) messages")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            // Prominent status message when generating
            if viewModel.isGenerating {
                HStack(spacing: 8) {
                    // Status message with icon
                    if viewModel.isWaitingForFirstToken {
                        Image(systemName: "brain.head.profile")
                            .font(.body)
                            .foregroundColor(.blue)
                        Text("Thinking...")
                            .font(.body)
                            .fontWeight(.semibold)
                            .foregroundColor(.blue)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.body)
                            .foregroundColor(.green)
                        Text("Generating")
                            .font(.body)
                            .fontWeight(.semibold)
                            .foregroundColor(.green)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(viewModel.isWaitingForFirstToken ? Color.blue.opacity(0.1) : Color.green.opacity(0.1))
                )
            }

            // Performance metrics (text-based)
            if viewModel.isGenerating && viewModel.showPerformanceMetrics && !viewModel.isWaitingForFirstToken {
                HStack(spacing: 12) {
                    Text("\(formatTokenCount(viewModel.currentTokenCount)) tokens")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    if viewModel.tokensPerSecond > 0 {
                        Text("\(String(format: "%.0f", viewModel.tokensPerSecond)) t/s")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.green)
                    }
                }
                .padding(.horizontal, 8)
            }

            // Progress indicator
            if viewModel.isGenerating {
                ProgressView()
                    .scaleEffect(0.7)
                    .frame(width: 20, height: 20)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(
            // Enhanced background when generating
            viewModel.isGenerating ?
                Color.blue.opacity(0.05) :
                Color(NSColor.controlBackgroundColor)
        )
        .animation(.easeInOut(duration: 0.3), value: viewModel.isGenerating)
    }

    // MARK: - Panel Toggle

    /// Creates a toolbar button for a right panel tab
    private func panelToggleButton(tab: RightPanelTab, shortcut: KeyEquivalent?) -> some View {
        Button(action: {
            withAnimation {
                if showingLogViewer && selectedRightPanel == tab {
                    showingLogViewer = false
                } else {
                    selectedRightPanel = tab
                    showingLogViewer = true
                }
            }
        }) {
            Image(systemName: showingLogViewer && selectedRightPanel == tab ? "\(tab.icon).fill" : tab.icon)
                .font(.system(size: 12))
                .foregroundColor(showingLogViewer && selectedRightPanel == tab ? ModernColors.cyan : ModernColors.textPrimary)
        }
        .buttonStyle(.plain)
        .help(tab.rawValue)
    }

    // MARK: - Helper Methods

    /// Formats token count with K suffix if large
    private func formatTokenCount(_ count: Int) -> String {
        if count >= 1000 {
            let thousands = Double(count) / 1000.0
            return String(format: "%.1fK", thousands)
        }
        return "\(count)"
    }

    /// Loads Git status for current project
    private func loadGitStatus() async {
        do {
            // Get current working directory (you may want to make this configurable)
            let projectPath = "/Volumes/Data/xcode/MLX Code"
            let status = try await GitService.shared.getStatus(in: projectPath)
            gitStatus = status
        } catch {
            viewModel.errorMessage = "Failed to load Git status: \(error.localizedDescription)"
        }
    }

    /// Parses build output and updates build errors
    /// - Parameter output: xcodebuild output
    func parseBuildOutput(_ output: String) {
        buildErrors = BuildErrorParser.parse(output)
    }

    // MARK: - Permission Checking

    /// Checks path permissions on startup
    private func checkPermissionsOnStartup() {
        // Delay check slightly to let UI load
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            permissionErrors = settings.validateAllPathPermissions()
            if !permissionErrors.isEmpty {
                showingPermissionAlert = true
            }
        }
    }

    /// Formats permission errors for alert display
    private func formatPermissionErrors() -> String {
        var message = "Some directories lack write permissions:\n\n"
        for (label, error) in permissionErrors.sorted(by: { $0.key < $1.key }) {
            message += "• \(label): \(error)\n"
        }
        message += "\nOpen Settings to fix these issues or choose different directories."
        return message
    }
}

// MARK: - Git Helper View

/// View for displaying Git status and operations
struct GitHelperView: View {
    @Binding var gitStatus: GitStatus?
    @Environment(\.dismiss) private var dismiss
    @State private var commitMessage = ""
    @State private var generatingCommitMessage = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if let status = gitStatus {
                    // Branch info
                    HStack {
                        Image(systemName: "arrow.triangle.branch")
                        Text("Branch: \(status.branch)")
                            .font(.headline)
                    }

                    Divider()

                    // Changes section
                    if status.hasChanges {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Changes")
                                .font(.headline)

                            if !status.modifiedFiles.isEmpty {
                                ForEach(status.modifiedFiles, id: \.self) { file in
                                    Label(file, systemImage: "pencil.circle.fill")
                                        .foregroundColor(.orange)
                                }
                            }

                            if !status.addedFiles.isEmpty {
                                ForEach(status.addedFiles, id: \.self) { file in
                                    Label(file, systemImage: "plus.circle.fill")
                                        .foregroundColor(.green)
                                }
                            }

                            if !status.deletedFiles.isEmpty {
                                ForEach(status.deletedFiles, id: \.self) { file in
                                    Label(file, systemImage: "minus.circle.fill")
                                        .foregroundColor(.red)
                                }
                            }
                        }

                        Divider()

                        // Commit section
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Commit Message")
                                    .font(.headline)

                                Spacer()

                                Button(action: { Task { await generateCommitMessage() } }) {
                                    Label("Generate with AI", systemImage: "sparkles")
                                }
                                .disabled(generatingCommitMessage)
                            }

                            TextEditor(text: $commitMessage)
                                .frame(height: 100)
                                .border(Color.gray.opacity(0.3))

                            Button("Commit Changes") {
                                Task { await commitChanges() }
                            }
                            .disabled(commitMessage.isEmpty || generatingCommitMessage)
                        }
                    } else {
                        Text("No changes to commit")
                            .foregroundColor(.secondary)
                    }

                    // Untracked files
                    if status.hasUntrackedFiles {
                        Divider()

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Untracked Files")
                                .font(.headline)

                            ForEach(status.untrackedFiles, id: \.self) { file in
                                Label(file, systemImage: "questionmark.circle")
                                    .foregroundColor(.gray)
                            }
                        }
                    }

                    Spacer()
                } else {
                    ProgressView("Loading Git status...")
                }
            }
            .padding()
            .navigationTitle("Git Helper")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .frame(minWidth: 500, minHeight: 400)
    }

    private func generateCommitMessage() async {
        generatingCommitMessage = true
        defer { generatingCommitMessage = false }

        do {
            let message = try await GitService.shared.generateCommitMessage(in: "/Volumes/Data/xcode/MLX Code")
            commitMessage = message
        } catch {
            // Handle error silently or show alert
            commitMessage = "chore: Update files"
        }
    }

    private func commitChanges() async {
        do {
            try await GitService.shared.commit(message: commitMessage, in: "/Volumes/Data/xcode/MLX Code")
            dismiss()
        } catch {
            // Handle error
        }
    }
}

// MARK: - Build Errors View

/// View for displaying build errors and warnings
struct BuildErrorsView: View {
    let errors: [BuildIssue]
    @Environment(\.dismiss) private var dismiss
    @State private var selectedSeverity: BuildIssueSeverity?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                // Summary
                HStack {
                    Text(BuildErrorParser.generateSummary(errors))
                        .font(.headline)

                    Spacer()

                    // Severity filter
                    Picker("Filter", selection: $selectedSeverity) {
                        Text("All").tag(nil as BuildIssueSeverity?)
                        ForEach(BuildIssueSeverity.allCases, id: \.self) { severity in
                            Text(severity.displayName).tag(severity as BuildIssueSeverity?)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 300)
                }
                .padding()

                Divider()

                // Errors list
                List {
                    ForEach(filteredErrors) { issue in
                        BuildIssueRow(issue: issue)
                    }
                }
            }
            .navigationTitle("Build Issues")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .frame(minWidth: 700, minHeight: 500)
    }

    private var filteredErrors: [BuildIssue] {
        if let severity = selectedSeverity {
            return errors.filter { $0.severity == severity }
        }
        return errors
    }
}

/// Row view for a single build issue
struct BuildIssueRow: View {
    let issue: BuildIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(issue.icon)
                    .font(.title3)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(issue.severity.displayName)
                            .font(.headline)
                            .foregroundColor(severityColor)

                        if !issue.location.isEmpty {
                            Text(issue.location)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Text(issue.message)
                        .font(.body)
                }

                Spacer()
            }

            // Suggestion
            if let suggestion = issue.suggestion {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lightbulb.fill")
                        .foregroundColor(.yellow)
                        .font(.caption)

                    Text(suggestion)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 24)
            }

            // Notes
            if !issue.notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(issue.notes) { note in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle")
                                .font(.caption)
                                .foregroundColor(.blue)

                            Text(note.message)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.leading, 24)
                    }
                }
            }
        }
        .padding(.vertical, 8)
    }

    private var severityColor: Color {
        switch issue.severity {
        case .error:
            return .red
        case .warning:
            return .orange
        case .note:
            return .blue
        }
    }
}

// MARK: - View Modifiers

struct SheetsModifier: ViewModifier {
    @Binding var showingSettings: Bool
    @Binding var showingGitHelper: Bool
    @Binding var showingBuildErrors: Bool
    @Binding var showingHelp: Bool
    @Binding var gitStatus: GitStatus?
    let buildErrors: [BuildIssue]

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingSettings) {
                SettingsView()
            }
            .sheet(isPresented: $showingGitHelper) {
                GitHelperView(gitStatus: $gitStatus)
            }
            .sheet(isPresented: $showingBuildErrors) {
                BuildErrorsView(errors: buildErrors)
            }
            .sheet(isPresented: $showingHelp) {
                HelpView()
            }
    }
}

struct AlertsModifier: ViewModifier {
    @ObservedObject var viewModel: ChatViewModel
    @Binding var showingPermissionAlert: Bool
    let permissionErrors: [String: String]
    @Binding var showingSettings: Bool
    let formatPermissionErrors: () -> String

    func body(content: Content) -> some View {
        content
            .alert("Error", isPresented: .constant(viewModel.errorMessage != nil)) {
                Button("OK") {
                    viewModel.errorMessage = nil
                }
            } message: {
                if let error = viewModel.errorMessage {
                    Text(error)
                }
            }
            .alert("Write Permission Issues", isPresented: $showingPermissionAlert) {
                Button("Open Settings") {
                    showingSettings = true
                }
                Button("Dismiss") { }
            } message: {
                Text(formatPermissionErrors())
            }
    }
}

struct KeyboardShortcutsModifier: ViewModifier {
    @ObservedObject var viewModel: ChatViewModel

    func body(content: Content) -> some View {
        content
            .background(
                Button("") {
                    viewModel.newConversation()
                }
                .keyboardShortcut("k", modifiers: [.command])
                .hidden()
            )
            .background(
                Button("") {
                    Task {
                        await viewModel.regenerateLastResponse()
                    }
                }
                .keyboardShortcut("r", modifiers: [.command])
                .hidden()
            )
    }
}

// MARK: - Right Panel Tab

/// Available right panel tabs
enum RightPanelTab: String, CaseIterable {
    case logs = "Logs"
    case dashboard = "Dashboard"
    case build = "Build"
    case github = "GitHub"
    case analysis = "Analysis"

    var icon: String {
        switch self {
        case .logs: return "list.bullet.rectangle"
        case .dashboard: return "gauge"
        case .build: return "hammer"
        case .github: return "arrow.triangle.branch"
        case .analysis: return "magnifyingglass"
        }
    }
}

// MARK: - Preview

struct ChatView_Previews: PreviewProvider {
    static var previews: some View {
        ChatView()
            .frame(width: 1000, height: 700)
    }
}
