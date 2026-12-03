import SwiftUI
import UniformTypeIdentifiers
import AppKit

// MARK: - Root window

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    // @State is a macro whose plugin ships with Xcode, which is not installed here;
    // @StateObject is still a plain property wrapper, so tiny ObservableObject boxes
    // carry local view state instead.
    @StateObject private var ui = DropUIState()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 880, minHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "book.pages")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 2) {
                Text("KindleBeam")
                    .font(.system(size: 17, weight: .semibold))
                Text("Drop PDFs and EPUBs — they are converted and beamed to your Kindle.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 8) {
                    statusPill
                    tailscalePill
                }
                HStack(spacing: 6) {
                    Button {
                        Task { await model.testConnection() }
                    } label: {
                        Label("Test", systemImage: "bolt.horizontal")
                    }
                    .controlSize(.small)

                    SettingsLink {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var statusPill: some View {
        let state = model.connectionState
        let (text, color, icon): (String, Color, String) = {
            switch state {
            case .idle: return ("Not connected", .secondary, "circle.dashed")
            case .checking: return ("Checking…", .blue, "arrow.triangle.2.circlepath")
            case .ok: return ("Kindle reachable", .green, "checkmark.circle.fill")
            case .failed: return ("Kindle unreachable", .orange, "exclamationmark.triangle.fill")
            }
        }()
        return HStack(spacing: 5) {
            Image(systemName: icon)
            Text(text)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
        .help(state.text)
    }

    private var tailscalePill: some View {
        let info = model.tailscale
        let color: Color = !info.isInstalled ? .secondary : (info.isOnline ? .green : .orange)
        return HStack(spacing: 5) {
            if model.tailscaleBusy {
                ProgressView().controlSize(.mini).scaleEffect(0.7)
            } else {
                Image(systemName: "network")
            }
            Text(info.pillText)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
        .help(info.message)
        .onTapGesture { Task { await model.refreshTailscale() } }
    }

    // MARK: Body

    private var content: some View {
        VStack(spacing: 14) {
            modeRow
            dropZone
            queueSection
        }
        .padding(20)
    }

    private var modeRow: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text("PDF conversion")
                        .font(.subheadline.weight(.semibold))
                    Picker("", selection: Binding(
                        get: { model.settings.mode },
                        set: { model.settings.mode = $0 }
                    )) {
                        ForEach(ConversionMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 330)
                }
                Text(model.settings.mode.blurb)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            Button {
                chooseFiles()
            } label: {
                Label("Add files…", systemImage: "plus")
            }
            .controlSize(.regular)
        }
    }

    private var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ui.dropTargeted ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    ui.dropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: ui.dropTargeted ? 2 : 1.4, dash: [7, 5])
                )

            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(ui.dropTargeted ? Color.accentColor : Color.secondary)
                Text("Drop PDF or EPUB files here")
                    .font(.headline)
                Text("New files in \(shortWatchPath) are picked up automatically")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(18)
        }
        .frame(height: 132)
        .onDrop(of: [.fileURL], isTargeted: $ui.dropTargeted) { providers in
            handleDrop(providers)
        }
        .animation(.easeOut(duration: 0.15), value: ui.dropTargeted)
    }

    private var shortWatchPath: String {
        (model.settings.expandedWatchFolder as NSString).abbreviatingWithTildeInPath
    }

    // MARK: Queue

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Transfer queue")
                    .font(.subheadline.weight(.semibold))
                Text("\(model.items.count)")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.15), in: Capsule())
                    .foregroundStyle(.secondary)

                if model.isDraining {
                    ProgressView().controlSize(.mini).padding(.leading, 2)
                }

                Spacer()

                if model.items.contains(where: { $0.state == .failed }) {
                    Button("Retry all failed") { model.retryAllFailed() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                if model.items.contains(where: { $0.state == .done }) {
                    Button("Clear finished") { model.clearFinished() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }

            Group {
                if model.items.isEmpty {
                    VStack(spacing: 6) {
                        Text("Nothing queued yet")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text("Dropped files appear here with live conversion and transfer state.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(model.items) { item in
                                QueueRow(item: item,
                                         onRetry: { model.retry(item.id) },
                                         onReveal: { model.reveal(item) },
                                         onRemove: { model.remove(item.id) })
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.15))
            )
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            if let payload = model.payloadProgress {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: payload.fraction)
                        .progressViewStyle(.linear)
                    HStack {
                        Text(model.payloadStatusText)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(payload.completed)/\(payload.total)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
            }

            HStack(spacing: 12) {
                Image(systemName: model.settings.autoWatch ? "eye" : "eye.slash")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                Text(model.watcherStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Button {
                    model.openDropFolder()
                } label: {
                    Label("Open drop folder", systemImage: "folder")
                }
                .controlSize(.small)

                Button {
                    model.syncPayload()
                } label: {
                    if model.isSyncingPayload {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                            Text("Syncing…")
                        }
                    } else {
                        Label("Sync Configs & Fonts Wirelessly", systemImage: "arrow.up.arrow.down.circle")
                    }
                }
                .controlSize(.small)
                .disabled(model.isSyncingPayload)
                .help("Copies payload/koreader → /mnt/us/koreader and payload/fonts → /mnt/us/fonts over SSH. Nothing is deleted.")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    // MARK: Drag & drop

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let collector = URLColl()
        let folderModeFallback = false

        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    collector.append(url)
                }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            let urls = collector.urls
            guard !urls.isEmpty else { return }
            if folderModeFallback { return }
            model.enqueue(urls: urls)
        }
        return true
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.pdf, UTType(filenameExtension: "epub") ?? .data]
        panel.prompt = "Queue"
        panel.message = "Choose PDF or EPUB files to convert and send"
        if panel.runModal() == .OK {
            model.enqueue(urls: panel.urls)
        }
    }
}

