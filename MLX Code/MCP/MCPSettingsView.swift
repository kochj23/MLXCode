//
//  MCPSettingsView.swift
//  MLX Code
//
//  Settings › MCP: add external MCP tool servers (stdio), connect them, and choose per tool whether it may run
//  without asking. Environment values (API keys) are stored in the Keychain and never shown again.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import SwiftUI

struct MCPSettingsView: View {
    @ObservedObject var manager = MCPManager.shared
    @State private var editing: MCPServerConfig?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("MCP Servers").font(.headline)
                Spacer()
                Button("Add Server") { editing = MCPServerConfig(name: "", command: "") }
            }
            Text("External tool servers (Model Context Protocol, stdio). Their tools appear next to the built-in ones as mcp__server__tool. Servers are untrusted: they get a minimal environment, run with file writes limited to the project, temp and package caches unless you turn that off, and every tool asks before it runs unless you allow it below.")
                .font(.caption).foregroundColor(.secondary)

            List {
                ForEach(manager.servers) { server in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(server.name).font(.body.weight(.semibold))
                            Text(([server.command] + server.args).joined(separator: " ")).font(.caption.monospaced())
                                .foregroundColor(.secondary).lineLimit(1)
                            Spacer()
                            statusLabel(manager.status[server.id] ?? .stopped)
                            if case .running = manager.status[server.id] ?? .stopped {
                                Button("Disconnect") { Task { await manager.disconnect(server.id) } }.controlSize(.small)
                            } else {
                                Button("Connect") {
                                    Task { await manager.connect(server.id, projectPath: AppSettings.shared.projectPath ?? AppSettings.shared.workingDirectory) }
                                }.controlSize(.small)
                            }
                            Button("Edit") { editing = server }.controlSize(.small)
                            Button(role: .destructive) {
                                Task { do { try await manager.remove(server.id) } catch { self.error = error.localizedDescription } }
                            } label: { Image(systemName: "trash") }.controlSize(.small)
                        }
                        ForEach(manager.tools[server.id] ?? [], id: \.name) { tool in
                            HStack {
                                Toggle(isOn: Binding(get: { server.alwaysAllowed.contains(tool.name) },
                                                     set: { on in
                                                         do { try manager.setAlwaysAllowed(server.id, tool: tool.name, on) } catch { self.error = error.localizedDescription }
                                                     })) {
                                    Text(tool.name).font(.caption.monospaced())
                                }
                                .toggleStyle(.checkbox)
                                .help("Always allow: run without asking each time")
                                if tool.readOnlyHint { Text("read-only (server's claim)").font(.caption2).foregroundColor(.secondary) }
                                Text(tool.description).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                            }
                            .padding(.leading, 12)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            if let error { Text(error).font(.caption).foregroundColor(.red) }
        }
        .padding()
        .sheet(item: $editing) { server in
            MCPServerEditor(server: server) { updated, secrets in
                do { try manager.upsert(updated, secrets: secrets); editing = nil } catch { self.error = error.localizedDescription; editing = nil }
            } cancel: { editing = nil }
        }
    }

    @ViewBuilder private func statusLabel(_ s: MCPManager.Status) -> some View {
        switch s {
        case .stopped: Text("stopped").font(.caption).foregroundColor(.secondary)
        case .starting: ProgressView().controlSize(.small)
        case .running(let n): Text("\(n) tools").font(.caption).foregroundColor(.green)
        case .failed(let why): Text(why).font(.caption).foregroundColor(.red).lineLimit(2).help(why)
        }
    }
}

private struct MCPServerEditor: View {
    @State var server: MCPServerConfig
    let save: (MCPServerConfig, [String: String]) -> Void
    let cancel: () -> Void
    @State private var argsText = ""
    @State private var envText = ""

    var body: some View {
        Form {
            TextField("Name", text: $server.name)
            TextField("Command (e.g. npx, uvx or an absolute path)", text: $server.command)
            VStack(alignment: .leading) {
                Text("Arguments, one per line").font(.caption)
                TextEditor(text: $argsText).font(.body.monospaced()).frame(height: 70)
            }
            VStack(alignment: .leading) {
                Text("Environment, KEY=value per line (values go to the Keychain; leave a value empty to keep the stored one)").font(.caption)
                TextEditor(text: $envText).font(.body.monospaced()).frame(height: 60)
            }
            Toggle("Restrict file writes to the project, temp and package caches (sandbox-exec)", isOn: $server.restrictWrites)
            Toggle("Connect automatically", isOn: $server.enabled)
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                Button("Save") {
                    server.args = argsText.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    var secrets: [String: String] = [:]
                    var keys: [String] = []
                    for line in envText.split(separator: "\n") {
                        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                        guard let key = parts.first?.trimmingCharacters(in: .whitespaces), !key.isEmpty else { continue }
                        keys.append(key)
                        if parts.count == 2 { secrets[key] = parts[1] }
                    }
                    server.envKeys = keys
                    save(server, secrets)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 520)
        .onAppear {
            argsText = server.args.joined(separator: "\n")
            envText = server.envKeys.map { "\($0)=" }.joined(separator: "\n")
        }
    }
}
