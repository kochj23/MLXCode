//
//  PlanApplier.swift
//  MLX Code
//
//  Validates a plan against the project folder, builds the per-file diffs the user reviews, and writes the
//  accepted hunks. In a git repository the result lands on a new branch as one commit containing only the plan's
//  files (anything else the user had staged is left alone).
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

enum PlanPathError: LocalizedError, Equatable {
    case absolute(String)
    case traversal(String)
    case outsideProject(String)
    case gitInternals(String)
    case notText(String)

    var errorDescription: String? {
        switch self {
        case .absolute(let p): return "\(p): plans may only use paths relative to the project folder."
        case .traversal(let p): return "\(p): '..' is not allowed in plan paths."
        case .outsideProject(let p): return "\(p) resolves outside the project folder (symlink?)."
        case .gitInternals(let p): return "\(p): plans cannot change files inside .git."
        case .notText(let p): return "\(p) is not a UTF-8 text file."
        }
    }
}

/// One file under review: its original text, the proposed text and the diff between them.
struct PlanFileReview: Identifiable, Equatable {
    let change: ProposedFileChange
    let absolutePath: String
    let original: String?      // nil = the file does not exist yet
    let diff: FileDiff

    var id: String { change.path }
    var isNewFile: Bool { original == nil }
}

struct PlanApplyResult: Equatable {
    var filesWritten: [String] = []
    var filesDeleted: [String] = []
    var hunksApplied = 0
    var hunksRejected = 0
    var branch: String?
    var committed = false
    var note: String?
}

enum PlanWorkspace {
    /// Resolves a plan path inside `root`, refusing absolute paths, '..', `.git` and symlinks that leave the root.
    static func resolve(_ relative: String, in root: String) throws -> String {
        let trimmed = relative.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~") else { throw PlanPathError.absolute(relative) }
        let parts = trimmed.split(separator: "/").map(String.init)
        guard !parts.contains(".."), !parts.isEmpty else { throw PlanPathError.traversal(relative) }
        guard !parts.contains(".git") else { throw PlanPathError.gitInternals(relative) }
        let rootURL = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        let candidate = rootURL.appendingPathComponent(parts.joined(separator: "/")).standardizedFileURL
        // Resolve symlinks on the deepest existing ancestor (the file itself may not exist yet).
        var probe = candidate
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" {
            tail.insert(probe.lastPathComponent, at: 0)
            probe = probe.deletingLastPathComponent()
        }
        var resolved = probe.resolvingSymlinksInPath()
        for t in tail { resolved.appendPathComponent(t) }
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard resolved.path.hasPrefix(rootPath) else { throw PlanPathError.outsideProject(relative) }
        return resolved.path
    }

    /// Builds the review for every change (reads the originals).
    static func review(_ proposal: PlanProposal, root: String) throws -> [PlanFileReview] {
        try proposal.changes.map { change in
            let path = try resolve(change.path, in: root)
            var original: String?
            if FileManager.default.fileExists(atPath: path) {
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { throw PlanPathError.notText(change.path) }
                original = text
            }
            var c = change
            if change.kind != .delete { c.kind = original == nil ? .create : .modify }
            let newLines = c.kind == .delete ? [] : LineDiff.lines(change.newContent)
            return PlanFileReview(change: c, absolutePath: path, original: original,
                                  diff: LineDiff.diff(old: LineDiff.lines(original ?? ""), new: newLines))
        }
    }

    /// A branch name that is valid for git and unique enough: mlxcode/plan-20261201-143005.
    static func branchName(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "mlxcode/plan-" + f.string(from: now)
    }

    static func isGitRepository(_ root: String) -> Bool {
        FileManager.default.fileExists(atPath: ((root as NSString).expandingTildeInPath as NSString).appendingPathComponent(".git"))
    }

    /// Writes the accepted hunks. `accepted[path]` = accepted hunk ids for that file. A deletion is applied only
    /// when its (single, whole-file) hunk is accepted. With `useGit` and a repository, creates `branch` first and
    /// commits only the plan's files.
    static func apply(_ reviews: [PlanFileReview], accepted: [String: Set<Int>], root: String,
                      commitMessage: String, useGit: Bool = true, branch: String = branchName(),
                      git: GitService = .shared) async throws -> PlanApplyResult {
        var result = PlanApplyResult()
        var plannedWrites: [(PlanFileReview, String?)] = []   // nil content = delete
        for review in reviews {
            let ids = accepted[review.change.path] ?? []
            result.hunksApplied += review.diff.hunks.filter { ids.contains($0.id) }.count
            result.hunksRejected += review.diff.hunks.filter { !ids.contains($0.id) }.count
            guard !ids.isEmpty else { continue }
            if review.change.kind == .delete {
                plannedWrites.append((review, nil))
            } else {
                plannedWrites.append((review, LineDiff.join(review.diff.apply(accepted: ids))))
            }
        }
        guard !plannedWrites.isEmpty else {
            result.note = "No hunks were accepted; nothing was changed."
            return result
        }

        let inGit = useGit && isGitRepository(root)
        if inGit {
            try await git.createBranch(name: branch, in: root, checkout: true)
            result.branch = branch
        }

        let fm = FileManager.default
        for (review, content) in plannedWrites {
            if let content {
                try fm.createDirectory(atPath: (review.absolutePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try content.write(toFile: review.absolutePath, atomically: true, encoding: .utf8)
                result.filesWritten.append(review.change.path)
            } else if fm.fileExists(atPath: review.absolutePath) {
                try fm.removeItem(atPath: review.absolutePath)
                result.filesDeleted.append(review.change.path)
            }
        }

        if inGit {
            let paths = result.filesWritten + result.filesDeleted
            try await git.commitOnly(paths: paths, message: commitMessage, in: root)
            result.committed = true
        } else {
            result.note = useGit ? "Not a git repository: files were written without a branch or commit." : nil
        }
        return result
    }
}
