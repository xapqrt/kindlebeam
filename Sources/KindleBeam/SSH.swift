import Foundation

// MARK: - SSH plumbing

/// Everything needed to run ssh/scp/rsync against the Kindle's dropbear server.
struct SSHContext {
    var host: String
    var port: Int
    var user: String
    var keyPath: String
    var knownHostsPath: String
    var connectTimeout: Int
    var remoteBooksDir: String

    init(settings: Settings) {
        host = settings.effectiveHost
        port = settings.port
        user = settings.user.trimmingCharacters(in: .whitespacesAndNewlines)
        if user.isEmpty { user = "root" }
        keyPath = settings.expandedKeyPath
        knownHostsPath = settings.expandedKnownHostsPath
        connectTimeout = max(2, settings.connectTimeout)
        remoteBooksDir = settings.remoteBooksDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if remoteBooksDir.isEmpty { remoteBooksDir = "/mnt/us/Books" }
    }

    var destination: String { "\(user)@\(host)" }

    private var commonOptions: [String] {
        [
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "UserKnownHostsFile=\(knownHostsPath)",
            "-o", "IdentitiesOnly=yes",
            "-o", "ConnectTimeout=\(connectTimeout)",
            "-o", "NumberOfPasswordPrompts=0",
            "-o", "ServerAliveInterval=10",
            "-o", "ServerAliveCountMax=3",
            // No LogLevel=ERROR: scp wraps ssh and would only print "lost connection",
            // hiding the real cause from both the user and the error mapper.
        ]
    }

    /// ssh whose remote command is run under `/bin/sh -c`.
    func sshArguments(remoteCommand: String) -> [String] {
        ["-p", "\(port)", "-i", keyPath] + commonOptions + [destination, remoteCommand]
    }

    /// scp arguments in legacy (-O) protocol mode: dropbear implements SCP natively,
    /// and macOS OpenSSH defaults to SFTP which a minimal dropbear may not serve.
    /// remoteTarget is the full remote path (append "/" yourself to keep the
    /// local basename; pass an exact file path to rename on arrival).
    func scpArguments(local: String, remoteTarget: String) -> [String] {
        // No -q: it also silences ssh's own diagnostics, leaving only "lost connection".
        ["-O", "-P", "\(port)", "-i", keyPath]
            + commonOptions
            + [local, "\(destination):\(remoteTarget)"]
    }

    func rsyncArguments(local: String, remote: String) -> [String] {
        let sshCommand = (["ssh", "-p", "\(port)", "-i", keyPath] + commonOptions).joined(separator: " ")
        return ["-a", "--progress", "--stats", "--no-perms", "--human-readable",
                "-e", sshCommand, local, "\(destination):\(remote)"]
    }

    /// Human-readable explanation for the usual dropbear/Kindle failure modes.
    static func friendlyError(_ raw: String, host: String, port: Int) -> String {
        let text = raw.lowercased()

        func containsAny(_ needles: [String]) -> Bool {
            needles.contains { text.contains($0) }
        }

        if containsAny(["operation timed out", "connection timed out", "timed out"]) {
            return "The Kindle did not answer (timed out). It is probably asleep, off Wi-Fi, or KOReader's SSH server is not running. Wake the Kindle, open KOReader, start SSH, then retry."
        }
        if containsAny(["connection refused"]) {
            return "Connection refused on port \(port). The Kindle is reachable but nothing is listening — start KOReader's SSH server (port \(port))."
        }
        if containsAny(["host is down", "no route to host"]) {
            return "Host unreachable. Check that the Kindle is on the same Tailscale network and awake."
        }
        if containsAny(["could not resolve hostname", "nodename nor servname", "name or service not known"]) {
            return "Could not resolve \"\(host)\". Try the Tailscale 100.x.y.z address in Settings, or start Tailscale."
        }
        if containsAny(["permission denied", "publickey"]) {
            return "Permission denied (publickey). Install the public key on the Kindle: add ~/.ssh/kindlebeam_ed25519.pub to /mnt/us/koreader/settings/SSH/authorized_keys (KOReader: Tools → SSH server → authorize key)."
        }
        if containsAny(["host key verification failed", "remote host identification has changed"]) {
            return "Host key mismatch. Remove the stale entry: ssh-keygen -R \"[\(host)]:\(port)\" -f ~/.ssh/kindlebeam_known_hosts"
        }
        if containsAny(["no space left"]) {
            return "The Kindle is out of storage."
        }
        if containsAny(["not found", "no such file"]) {
            return "Remote path missing or command unavailable. Check the remote books folder in Settings."
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "SSH failed with no output." : trimmed
    }
}

// MARK: - Key management

enum SSHKeyManager {
    static var defaultKeyPath: String { Paths.expand("~/.ssh/kindlebeam_ed25519") }
    static var defaultPublicKeyPath: String { defaultKeyPath + ".pub" }
    static var defaultKnownHostsPath: String { Paths.expand("~/.ssh/kindlebeam_known_hosts") }

    static func publicKeyExists(at privateKeyPath: String = defaultKeyPath) -> Bool {
        FileManager.default.fileExists(atPath: privateKeyPath)
            && FileManager.default.fileExists(atPath: privateKeyPath + ".pub")
    }

