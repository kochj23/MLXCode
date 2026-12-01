//
//  PlanModel.swift
//  MLX Code
//
//  Plan mode: the model proposes a multi-file change as a plan plus the full new contents of each file. The app
//  diffs every file into hunks, the user accepts or rejects each hunk, and only the accepted hunks are written —
//  on a new git branch with one commit when the project is a git repository.
//
//  Everything here is pure (no I/O): parsing the model's reply, line diffs, hunks, applying a selection.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

/// One file the plan touches.
struct ProposedFileChange: Identifiable, Equatable {
    enum Kind: String, Equatable { case modify, create, delete }

    let path: String          // relative to the project root
    let newContent: String    // empty for deletions
    var kind: Kind

    var id: String { path }
}

/// The model's proposal.
struct PlanProposal: Equatable {
    var summary: String
    var steps: [String]
    var changes: [ProposedFileChange]
}

enum PlanParseError: LocalizedError, Equatable {
    case noChanges
    case duplicatePath(String)

    var errorDescription: String? {
        switch self {
        case .noChanges: return "The model's reply did not contain any FILE: blocks, so there is nothing to review."
        case .duplicatePath(let p): return "The plan changes \(p) twice."
        }
    }
}

enum PlanParser {
    /// The format the model is asked for (see `PlanPrompt`):
    ///
    ///     SUMMARY: one line
    ///     STEPS:
    ///     1. …
    ///     FILE: Sources/App/Foo.swift
    ///     ```swift
    ///     …complete new file…
    ///     ```
    ///     DELETE: Sources/Old.swift
    static func parse(_ reply: String) throws -> PlanProposal {
        let lines = reply.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var summary = ""
        var steps: [String] = []
        var changes: [ProposedFileChange] = []
        var seen = Set<String>()
        var i = 0
        var inSteps = false

        func add(_ change: ProposedFileChange) throws {
            guard seen.insert(change.path).inserted else { throw PlanParseError.duplicatePath(change.path) }
            changes.append(change)
        }

        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            let upper = line.uppercased()
            if upper.hasPrefix("SUMMARY:") {
                summary = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                inSteps = false
            } else if upper.hasPrefix("STEPS:") {
                inSteps = true
            } else if upper.hasPrefix("FILE:") {
                inSteps = false
                let path = cleanPath(String(line.dropFirst(5)))
                // Find the opening fence, then everything up to the closing fence.
                var j = i + 1
                while j < lines.count, !lines[j].trimmingCharacters(in: .whitespaces).hasPrefix("```") { j += 1 }
                guard j < lines.count else { break }
                let fence = String(lines[j].trimmingCharacters(in: .whitespaces).prefix { $0 == "`" })
                var body: [String] = []
                var k = j + 1
                while k < lines.count, lines[k].trimmingCharacters(in: .whitespaces) != fence { body.append(lines[k]); k += 1 }
                if !path.isEmpty {
                    try add(ProposedFileChange(path: path, newContent: body.joined(separator: "\n") + "\n", kind: .modify))
                }
                i = k
            } else if upper.hasPrefix("DELETE:") {
                inSteps = false
                let path = cleanPath(String(line.dropFirst(7)))
                if !path.isEmpty { try add(ProposedFileChange(path: path, newContent: "", kind: .delete)) }
            } else if inSteps, !line.isEmpty {
                steps.append(line.replacingOccurrences(of: #"^(\d+[.)]|[-*•])\s*"#, with: "", options: .regularExpression))
            }
            i += 1
        }
        guard !changes.isEmpty else { throw PlanParseError.noChanges }
        return PlanProposal(summary: summary, steps: steps, changes: changes)
    }

    /// Strips markdown decoration around a path ("`Foo.swift`", "**Foo.swift**").
    static func cleanPath(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "`*\"' "))
    }
}

// MARK: - Line diff and hunks

/// A contiguous change: `oldLines` (from the original, starting at `oldStart`, 0-based) become `newLines`.
struct DiffHunk: Identifiable, Equatable {
    let id: Int
    let oldStart: Int
    let oldLines: [String]
    let newStart: Int
    let newLines: [String]
    /// A few unchanged lines before and after, for display.
    let contextBefore: [String]
    let contextAfter: [String]

    /// Unified-diff header, 1-based like `diff -u`.
    var header: String {
        "@@ -\(oldStart + 1),\(oldLines.count) +\(newStart + 1),\(newLines.count) @@"
    }
}

/// A file's diff as alternating unchanged runs and hunks, so any selection of hunks can be applied.
struct FileDiff: Equatable {
    enum Segment: Equatable {
        case same([String])
        case hunk(DiffHunk)
    }

    let segments: [Segment]

    var hunks: [DiffHunk] {
        segments.compactMap { if case .hunk(let h) = $0 { return h } else { return nil } }
    }

    /// Lines with `accepted` hunks applied and the others left as they were.
    func apply(accepted: Set<Int>) -> [String] {
        segments.flatMap { segment -> [String] in
            switch segment {
            case .same(let lines): return lines
            case .hunk(let h): return accepted.contains(h.id) ? h.newLines : h.oldLines
            }
        }
    }
}

enum LineDiff {
    /// Splits text into lines; a trailing newline does not produce an empty last line.
    static func lines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var parts = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    static func join(_ lines: [String]) -> String {
        lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// Diffs `old` → `new` (Swift's Myers diff) into unchanged runs and hunks.
    static func diff(old: [String], new: [String], context: Int = 3) -> FileDiff {
        let difference = new.difference(from: old)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var segments: [FileDiff.Segment] = []
        var same: [String] = []
        var o = 0, n = 0, id = 0
        while o < old.count || n < new.count {
            if o < old.count, n < new.count, !removed.contains(o), !inserted.contains(n) {
                same.append(old[o]); o += 1; n += 1
                continue
            }
            // A change run: consume removals and insertions until both sides are back in sync.
            let oldStart = o, newStart = n
            var oldRun: [String] = [], newRun: [String] = []
            while (o < old.count && removed.contains(o)) || (n < new.count && inserted.contains(n)) {
                while o < old.count, removed.contains(o) { oldRun.append(old[o]); o += 1 }
                while n < new.count, inserted.contains(n) { newRun.append(new[n]); n += 1 }
            }
            if oldRun.isEmpty && newRun.isEmpty { break }   // cannot happen for a valid diff; never loop forever
            let before = Array(same.suffix(context))
            if !same.isEmpty { segments.append(.same(same)); same = [] }
            let afterEnd = min(o + context, old.count)
            let after = o < afterEnd ? Array(old[o..<afterEnd]) : []
            segments.append(.hunk(DiffHunk(id: id, oldStart: oldStart, oldLines: oldRun, newStart: newStart, newLines: newRun,
                                           contextBefore: before, contextAfter: after)))
            id += 1
        }
        if !same.isEmpty { segments.append(.same(same)) }
        return FileDiff(segments: segments)
    }
}
