import SwiftUI
import AppKit

// MARK: - Settings pane

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var ui = SettingsUIState()

    var body: some View {
        Form {
            Section {
                TextField("Kindle host", text: $model.settings.host)
                    .textFieldStyle(.roundedBorder)
                TextField("Fallback IP (optional, 100.x.y.z)", text: $model.settings.fallbackHost)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    TextField("Port", value: $model.settings.port, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                    Text("dropbear on KOReader defaults to 2222")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TextField("User", text: $model.settings.user)
                    .textFieldStyle(.roundedBorder)
                TextField("Remote books folder", text: $model.settings.remoteBooksDir)
                    .textFieldStyle(.roundedBorder)
            } header: {
                Text("Kindle")
            } footer: {
                Text("“kindle” is the Tailscale MagicDNS name. If it does not resolve, set the fallback 100.x.y.z address. SSH options used: BatchMode=yes, StrictHostKeyChecking=accept-new, ConnectTimeout=\(model.settings.connectTimeout)s, IdentitiesOnly=yes, dedicated known_hosts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                TextField("Private key path", text: $model.settings.keyPath)
                    .textFieldStyle(.roundedBorder)
                TextField("known_hosts file", text: $model.settings.knownHostsPath)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 8) {
                    Image(systemName: model.keyConfigured ? "key.fill" : "key.slash")
                        .foregroundStyle(model.keyConfigured ? Color.green : Color.orange)
                    Text(model.keyStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Spacer()
                }

                HStack {
                    Button("Copy public key") { model.copyPublicKey() }
                        .disabled(model.publicKeyText == nil)
                    Button("Reveal .pub in Finder") { revealPublicKey() }
                        .disabled(!model.keyConfigured)
                    Button("Generate if missing") {
                        Task { await model.generateKeyIfNeeded() }
                    }
                }
                .controlSize(.small)

                if ui.revealingKey, let pub = model.publicKeyText {
                    Text(pub)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                }

                Toggle("Show public key text", isOn: $ui.revealingKey)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            } header: {
                Text("SSH key")
            } footer: {
                Text("The public key is /Users/xapqrt/.ssh/kindlebeam_ed25519.pub. Paste its contents into KOReader → Tools → SSH server → “authorize key” (or /mnt/us/koreader/settings/SSH/authorized_keys). The private key never leaves this Mac and is never printed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                TextField("Watch folder", text: $model.settings.watchFolder)
                    .textFieldStyle(.roundedBorder)
                Toggle("Watch the folder for new PDF/EPUB files", isOn: $model.settings.autoWatch)
                Toggle("Send automatically after conversion", isOn: $model.settings.autoSend)
                Picker("Default PDF mode", selection: $model.settings.mode) {
                    ForEach(ConversionMode.allCases) { Text($0.title).tag($0) }
                }
                HStack(spacing: 8) {
                    Button("Open drop folder") { model.openDropFolder() }
                    Button("Open payload folder") { model.openPayloadFolder() }
                }
                .controlSize(.small)
            } header: {
                Text("Folders")
            } footer: {
                Text("Payload folder: \(Paths.payload.path) — subfolders koreader/ and fonts/ are mirrored to /mnt/us/koreader and /mnt/us/fonts. Nothing is ever deleted on the Kindle.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                HStack(spacing: 8) {
                    Image(systemName: model.tailscale.isOnline ? "checkmark.circle.fill" : "network")
                        .foregroundStyle(model.tailscale.isOnline ? Color.green : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.tailscale.pillText).font(.callout)
                        Text(model.tailscale.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button {
                        Task { await model.refreshTailscale() }
                    } label: {
                        if model.tailscaleBusy { ProgressView().controlSize(.mini) } else { Text("Refresh") }
                    }
                    .controlSize(.small)
                }

                HStack {
                    Button {
                        Task { await model.testConnection() }
                    } label: {
                        Label("Test Kindle connection", systemImage: "bolt.horizontal")
                    }
                    .controlSize(.small)
                    Text(model.connectionState.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Network")
            } footer: {
                Text("KindleBeam only reads Tailscale status; it never signs in. Tailscale must be running on both the Mac and the Kindle (KOReader ships a Tailscale plugin) for the “kindle” name to resolve.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                TextField("Connect timeout (seconds)", value: $model.settings.connectTimeout, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
            } header: {
                Text("Timeouts")
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 620)
    }

    private func revealPublicKey() {
        let path = model.settings.expandedKeyPath + ".pub"
        guard FileManager.default.fileExists(atPath: path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}


final class SettingsUIState: ObservableObject {
    @Published var revealingKey = false
}
