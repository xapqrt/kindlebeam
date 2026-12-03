import Foundation

// MARK: - Drop-folder watcher (DispatchSource + rescan diff)

/// Watches a folder for new PDF/EPUB files. Uses a DispatchSource on the directory
/// (vnode write events) plus a snapshot diff, because directory events do not say
/// *which* file changed. A rescan also catches anything added while the app was closed.
final class DropWatcher {
    static let supportedExtensions: Set<String> = ["pdf", "epub"]

    private var source: DispatchSourceFileSystemObject?
    private var fileDescriptor: CInt = -1
    private var known: Set<String> = []
    private var pendingStability: [String: (size: Int64, mtime: Date, firstSeen: Date)] = [:]
    private var debounceWorkItem: DispatchWorkItem?
    private var stabilityTimer: DispatchSourceTimer?

    private let folder: URL
    private let queue = DispatchQueue(label: "com.xapqrt.kindlebeam.watcher", qos: .utility)
    private let onNewFiles: ([URL]) -> Void
    private let onError: (String) -> Void

    private(set) var lastScanCount: Int = 0

    init(folder: URL, onNewFiles: @escaping ([URL]) -> Void, onError: @escaping (String) -> Void) {
        self.folder = folder
        self.onNewFiles = onNewFiles
        self.onError = onError
    }

    func start() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            onError("Cannot create \(folder.path): \(error.localizedDescription)")
            return
        }

        // Seed the known set so existing files are queued once, then watched.
        let initial = scan()
        known = Set(initial.map { $0.path })
        if !initial.isEmpty {
            onNewFiles(initial)
        }

        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else {
            onError("Cannot watch \(folder.path) (open failed — check Privacy & Security → Files and Folders for KindleBeam). Falling back to 5s polling.")
            startPollingFallback()
            return
        }
        fileDescriptor = fd

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .attrib],
            queue: queue
        )
        src.setEventHandler { [weak self] in
            self?.scheduleRescan()
        }
        src.setCancelHandler { [weak self] in
            guard let self, self.fileDescriptor >= 0 else { return }
            close(self.fileDescriptor)
            self.fileDescriptor = -1
        }
        source = src
        src.resume()

        startPollingFallback(interval: 20)
    }

    func stop() {
        source?.cancel()
        source = nil
        stabilityTimer?.cancel()
        stabilityTimer = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
    }

    deinit { stop() }

    // MARK: Scan

    private func scan() -> [URL] {
        let fm = FileManager.default
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            )
            didReportScanError = false
        } catch {
            if !didReportScanError {
                didReportScanError = true
                onError("Cannot read \(folder.path): \(error.localizedDescription). Allow KindleBeam under System Settings → Privacy & Security → Files and Folders.")
            }
            return []
        }

        var found: [URL] = []
        for url in entries {
            let ext = url.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            found.append(url)
        }
        lastScanCount = found.count
        return found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func scheduleRescan() {
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.rescan()
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func rescan() {
        let current = scan()
        let currentPaths = Set(current.map { $0.path })
        let newPaths = currentPaths.subtracting(known)

        if !newPaths.isEmpty {
            // Only hand over files whose size has settled, so a half-copied file is not queued.
            checkStability(candidates: current.filter { newPaths.contains($0.path) })
        }

        known.formIntersection(currentPaths)
        known.formUnion(currentPaths)
    }

    /// Waits until each candidate's size/mtime is unchanged for ~1s (or 8s elapses).
    private func checkStability(candidates: [URL]) {
        let fm = FileManager.default
        var ready: [URL] = []
        let now = Date()

        for url in candidates {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs?[.modificationDate] as? Date) ?? now

            if let prev = pendingStability[url.path] {
                let settled = prev.size == size && prev.mtime == mtime
                if settled || now.timeIntervalSince(prev.firstSeen) > 8 {
                    ready.append(url)
                    pendingStability.removeValue(forKey: url.path)
                } else {
                    pendingStability[url.path] = (size, mtime, prev.firstSeen)
                }
            } else {
                pendingStability[url.path] = (size, mtime, now)
            }
        }

        if !ready.isEmpty {
            onNewFiles(ready.sorted { $0.lastPathComponent < $1.lastPathComponent })
        }

        if !pendingStability.isEmpty {
            ensureStabilityTimer()
        }
    }

    private func ensureStabilityTimer() {
        guard stabilityTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.7, repeating: 0.7, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let urls = self.pendingStability.keys.map { URL(fileURLWithPath: $0) }
            if urls.isEmpty {
                self.stabilityTimer?.cancel()
                self.stabilityTimer = nil
                return
            }
            self.checkStability(candidates: urls)
        }
        stabilityTimer = timer
        timer.resume()
    }

    // MARK: Polling fallback

    /// Belt and braces: a slow poll catches missed vnode events (network volumes, TCC oddities).
    private func startPollingFallback(interval: TimeInterval = 5) {
        guard pollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.rescan()
        }
        timer.resume()
        pollTimer = timer
    }

    private var pollTimer: DispatchSourceTimer?
    private var didReportScanError = false
}
