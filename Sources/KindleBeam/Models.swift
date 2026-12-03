import Foundation

// MARK: - Transfer state machine

enum TransferState: String, Codable {
    case queued
    case converting
    case sending
    case done
    case failed

    var label: String {
        switch self {
        case .queued: return "Queued"
        case .converting: return "Converting"
        case .sending: return "Sending"
        case .done: return "Done"
        case .failed: return "Failed"
        }
    }

    var isActive: Bool {
        self == .converting || self == .sending
    }
}

// MARK: - Conversion modes

enum ConversionMode: String, Codable, CaseIterable, Identifiable {
    case regular
    case technical
    case keepPDF

    var id: String { rawValue }

    var title: String {
        switch self {
        case .regular: return "Regular book"
        case .technical: return "Math / technical"
        case .keepPDF: return "Keep PDF"
        }
    }

    var blurb: String {
        switch self {
        case .regular:
            return "Reflowable EPUB 3: text extracted, paragraphs and headings rebuilt, page numbers and running headers stripped."
        case .technical:
            return "Fixed-layout EPUB 3: every page rendered to a high-contrast PNG at ~1264px wide, page geometry preserved."
        case .keepPDF:
            return "Send the original PDF untouched. Best for dense maths and diagrams — KOReader shows PDFs natively."
        }
    }

    var shortBlurb: String {
        switch self {
        case .regular: return "reflowable EPUB"
        case .technical: return "fixed-layout EPUB"
        case .keepPDF: return "original PDF"
        }
    }
}

// MARK: - Queue item

struct TransferItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var sourcePath: String
    var displayName: String
    var mode: ConversionMode
    var state: TransferState = .queued
    var message: String = ""
    var progress: Double = 0
    var artifactPaths: [String] = []
    var remotePath: String = ""
    var bytes: Int64 = 0
    var createdAt: Date = Date()
    var finishedAt: Date?
    var attempts: Int = 0

    var sourceURL: URL { URL(fileURLWithPath: sourcePath) }

    var primaryArtifactURL: URL? {
        artifactPaths.first.map { URL(fileURLWithPath: $0) }
    }

    var subtitle: String {
        var parts: [String] = [mode.shortBlurb]
        if bytes > 0 { parts.append(Self.byteString(bytes)) }
        parts.append(createdAt.formatted(date: .abbreviated, time: .shortened))
        return parts.joined(separator: "  ·  ")
    }

    static func byteString(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        return f.string(fromByteCount: bytes)
    }
}

// MARK: - Settings

struct Settings: Codable, Equatable {
    var host: String = "kindle"
    var fallbackHost: String = ""
    var port: Int = 2222
    var user: String = "root"
    var keyPath: String = "~/.ssh/kindlebeam_ed25519"
    var knownHostsPath: String = "~/.ssh/kindlebeam_known_hosts"
    var remoteBooksDir: String = "/mnt/us/Books"
    var mode: ConversionMode = .regular
    var watchFolder: String = "~/Documents/KindleDrop"
    var autoWatch: Bool = true
    var autoSend: Bool = true
    var connectTimeout: Int = 8

    var expandedKeyPath: String { Paths.expand(keyPath) }
    var expandedKnownHostsPath: String { Paths.expand(knownHostsPath) }
    var expandedWatchFolder: String { Paths.expand(watchFolder) }

    /// Host actually used: falls back to the manual IP when the DNS name is unset.
    var effectiveHost: String {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !h.isEmpty { return h }
        return fallbackHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Paths

enum Paths {
    static func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    static var appSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("KindleBeam", isDirectory: true)
    }

    static var payload: URL { appSupport.appendingPathComponent("payload", isDirectory: true) }
    static var converted: URL { appSupport.appendingPathComponent("converted", isDirectory: true) }
    static var settingsFile: URL { appSupport.appendingPathComponent("settings.json") }
    static var queueFile: URL { appSupport.appendingPathComponent("queue.json") }
    static var logFile: URL { appSupport.appendingPathComponent("kindlebeam.log") }

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
    }

    static func ensureDirectories() {
        let fm = FileManager.default
        for dir in [appSupport, payload, converted,
                    payload.appendingPathComponent("koreader"),
                    payload.appendingPathComponent("fonts")] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

// MARK: - Tailscale

struct TailscaleInfo: Equatable {
    var cliPath: String?
    var appInstalled: Bool = false
    var backendState: String?
    var selfIPv4: String?
    var selfDNSName: String?
    var peerCount: Int = 0
    var message: String = "Not checked"

    var isInstalled: Bool { cliPath != nil || appInstalled }
    var isOnline: Bool { backendState == "Running" }

    var pillText: String {
        if !isInstalled { return "Tailscale: not installed" }
        switch backendState {
        case "Running": return "Tailscale: running"
        case "Stopped": return "Tailscale: stopped"
        case "NeedsLogin": return "Tailscale: login needed"
        case "NoState": return "Tailscale: no state"
        case .some(let s): return "Tailscale: \(s)"
        case .none: return "Tailscale: unknown"
        }
    }
}

// MARK: - Result with a plain-string failure (Result<String, String> is not allowed)

enum BeamResult<Success> {
    case success(Success)
    case failure(String)
}

// MARK: - Payload sync progress

struct PayloadProgress: Equatable {
    var total: Int = 0
    var completed: Int = 0
    var currentFile: String = ""
    var detail: String = ""

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, Double(completed) / Double(total))
    }
}
