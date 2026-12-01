//
//  CheckpointStore.swift
//  MLX Code
//
//  File checkpoints per chat turn. Before a tool changes a file (file_operations write/edit/delete/move/copy,
//  diff_preview apply, plan mode), the file's current bytes — or the fact that it didn't exist — are saved under
//  the turn's id (the user message that started the turn). Rewinding to a turn puts every file touched in that
//  turn or later back the way it was when the turn started.
//
//  Not covered: changes made by shell commands (bash tool) or by other apps; directories (only regular files);
//  files over 10 MB. Checkpoints live in Application Support/MLX Code/Checkpoints, owner-only.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

struct CheckpointEntry: Codable, Equatable {
    let path: String
    /// false = the file did not exist before the turn (rewind deletes it)
    let existed: Bool
    /// blob file name inside the turn folder (nil when !existed or skipped)
    let blob: String?
    /// set when the file could not be captured (too large, unreadable)
    var skipped: String?
}

struct RewindResult: Equatable {
    var restored: [String] = []
    var deleted: [String] = []
    var skipped: [String] = []
}

final class CheckpointStore: @unchecked Sendable {
    static let shared = CheckpointStore()
    static let maxFileBytes = 10 * 1024 * 1024

    private let root: URL?
    private let lock = NSLock()
    private var _currentTurn: UUID?

    init(root: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MLX Code/Checkpoints", isDirectory: true)) {
        self.root = root
    }

    /// The turn file changes are recorded under (set by the chat before tools run; nil = don't record).
    var currentTurn: UUID? {
        get { lock.withLock { _currentTurn } }
        set { lock.withLock { _currentTurn = newValue } }
    }

    private func folder(_ turn: UUID) -> URL? { root?.appendingPathComponent(turn.uuidString, isDirectory: true) }

    func entries(turn: UUID) -> [CheckpointEntry] {
        lock.withLock { loadManifest(turn) }
    }

    private func loadManifest(_ turn: UUID) -> [CheckpointEntry] {
        guard let url = folder(turn)?.appendingPathComponent("manifest.json"), let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([CheckpointEntry].self, from: data)) ?? []
    }

    /// Saves `path` as it is now, once per turn (the first capture in a turn is the turn's starting state).
    func record(_ path: String, turn: UUID? = nil) {
        guard let turn = turn ?? currentTurn, let dir = folder(turn) else { return }
        let absolute = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        lock.withLock {
            var manifest = loadManifest(turn)
            guard !manifest.contains(where: { $0.path == absolute }) else { return }
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: absolute, isDirectory: &isDir) {
                    manifest.append(CheckpointEntry(path: absolute, existed: false, blob: nil))
                } else if isDir.boolValue {
                    manifest.append(CheckpointEntry(path: absolute, existed: true, blob: nil, skipped: "directory"))
                } else {
                    let size = (try? fm.attributesOfItem(atPath: absolute)[.size] as? Int) ?? 0
                    if size > Self.maxFileBytes {
                        manifest.append(CheckpointEntry(path: absolute, existed: true, blob: nil, skipped: "larger than 10 MB"))
                    } else {
                        let blob = "\(manifest.count).blob"
                        let target = dir.appendingPathComponent(blob)
                        try Data(contentsOf: URL(fileURLWithPath: absolute)).write(to: target, options: .atomic)
                        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                        manifest.append(CheckpointEntry(path: absolute, existed: true, blob: blob))
                    }
                }
                let url = dir.appendingPathComponent("manifest.json")
                try JSONEncoder().encode(manifest).write(to: url, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                // A failed capture must never block the tool; the file is simply not rewindable.
            }
        }
    }

    /// Restores every file captured in `turns` (oldest first: the turn to rewind to, then the later ones) to its
    /// state at the start of `turns[0]`, then deletes those checkpoints.
    func rewind(turns: [UUID]) throws -> RewindResult {
        try lock.withLock {
            var result = RewindResult()
            var handled = Set<String>()
            let fm = FileManager.default
            for turn in turns {
                guard let dir = folder(turn) else { continue }
                for entry in loadManifest(turn) where handled.insert(entry.path).inserted {
                    if entry.skipped != nil {
                        result.skipped.append(entry.path)
                    } else if !entry.existed {
                        if fm.fileExists(atPath: entry.path) {
                            try fm.removeItem(atPath: entry.path)
                            result.deleted.append(entry.path)
                        }
                    } else if let blob = entry.blob {
                        let data = try Data(contentsOf: dir.appendingPathComponent(blob))
                        try fm.createDirectory(atPath: (entry.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                        try data.write(to: URL(fileURLWithPath: entry.path), options: .atomic)
                        result.restored.append(entry.path)
                    }
                }
            }
            for turn in turns { if let dir = folder(turn) { try? fm.removeItem(at: dir) } }
            return result
        }
    }
}
