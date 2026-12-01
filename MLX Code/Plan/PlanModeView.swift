//
//  PlanModeView.swift
//  MLX Code
//
//  Plan mode sheet: describe a task, review the model's multi-file plan hunk by hunk, apply the accepted hunks on a
//  new git branch.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import SwiftUI

struct PlanModeView: View {
    @StateObject var session: PlanSession
    @Environment(\.dismiss) private var dismiss
    @State private var useGit = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Plan Mode", systemImage: "list.bullet.clipboard").font(.title2.weight(.semibold))
                Spacer()
                Text(session.root).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.head)
            }

            switch session.phase {
            case .editing, .generating: taskEditor
            case .reviewing: review
            case .applied: applied
            }

            if let error = session.error {
                Text(error).font(.callout).foregroundColor(.red).textSelection(.enabled)
            }

            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if session.phase == .reviewing {
                    Button("Back") { session.phase = .editing }
                    Toggle("New git branch + commit", isOn: $useGit).toggleStyle(.checkbox)
                        .disabled(!PlanWorkspace.isGitRepository(session.root))
                    Button("Apply \(session.acceptedCount) of \(session.hunkCount) hunks") {
                        Task { await session.apply(useGit: useGit) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.acceptedCount == 0)
                } else if session.phase != .applied {
                    Button(session.phase == .generating ? "Planning…" : "Propose Plan") {
                        Task { await session.generate() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.phase == .generating)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 820, minHeight: 600)
    }

    private var taskEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What should change? Name files to include them; the project index adds related ones.")
                .font(.callout).foregroundColor(.secondary)
            TextEditor(text: $session.task)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            if session.phase == .generating { ProgressView("Asking the model for a plan…") }
            Spacer()
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let p = session.proposal {
                if !p.summary.isEmpty { Text(p.summary).font(.headline) }
                ForEach(Array(p.steps.enumerated()), id: \.offset) { i, step in
                    Text("\(i + 1). \(step)").font(.callout)
                }
            }
            if !session.contextPaths.isEmpty {
                Text("Context sent: " + session.contextPaths.joined(separator: ", ")).font(.caption).foregroundColor(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(session.reviews) { file in fileSection(file) }
                }
            }
        }
    }

    private func fileSection(_ file: PlanFileReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: file.change.kind == .delete ? "trash" : file.isNewFile ? "doc.badge.plus" : "doc.text")
                Text(file.change.path).font(.system(.body, design: .monospaced).weight(.semibold))
                Text(file.change.kind.rawValue).font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Accept all") { session.setAll(file.change.path, accepted: true) }.controlSize(.small)
                Button("Reject all") { session.setAll(file.change.path, accepted: false) }.controlSize(.small)
            }
            if file.diff.hunks.isEmpty {
                Text("No changes in this file.").font(.caption).foregroundColor(.secondary)
            }
            ForEach(file.diff.hunks) { hunk in
                let on = session.accepted[file.change.path]?.contains(hunk.id) ?? false
                VStack(alignment: .leading, spacing: 0) {
                    Toggle(isOn: Binding(get: { on }, set: { _ in session.toggle(file.change.path, hunk: hunk.id) })) {
                        Text(hunk.header).font(.system(.caption, design: .monospaced)).foregroundColor(.secondary)
                    }
                    .toggleStyle(.checkbox)
                    .padding(4)
                    diffLines(hunk).opacity(on ? 1 : 0.45)
                }
                .background(Color.secondary.opacity(0.06))
                .cornerRadius(6)
            }
        }
    }

    private func diffLines(_ hunk: DiffHunk) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(hunk.contextBefore.enumerated()), id: \.offset) { _, l in line(" " + l, nil) }
            ForEach(Array(hunk.oldLines.enumerated()), id: \.offset) { _, l in line("-" + l, .red) }
            ForEach(Array(hunk.newLines.enumerated()), id: \.offset) { _, l in line("+" + l, .green) }
            ForEach(Array(hunk.contextAfter.enumerated()), id: \.offset) { _, l in line(" " + l, nil) }
        }
        .textSelection(.enabled)
    }

    private func line(_ text: String, _ color: Color?) -> some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .background(color.map { $0.opacity(0.15) } ?? .clear)
    }

    private var applied: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let r = session.result {
                Label("Applied \(r.hunksApplied) hunk(s), rejected \(r.hunksRejected).", systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
                if let b = r.branch { Text("Branch: \(b)\(r.committed ? " (committed)" : "")").font(.callout) }
                if !r.filesWritten.isEmpty { Text("Written: " + r.filesWritten.joined(separator: ", ")).font(.callout) }
                if !r.filesDeleted.isEmpty { Text("Deleted: " + r.filesDeleted.joined(separator: ", ")).font(.callout) }
                if let note = r.note { Text(note).font(.callout).foregroundColor(.secondary) }
            }
            Spacer()
        }
    }
}
