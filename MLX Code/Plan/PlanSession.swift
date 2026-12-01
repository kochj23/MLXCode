//
//  PlanSession.swift
//  MLX Code
//
//  Drives plan mode: gathers context for the task, asks the model (through AppAI, so the backend from
//  Settings › AI is used and "Use AI" off is respected), parses the plan into per-file hunks and applies the hunks
//  the user accepted.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import NovaAIKit

enum PlanPrompt {
    static let system = """
    You are MLX Code in plan mode. Propose a complete, minimal change for the task. Reply in EXACTLY this format \
    and nothing else:

    SUMMARY: <one line>
    STEPS:
    1. <step>
    2. <step>
    FILE: <path relative to the project root>
    ```
    <the COMPLETE new contents of that file, not a fragment>
    ```
    DELETE: <path relative to the project root, only if a file must be removed>

    Repeat FILE blocks for every file you change or create. Never use absolute paths or "..". \
    Keep unchanged lines exactly as they are so the diff stays small.
    """

    /// The user message: task plus the current contents of the context files.
    static func user(task: String, files: [(path: String, content: String)]) -> String {
        var s = "TASK: \(task)\n"
        if !files.isEmpty {
            s += "\nCurrent project files (path, then contents):\n"
            for f in files { s += "\nFILE: \(f.path)\n```\n\(f.content)\n```\n" }
        }
        return s
    }
}

enum PlanContext {
    /// Characters of file content sent with a plan request.
    static let budget = 24_000

    /// Files named in the task ("Foo.swift", "Sources/Foo.swift") that exist under `root`, then `extra` (e.g.
    /// semantic search hits), deduplicated, inside the character budget. Paths are returned relative to `root`.
    static func files(for task: String, root: String, extra: [String] = [], budget: Int = budget) -> [(path: String, content: String)] {
        let rootURL = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).standardizedFileURL
        var candidates: [String] = []
        let tokens = task.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:()`'\"")))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { $0.contains(".") && !$0.contains("..") && !$0.hasPrefix("/") }
        if !tokens.isEmpty, let walker = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isRegularFileKey],
                                                                         options: [.skipsHiddenFiles]) {
            var scanned = 0
            for case let url as URL in walker {
                scanned += 1
                if scanned > 20_000 { break }   // ponytail: bounded walk; huge monorepos rely on the semantic index
                if ["build", "DerivedData", ".build", "Pods", "node_modules"].contains(url.lastPathComponent) {
                    walker.skipDescendants(); continue
                }
                let rel = String(url.standardizedFileURL.path.dropFirst(rootURL.path.count + 1))
                if tokens.contains(where: { $0 == rel || $0 == url.lastPathComponent }) { candidates.append(rel) }
            }
        }
        candidates += extra
        var out: [(String, String)] = []
        var used = 0
        var seen = Set<String>()
        for rel in candidates where seen.insert(rel).inserted {
            guard let abs = try? PlanWorkspace.resolve(rel, in: root),
                  let text = try? String(contentsOfFile: abs, encoding: .utf8),
                  used + text.count <= budget else { continue }
            used += text.count
            out.append((rel, text))
        }
        return out
    }
}

@MainActor
final class PlanSession: ObservableObject {
    enum Phase: Equatable { case editing, generating, reviewing, applied }

    @Published var task: String
    @Published var phase: Phase = .editing
    @Published var proposal: PlanProposal?
    @Published var reviews: [PlanFileReview] = []
    /// Accepted hunk ids per file path.
    @Published var accepted: [String: Set<Int>] = [:]
    @Published var result: PlanApplyResult?
    @Published var error: String?
    @Published var contextPaths: [String] = []

    let root: String
    private let ai: NovaAI
    /// Extra context paths (relative to root) for a task — the semantic project index plugs in here.
    var retrieve: (String) async -> [String]

    init(task: String = "", root: String, ai: NovaAI? = nil, retrieve: @escaping (String) async -> [String] = { _ in [] }) {
        self.task = task
        self.root = root
        self.ai = ai ?? AppAI.shared
        self.retrieve = retrieve
    }

    var acceptedCount: Int { accepted.values.reduce(0) { $0 + $1.count } }
    var hunkCount: Int { reviews.reduce(0) { $0 + $1.diff.hunks.count } }

    func generate() async {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { error = "Describe the change you want first."; return }
        guard ai.isEnabled else {
            error = "AI is off (Settings › AI). Plan mode needs a model to propose changes; nothing was sent."
            return
        }
        error = nil
        phase = .generating
        let files = PlanContext.files(for: trimmed, root: root, extra: await retrieve(trimmed))
        contextPaths = files.map(\.path)
        do {
            let reply = try await ai.complete(NovaAIRequest(prompt: PlanPrompt.user(task: trimmed, files: files),
                                                            system: PlanPrompt.system, temperature: 0.2, maxTokens: 8192)).text
            try load(reply: reply)
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            phase = .editing
        }
    }

    /// Parses a model reply into reviews; every hunk starts accepted so "Apply" means "the plan as proposed".
    func load(reply: String) throws {
        let parsed = try PlanParser.parse(reply)
        let built = try PlanWorkspace.review(parsed, root: root)
        proposal = parsed
        reviews = built
        accepted = Dictionary(uniqueKeysWithValues: built.map { ($0.change.path, Set($0.diff.hunks.map(\.id))) })
        phase = .reviewing
    }

    func toggle(_ path: String, hunk: Int) {
        if accepted[path, default: []].contains(hunk) { accepted[path]?.remove(hunk) } else { accepted[path, default: []].insert(hunk) }
    }

    func setAll(_ path: String, accepted on: Bool) {
        accepted[path] = on ? Set(reviews.first { $0.change.path == path }?.diff.hunks.map(\.id) ?? []) : []
    }

    func apply(useGit: Bool = true) async {
        let summary = proposal?.summary.isEmpty == false ? proposal!.summary : task
        let message = "MLX Code plan: \(summary.prefix(72))\n\nTask: \(task)\n\nApplied \(acceptedCount) of \(hunkCount) proposed hunks."
        do {
            result = try await PlanWorkspace.apply(reviews, accepted: accepted, root: root, commitMessage: message, useGit: useGit)
            phase = .applied
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
