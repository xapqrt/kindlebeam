import Foundation

// MARK: - Tailscale detection (read-only; never logs in)

enum Tailscale {
    static let appPaths = [
        "/Applications/Tailscale.app",
        "/Applications/Tailscale (App Store).app",
    ]

    static let cliCandidates = [
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    static func cliPath() -> String? {
        cliCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func appInstalled() -> Bool {
        appPaths.contains { FileManager.default.fileExists(atPath: $0) }
    }

    /// Reads `tailscale status --json` and `tailscale ip -4`. Unprivileged, no login attempt.
    static func probe() async -> TailscaleInfo {
        var info = TailscaleInfo()
        info.appInstalled = appInstalled()
        info.cliPath = cliPath()

        guard let cli = info.cliPath else {
            info.message = info.appInstalled
                ? "Tailscale app found but no CLI binary — status unavailable."
                : "Tailscale is not installed. Install it from tailscale.com/download to reach the Kindle by name."
            return info
        }

        let status = await Shell.run(cli, ["status", "--json"], timeout: 12)
        if status.ok, let data = status.stdout.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            info.backendState = obj["BackendState"] as? String
            if let selfNode = obj["Self"] as? [String: Any] {
                info.selfDNSName = (selfNode["DNSName"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if let ips = selfNode["TailscaleIPs"] as? [String],
                   let v4 = ips.first(where: { $0.contains(".") }) {
                    info.selfIPv4 = v4
                }
            }
            if let peers = obj["Peer"] as? [String: Any] {
                info.peerCount = peers.count
            }
        } else {
            info.backendState = "unavailable"
            info.message = info.appInstalled
                ? "Tailscale CLI present but status is unavailable (daemon not running?)."
                : "tailscale CLI found at \(cli), but the GUI app is not installed — status is unavailable."
        }

        if info.selfIPv4 == nil {
            let ip = await Shell.run(cli, ["ip", "-4"], timeout: 8)
            if ip.ok {
                info.selfIPv4 = ip.stdout.split(separator: "\n").first.map(String.init)?
                    .trimmingCharacters(in: .whitespaces)
            }
        }

        var bits: [String] = []
        if info.backendState == "Running" {
            bits.append("state Running")
        } else if let state = info.backendState {
            bits.append("state \(state)")
        }
        if let ip = info.selfIPv4 { bits.append("this Mac \(ip)") }
        bits.append("\(info.peerCount) peer(s)")
        info.message = bits.joined(separator: " · ")
        return info
    }

    /// Checks whether a hostname resolves locally (MagicDNS / DNS lookup).
    static func resolve(_ host: String) async -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let result = await Shell.run("/usr/bin/dscacheutil", ["-q", "host", "-a", "name", trimmed], timeout: 8)
        if result.ok {
            for line in result.stdout.split(separator: "\n") {
                let line = line.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("ip_address:") {
                    return line.replacingOccurrences(of: "ip_address:", with: "")
                        .trimmingCharacters(in: .whitespaces)
                }
            }
        }
        // Fall back to a plain ping-less DNS query.
        let host = await Shell.run("/usr/bin/host", [trimmed], timeout: 8)
        for line in host.stdout.split(separator: "\n") where line.contains("has address") {
            return line.replacingOccurrences(of: "has address", with: "")
                .trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}