    /// Creates the ed25519 key if absent. Never overwrites and never prints private material.
    @discardableResult
    static func ensureKey(at privateKeyPath: String = defaultKeyPath) async -> BeamResult<String> {
        if publicKeyExists(at: privateKeyPath) {
            return .success(privateKeyPath + ".pub")
        }

        let sshDir = (privateKeyPath as NSString).deletingLastPathComponent
        let fm = FileManager.default
        try? fm.createDirectory(atPath: sshDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sshDir)

        let result = await Shell.run("/usr/bin/ssh-keygen", [
            "-t", "ed25519", "-N", "", "-f", privateKeyPath, "-C", "kindlebeam@mac",
        ])

        guard result.ok else {
            return .failure("ssh-keygen failed: \(result.trimmedMessage)")
        }

        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateKeyPath)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: privateKeyPath + ".pub")
        return .success(privateKeyPath + ".pub")
    }

    /// Returns the armored public key text only, never private key bytes.
    static func publicKeyText(at privateKeyPath: String = defaultKeyPath) -> String? {
        try? String(contentsOfFile: privateKeyPath + ".pub", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func ensureKnownHosts(at path: String = defaultKnownHostsPath) {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
    }
}

// MARK: - Sending

enum Shipper {
    struct SendOutcome {
        var remotePath: String
        var log: String
    }

    /// Upload one file. ASCII-safe temp name first, then a remote `mv` to the real
    /// (possibly unicode / space-containing) name — dropbear's scp mangles quoting otherwise.
    static func send(
        file: URL,
        context: SSHContext,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async -> BeamResult<SendOutcome> {
        var log = ""
        progress(0.05, "Connecting to \(context.host):\(context.port)…")

        SSHKeyManager.ensureKnownHosts(at: context.knownHostsPath)

        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else {
            return .failure("Local file is gone: \(file.path)")
        }
        guard fm.isReadableFile(atPath: file.path) else {
            return .failure("Cannot read \(file.lastPathComponent) — grant Docs/Downloads access to KindleBeam in System Settings → Privacy & Security → Files and Folders.")
        }
        guard fm.fileExists(atPath: context.keyPath) else {
            return .failure("SSH key missing at \(context.keyPath). Open Settings → SSH key → Generate.")
        }

        let remoteDir = context.remoteBooksDir
        let mkdir = await Shell.run("/usr/bin/ssh", context.sshArguments(remoteCommand: "mkdir -p \(Shell.quote(remoteDir))"))
        log += mkdir.combined
        guard mkdir.ok else {
            return .failure(SSHContext.friendlyError(mkdir.combined, host: context.host, port: context.port))
        }

        progress(0.15, "Uploading \(file.lastPathComponent)…")

        // Upload under a plain ASCII name to avoid remote-shell quoting problems.
        let ext = file.pathExtension
        let tempName = "kb-" + UUID().uuidString.lowercased().prefix(8) + (ext.isEmpty ? "" : ".\(ext)")
        let tempRemote = remoteDir.hasSuffix("/") ? remoteDir + tempName : remoteDir + "/" + tempName

        let scp = await Shell.run("/usr/bin/scp", context.scpArguments(local: file.path, remoteTarget: tempRemote))
        log += "\n" + scp.combined
        guard scp.ok else {
            return .failure(SSHContext.friendlyError(scp.combined, host: context.host, port: context.port))
        }

        // If the temp name survived upload, rename to the real name.
        let finalName = file.lastPathComponent
        progress(0.85, "Finalising on the Kindle…")

        if tempRemote != (remoteDir.hasSuffix("/") ? remoteDir + finalName : remoteDir + "/" + finalName) {
            let cmd = "if [ -e \(Shell.quote(tempRemote)) ]; then mv -f \(Shell.quote(tempRemote)) \(Shell.quote(remoteDir + "/" + finalName)); fi"
            let mv = await Shell.run("/usr/bin/ssh", context.sshArguments(remoteCommand: cmd))
            log += "\n" + mv.combined
            guard mv.ok else {
                return .failure("Uploaded, but could not rename to \(finalName): \(mv.trimmedMessage)")
            }
        }

        let remotePath = remoteDir.hasSuffix("/") ? remoteDir + finalName : remoteDir + "/" + finalName
        progress(1.0, "Sent to \(remotePath)")
        return .success(SendOutcome(remotePath: remotePath, log: log))
    }

    /// Cheap reachability probe used by "Test connection".
    static func probe(context: SSHContext) async -> BeamResult<String> {
        SSHKeyManager.ensureKnownHosts(at: context.knownHostsPath)
        let result = await Shell.run("/usr/bin/ssh", context.sshArguments(remoteCommand: "uname -a; echo \"---\"; ls -d \(Shell.quote(context.remoteBooksDir)) 2>/dev/null || echo 'books dir missing (will be created)'"))
        if result.ok {
            return .success(result.combined.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .failure(SSHContext.friendlyError(result.combined, host: context.host, port: context.port))
    }
}
