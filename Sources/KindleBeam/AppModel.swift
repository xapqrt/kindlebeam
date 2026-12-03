import Foundation
import SwiftUI
import AppKit

// MARK: - App model

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var items: [TransferItem] = []
    @Published var settings: Settings {
        didSet {
            persistSettings()
            if oldValue.watchFolder != settings.watchFolder || oldValue.autoWatch != settings.autoWatch {
                restartWatcher()
            }
        }
    }

    @Published private(set) var tailscale = TailscaleInfo()
    @Published private(set) var tailscaleBusy = false
    @Published private(set) var keyConfigured = false
    @Published var keyStatusText = ""
    @Published private(set) var publicKeyText: String?

    @Published private(set) var connectionState: ProbeState = .idle
    @Published private(set) var isDraining = false
    @Published var payloadProgress: PayloadProgress?
    @Published var payloadStatusText = "Not synced yet"
    @Published private(set) var isSyncingPayload = false
    @Published private(set) var activity: [String] = []
    @Published private(set) var watcherStatus = "Not watching"

    enum ProbeState: Equatable {
        case idle
        case checking
        case ok(String)
        case failed(String)

        var text: String {
            switch self {
            case .idle: return "Connection not tested"
            case .checking: return "Testing connection…"
            case .ok(let d): return d
            case .failed(let m): return m
            }
        }
    }

    private var watcher: DropWatcher?
    private var drainTask: Task<Void, Never>?
    private let log = AppLog()

    // MARK: Init

    init() {
        Paths.ensureDirectories()
        Paths.ensureDirectories()
        PayloadSync.ensurePayloadScaffold()

        if let data = try? Data(contentsOf: Paths.settingsFile),
           let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            settings = decoded
        } else {
            settings = Settings()
        }

        loadQueue()
        // Anything interrupted by a quit goes back to queued so it can be retried.
        for index in items.indices where items[index].state == .converting || items[index].state == .sending {
            items[index].state = .queued
            items[index].message = "Interrupted — requeued"
            items[index].progress = 0
        }

        keyConfigured = SSHKeyManager.publicKeyExists(at: settings.expandedKeyPath)
        publicKeyText = SSHKeyManager.publicKeyText(at: settings.expandedKeyPath)
        keyStatusText = keyConfigured
            ? "Key ready: \(settings.expandedKeyPath).pub"
            : "No key yet — it will be generated on first send."

        restartWatcher()

        Task { await bootstrap() }
    }

    private func bootstrap() async {
        if !keyConfigured {
            let result = await SSHKeyManager.ensureKey(at: settings.expandedKeyPath)
            switch result {
            case .success(let pubPath):
                keyConfigured = true
                publicKeyText = SSHKeyManager.publicKeyText(at: settings.expandedKeyPath)
                keyStatusText = "Generated key: \(pubPath)"
                appendActivity("Generated ed25519 key at \(pubPath)")
            case .failure(let message):
                keyStatusText = message
                appendActivity(message)
            }
        }
        await refreshTailscale()
    }

    // MARK: Persistence

    private func persistSettings() {
        do {
            let data = try JSONEncoder().encode(settings)
            try data.write(to: Paths.settingsFile, options: .atomic)
        } catch {
            appendActivity("Could not save settings: \(error.localizedDescription)")
        }
    }

    private func saveQueue() {
        do {
            let data = try JSONEncoder().encode(items)
            try data.write(to: Paths.queueFile, options: .atomic)
        } catch {
            // Non-fatal: the queue is convenience state only.
        }
    }

    private func loadQueue() {
        guard let data = try? Data(contentsOf: Paths.queueFile),
              let decoded = try? JSONDecoder().decode([TransferItem].self, from: data) else { return }
        items = Array(decoded.prefix(200))
    }

    // MARK: Activity log

    func appendActivity(_ message: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        activity.append("[\(stamp)] \(message)")
        if activity.count > 400 { activity.removeFirst(activity.count - 400) }
        log.write(message)
    }

    // MARK: Watcher

    private func restartWatcher() {
        watcher?.stop()
        watcher = nil
        guard settings.autoWatch else {
            watcherStatus = "Watching disabled"
            return
        }
        let folder = URL(fileURLWithPath: settings.expandedWatchFolder)
        let w = DropWatcher(
            folder: folder,
            onNewFiles: { [weak self] urls in
                Task { @MainActor in
                    self?.handleDroppedFiles(urls, source: "folder")
                }
            },
            onError: { [weak self] message in
                Task { @MainActor in
                    self?.watcherStatus = message
                    self?.appendActivity(message)
                }
            }
        )
        watcher = w
        w.start()
        watcherStatus = "Watching \(folder.path)"
    }

    // MARK: Queue

    func enqueue(urls: [URL], mode: ConversionMode? = nil) {
        let fm = FileManager.default
        var added = 0
        for url in urls {
            var isDir: ObjCBool = false
            let standardized = url.standardizedFileURL

            if fm.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue {
                // Expand a dropped folder into its supported files.
                let children = (try? fm.contentsOfDirectory(at: standardized,
                                                            includingPropertiesForKeys: nil,
                                                            options: [.skipsHiddenFiles])) ?? []
                let supported = children.filter { DropWatcher.supportedExtensions.contains($0.pathExtension.lowercased()) }
                if !supported.isEmpty {
                    enqueue(urls: supported, mode: mode)
                    added += supported.count
                }
                continue
            }

            let ext = standardized.pathExtension.lowercased()
            guard DropWatcher.supportedExtensions.contains(ext) else {
                appendActivity("Skipped \(standardized.lastPathComponent) — only PDF and EPUB are supported")
                continue
            }
            if items.contains(where: { $0.sourcePath == standardized.path && ($0.state == .queued || $0.state.isActive) }) {
                continue
            }

            let attrs = try? fm.attributesOfItem(atPath: standardized.path)
            let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

            var item = TransferItem(
                sourcePath: standardized.path,
                displayName: standardized.lastPathComponent,
                mode: mode ?? settings.mode
            )
            item.bytes = bytes
            items.insert(item, at: 0)
            added += 1
        }

        if added > 0 {
            saveQueue()
            appendActivity("Queued \(added) file(s)")
            kick()
        }
    }

    private func handleDroppedFiles(_ urls: [URL], source: String) {
        guard !urls.isEmpty else { return }
        appendActivity("\(source == "folder" ? "Drop folder" : "Drop") found \(urls.count) new file(s)")
        enqueue(urls: urls)
    }

    func dropFolderFiles() -> [URL] {
        let folder = URL(fileURLWithPath: settings.expandedWatchFolder)
        let children = (try? FileManager.default.contentsOfDirectory(at: folder,
                                                                     includingPropertiesForKeys: nil,
                                                                     options: [.skipsHiddenFiles])) ?? []
        return children.filter { DropWatcher.supportedExtensions.contains($0.pathExtension.lowercased()) }
    }

    func retry(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = .queued
        items[index].message = "Retry queued"
        items[index].progress = 0
        items[index].attempts += 1
        saveQueue()
        kick()
    }

    func retryAllFailed() {
        var changed = false
        for index in items.indices where items[index].state == .failed {
            items[index].state = .queued
            items[index].message = "Retry queued"
            items[index].progress = 0
            items[index].attempts += 1
            changed = true
        }
        if changed {
            saveQueue()
            kick()
        }
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        saveQueue()
    }

    func clearFinished() {
        items.removeAll { $0.state == .done }
        saveQueue()
    }

    func reveal(_ item: TransferItem) {
        let url = item.primaryArtifactURL ?? item.sourceURL
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openDropFolder() {
        let folder = URL(fileURLWithPath: settings.expandedWatchFolder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func openPayloadFolder() {
        PayloadSync.ensurePayloadScaffold()
        NSWorkspace.shared.open(Paths.payload)
    }

    // MARK: Queue draining

    func kick() {
        guard !isDraining else { return }
        isDraining = true
        drainTask = Task { [weak self] in
            await self?.drain()
            await MainActor.run { self?.isDraining = false }
        }
    }

    private func drain() async {
        while !Task.isCancelled {
            guard let next = items.first(where: { $0.state == .queued }) else { break }
            await process(id: next.id)
        }
    }

    private func mutate(_ id: UUID, _ change: (inout TransferItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
        saveQueue()
    }

    private func process(id: UUID) async {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let sourceURL = item.sourceURL
        let mode = item.mode
        let isPDF = sourceURL.pathExtension.lowercased() == "pdf"

        mutate(id) {
            $0.state = .converting
            $0.progress = 0.02
            $0.message = mode == .keepPDF ? "Preparing PDF…" : "Reading \(sourceURL.lastPathComponent)…"
        }

        // ---- Convert (off the main thread) ----
        var artifact: URL?
        var conversionNotes: [String] = []

        if mode == .keepPDF || !isPDF {
            artifact = sourceURL
            mutate(id) {
                $0.progress = 0.35
                $0.message = isPDF ? "Using the original PDF" : "EPUB sent as-is"
            }
        } else {
            let outputDirectory = Paths.converted
                .appendingPathComponent("\(UUID().uuidString.prefix(8))", isDirectory: true)
            let source = sourceURL
            let progressHandler: @Sendable (Double, String) -> Void = { [weak self] fraction, note in
                Task { @MainActor in
                    self?.mutate(id) {
                        $0.progress = max(0.05, min(0.95, fraction))
                        $0.message = note
                    }
                }
            }

            let result: Result<ConversionResult, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let converted = try PDFConverter.convert(
                        pdf: source,
                        to: outputDirectory,
                        mode: mode,
                        progress: progressHandler
                    )
                    return .success(converted)
                } catch {
                    return .failure(error)
                }
            }.value

            switch result {
            case .success(let conversion):
                artifact = conversion.outputURL
                conversionNotes = conversion.notes
                appendActivity("Converted \(sourceURL.lastPathComponent) → \(conversion.outputURL.lastPathComponent)")
            case .failure(let error):
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                fail(id, message: friendlyConversionError(message, source: sourceURL, mode: mode))
                return
            }
        }

        guard let artifact else {
            fail(id, message: "Conversion produced no output file")
            return
        }

        mutate(id) {
            $0.artifactPaths = [artifact.path]
            $0.progress = 0.98
            if !conversionNotes.isEmpty { $0.message = conversionNotes.joined(separator: " · ") }
        }

        guard settings.autoSend else {
            mutate(id) {
                $0.state = .done
                $0.progress = 1
                $0.message = "Converted only (auto-send off): \(artifact.lastPathComponent)"
                $0.finishedAt = Date()
            }
            return
        }

        // ---- Send ----
        mutate(id) {
            $0.state = .sending
            $0.progress = 0
            $0.message = "Connecting to \(self.settings.effectiveHost):\(self.settings.port)…"
        }

        let context = SSHContext(settings: settings)
        let fileToSend = artifact
        let sendProgress: @Sendable (Double, String) -> Void = { [weak self] fraction, note in
            Task { @MainActor in
                self?.mutate(id) {
                    $0.progress = fraction
                    $0.message = note
                }
            }
        }

        let outcome = await Shipper.send(file: fileToSend, context: context, progress: sendProgress)

        switch outcome {
        case .success(let sent):
            mutate(id) {
                $0.state = .done
                $0.progress = 1
                $0.remotePath = sent.remotePath
                $0.message = "On the Kindle: \(sent.remotePath)"
                $0.finishedAt = Date()
            }
            appendActivity("Sent \(fileToSend.lastPathComponent) → \(sent.remotePath)")
            connectionState = .ok("Connected to \(context.host):\(context.port)")
        case .failure(let message):
            fail(id, message: friendlySendError(message))
            connectionState = .failed(message)
        }
    }

    private func fail(_ id: UUID, message: String) {
        mutate(id) {
            $0.state = .failed
            $0.progress = 0
            $0.message = message
            $0.finishedAt = Date()
        }
        appendActivity("Failed: \(message)")
    }

    private func friendlyConversionError(_ message: String, source: URL, mode: ConversionMode) -> String {
        if message.lowercased().contains("cannot open pdf") {
            return "Could not read \(source.lastPathComponent). If it lives in Documents/Downloads, allow KindleBeam in System Settings → Privacy & Security → Files and Folders."
        }
        if message.lowercased().contains("no extractable text") {
            return message + " (Or switch the mode to “Math / technical” or “Keep PDF”.)"
        }
        return message
    }

    private func friendlySendError(_ message: String) -> String {
        message
    }

    // MARK: Connection & Tailscale

    func testConnection() async {
        connectionState = .checking
        let context = SSHContext(settings: settings)
        SSHKeyManager.ensureKnownHosts(at: context.knownHostsPath)

        if let resolved = await Tailscale.resolve(context.host) {
            appendActivity("\(context.host) resolves to \(resolved)")
        } else {
            appendActivity("Could not resolve \(context.host) via DNS — trying SSH anyway")
        }

        let result = await Shipper.probe(context: context)
        switch result {
        case .success(let detail):
            let firstLine = detail.split(separator: "\n").first.map(String.init) ?? "connected"
            connectionState = .ok("Connected: \(firstLine)")
            appendActivity("Connection OK: \(detail.replacingOccurrences(of: "\n", with: " | "))")
        case .failure(let message):
            connectionState = .failed(message)
            appendActivity("Connection failed: \(message)")
        }
    }

    func refreshTailscale() async {
        tailscaleBusy = true
        tailscale = await Tailscale.probe()
        tailscaleBusy = false
    }

    // MARK: Key management

    func generateKeyIfNeeded() async {
        let result = await SSHKeyManager.ensureKey(at: settings.expandedKeyPath)
        switch result {
        case .success(let publicPath):
            keyConfigured = true
            publicKeyText = SSHKeyManager.publicKeyText(at: settings.expandedKeyPath)
            keyStatusText = "Key ready: \(publicPath)"
        case .failure(let message):
            keyConfigured = false
            keyStatusText = message
        }
    }

    func copyPublicKey() {
        guard let text = publicKeyText else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        appendActivity("Copied public key to the clipboard")
    }

    func copyPublicKeyPath() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(settings.expandedKeyPath + ".pub", forType: .string)
    }

    // MARK: Payload sync

    func syncPayload() {
        guard !isSyncingPayload else { return }
        isSyncingPayload = true
        payloadProgress = PayloadProgress(total: 0, completed: 0, currentFile: "", detail: "Starting…")
        payloadStatusText = "Starting…"

        let context = SSHContext(settings: settings)
        let progressHandler: @Sendable (Int, Int, String, String) -> Void = { [weak self] done, total, file, detail in
            Task { @MainActor in
                guard let self else { return }
                self.payloadProgress = PayloadProgress(total: total, completed: done,
                                                      currentFile: file, detail: detail)
                self.payloadStatusText = detail
            }
        }
        let logHandler: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor in self?.appendActivity(line) }
        }

        Task {
            let result = await PayloadSync.run(context: context, progress: progressHandler, log: logHandler)
            await MainActor.run {
                self.isSyncingPayload = false
                switch result {
                case .success(let outcome):
                    let mode = outcome.usedRsync ? "rsync" : "scp"
                    self.payloadStatusText = "Synced \(outcome.fileCount) file(s), \(TransferItem.byteString(outcome.bytes)) via \(mode)"
                    self.payloadProgress = PayloadProgress(total: outcome.fileCount,
                                                           completed: outcome.fileCount,
                                                           currentFile: "",
                                                           detail: self.payloadStatusText)
                    self.connectionState = .ok("Connected to \(context.host):\(context.port)")
                    self.appendActivity("Payload sync: \(self.payloadStatusText)")
                    for warning in outcome.warnings { self.appendActivity(warning) }
                case .failure(let message):
                    self.payloadStatusText = "Sync failed: \(message)"
                    self.payloadProgress = nil
                    self.connectionState = .failed(message)
                    self.appendActivity("Payload sync failed: \(message)")
                }
            }
        }
    }
}

// MARK: - Error logging helper

final class AppLog {
    private let queue = DispatchQueue(label: "com.xapqrt.kindlebeam.applog")
    private let url = Paths.logFile

    init() {
        Paths.ensureDirectories()
    }

    func write(_ message: String) {
        queue.async { [url] in
            let line = "\(Date().ISO8601Format()) \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}