/// Tiny thread-safe URL collector for NSItemProvider callbacks.
private final class URLColl: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    func append(_ url: URL) {
        lock.lock(); storage.append(url); lock.unlock()
    }

    var urls: [URL] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

// MARK: - Queue row

struct QueueRow: View {
    let item: TransferItem
    let onRetry: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    @StateObject private var ui = HoverUIState()

    private var iconName: String {
        item.sourcePath.lowercased().hasSuffix(".pdf") ? "doc.richtext" : "book.closed"
    }

    private var stateColor: Color {
        switch item.state {
        case .queued: return .secondary
        case .converting: return .blue
        case .sending: return .purple
        case .done: return .green
        case .failed: return .red
        }
    }

    private var thumb: NSImage? {
        guard item.sourcePath.lowercased().hasSuffix(".pdf") else { return nil }
        return PDFThumbnailCache.shared.thumbnail(for: item.sourcePath)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let thumb {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 30, height: 40)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.25)))
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 40)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    stateBadge
                    Spacer(minLength: 4)
                    if item.state == .failed {
                        Button("Retry", action: onRetry)
                            .controlSize(.mini)
                    }
                    if item.state == .done {
                        Button {
                            onReveal()
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.mini)
                        .help("Reveal in Finder")
                    }
                    Button {
                        onRemove()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Remove from the queue")
                }

                HStack(spacing: 6) {
                    Text(item.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if item.state.isActive {
                    ProgressView(value: item.progress)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 340)
                }

                if !item.message.isEmpty {
                    Text(item.message)
                        .font(.caption2)
                        .foregroundStyle(item.state == .failed ? Color.red : Color.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ui.hovered ? Color.secondary.opacity(0.09) : Color.clear)
        )
        .onHover { ui.hovered = $0 }
    }

    private var stateBadge: some View {
        HStack(spacing: 4) {
            if item.state.isActive {
                ProgressView().controlSize(.mini).scaleEffect(0.55).frame(width: 10, height: 10)
            } else {
                Circle().fill(stateColor).frame(width: 6, height: 6)
            }
            Text(item.state.label)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(stateColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(stateColor.opacity(0.12), in: Capsule())
    }
}

// MARK: - PDF thumbnail cache

final class PDFThumbnailCache {
    static let shared = PDFThumbnailCache()
    private var cache: [String: NSImage] = [:]
    private let lock = NSLock()

    func thumbnail(for path: String) -> NSImage? {
        lock.lock()
        if let hit = cache[path] { lock.unlock(); return hit }
        lock.unlock()

        guard let doc = PDFDocumentLite.firstPageImage(path: path) else { return nil }
        lock.lock(); cache[path] = doc; lock.unlock()
        return doc
    }
}


// MARK: - Local view state boxes

final class DropUIState: ObservableObject {
    @Published var dropTargeted = false
}

final class HoverUIState: ObservableObject {
    @Published var hovered = false
}
