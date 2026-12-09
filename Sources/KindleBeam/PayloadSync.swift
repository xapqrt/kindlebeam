import Foundation

// MARK: - Config & font payload sync

/// Copies ~/Library/Application Support/KindleBeam/payload/{koreader,fonts}
/// to /mnt/us/koreader and /mnt/us/fonts. Never deletes anything remotely.
enum PayloadSync {
    struct Mapping {
        var localSubfolder: String
        var remotePath: String
    }

    static let mappings: [Mapping] = [
        Mapping(localSubfolder: "koreader", remotePath: "/mnt/us/koreader"),
        Mapping(localSubfolder: "fonts", remotePath: "/mnt/us/fonts"),
    ]

    struct FilePlan {
        var relativePath: String
        var localURL: URL
        var remoteFile: String
    }

    struct Outcome {
        var fileCount: Int
        var bytes: Int64
        var log: String
        var usedRsync: Bool
        var warnings: [String]
    }

    /// Every regular file under payload/, mapped to its remote destination.
    static func plan() -> (files: [FilePlan], directories: [String], warnings: [String]) {
        let fm = FileManager.default
        var files: [FilePlan] = []
        var directories: [String] = []
        var warnings: [String] = []

        for mapping in mappings {
            let root = Paths.payload.appendingPathComponent(mapping.localSubfolder, isDirectory: true)
            guard fm.fileExists(atPath: root.path) else { continue }

            directories.append(mapping.remotePath)

            let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )

            while let url = enumerator?.nextObject() as? URL {
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
                if values?.isDirectory == true {
                    directories.append("\(mapping.remotePath)/\(relative)")
                } else if values?.isRegularFile == true {
                    files.append(FilePlan(
                        relativePath: "\(mapping.localSubfolder)/\(relative)",
                        localURL: url,
                        remoteFile: "\(mapping.remotePath)/\(relative)"
                    ))
                }
            }
        }

        if files.isEmpty {
            warnings.append("payload/ is empty — nothing to sync. Put files under \(Paths.payload.path)/koreader or /fonts.")
        }
        return (files, directories, warnings)
    }

    /// Uploads the payload. Tries rsync first (fast) and falls back to one scp per file
    /// when the Kindle has no rsync binary.
    static func run(
        context: SSHContext,
        progress: @escaping @Sendable (Int, Int, String, String) -> Void,
        log: @escaping @Sendable (String) -> Void
    ) async -> BeamResult<Outcome> {
        let (files, directories, warnings) = plan()
        guard !files.isEmpty else {
            return .failure(warnings.first ?? "Nothing to sync.")
        }

        SSHKeyManager.ensureKnownHosts(at: context.knownHostsPath)

        let total = files.count
        var logText = ""
        var uploadedBytes: Int64 = 0
        for file in files {
            let attrs = try? FileManager.default.attributesOfItem(atPath: file.localURL.path)
            uploadedBytes += (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        progress(0, total, "", "Checking SSH…")

        let probe = await Shell.run("/usr/bin/ssh", context.sshArguments(remoteCommand: "uname -s"))
        logText += probe.combined
        guard probe.ok else {
            return .failure(SSHContext.friendlyError(probe.combined, host: context.host, port: context.port))
        }

        // mkdir -p every destination directory (never touches existing content).
        let mkdirScript = directories
            .map { "mkdir -p \(Shell.quote($0))" }
            .joined(separator: " && ")
        if !mkdirScript.isEmpty {
            let mk = await Shell.run("/usr/bin/ssh", context.sshArguments(remoteCommand: mkdirScript))
            logText += "\n" + mk.combined
            guard mk.ok else {
                return .failure(SSHContext.friendlyError(mk.combined, host: context.host, port: context.port))
            }
        }

        // Does the Kindle have rsync?
        let rsyncProbe = await Shell.run("/usr/bin/ssh", context.sshArguments(
            remoteCommand: "command -v rsync >/dev/null 2>&1 && echo yes || echo no"
        ))
        let remoteHasRsync = rsyncProbe.stdout.contains("yes")

        if remoteHasRsync {
            log("Kindle has rsync — mirroring each payload folder (no --delete).")
            var rsyncWorked = true
            var completed = 0

            for mapping in mappings {
                let localDir = Paths.payload.appendingPathComponent(mapping.localSubfolder, isDirectory: true)
                guard FileManager.default.fileExists(atPath: localDir.path) else { continue }

                let inThisMapping = files.filter { $0.relativePath.hasPrefix(mapping.localSubfolder + "/") }.count
                progress(completed, total, mapping.localSubfolder + "/",
                         "rsync \(mapping.localSubfolder) → \(mapping.remotePath)")

                let args = context.rsyncArguments(local: localDir.path + "/", remote: mapping.remotePath + "/")
                let result = await Shell.run("/usr/bin/rsync", args, timeout: 900)
                logText += "\n" + result.combined

                if result.ok {
                    completed += inThisMapping
                    progress(completed, total, mapping.localSubfolder + "/",
                             "rsync \(mapping.localSubfolder) finished")
                } else {
                    rsyncWorked = false
                    log("rsync failed (\(result.trimmedMessage.prefix(200))). Falling back to scp.")
                    break
                }
            }

            if rsyncWorked {
                return .success(Outcome(fileCount: total, bytes: uploadedBytes, log: logText,
                                        usedRsync: true, warnings: warnings))
            }
        } else {
            log("Kindle has no rsync — uploading file by file with scp.")
        }

        // Per-file scp: accurate progress, no remote rsync needed.
        var done = 0
        for file in files {
            progress(done, total, file.relativePath, "Uploading \(file.relativePath)")

            let parentDir = (file.remoteFile as NSString).deletingLastPathComponent
            let mk = await Shell.run("/usr/bin/ssh", context.sshArguments(
                remoteCommand: "mkdir -p \(Shell.quote(parentDir))"
            ))
            guard mk.ok else {
                return .failure(SSHContext.friendlyError(mk.combined, host: context.host, port: context.port))
            }

            // ASCII-safe temp name, then remote mv to the real (possibly unicode) name.
            let ext = file.localURL.pathExtension
            let tempName = "kb-" + UUID().uuidString.lowercased().prefix(8) + (ext.isEmpty ? "" : ".\(ext)")
            let tempPath = parentDir + "/" + tempName

            let scp = await Shell.run("/usr/bin/scp",
                                      context.scpArguments(local: file.localURL.path, remoteTarget: parentDir + "/"),
                                      timeout: 600)
            logText += "\n" + scp.combined
            guard scp.ok else {
                return .failure(SSHContext.friendlyError(scp.combined, host: context.host, port: context.port))
            }

            let mv = await Shell.run("/usr/bin/ssh", context.sshArguments(
                remoteCommand: "if [ -e \(Shell.quote(tempPath)) ]; then mv -f \(Shell.quote(tempPath)) \(Shell.quote(file.remoteFile)); fi"
            ))
            guard mv.ok else {
                return .failure("Uploaded \(file.relativePath) but rename failed: \(mv.trimmedMessage)")
            }

            done += 1
            progress(done, total, file.relativePath, "Uploaded \(done) of \(total)")
        }

        return .success(Outcome(fileCount: total, bytes: uploadedBytes, log: logText,
                                usedRsync: false, warnings: warnings))
    }

    /// Creates payload/README.txt and the two subfolders on first run.
    static func ensurePayloadScaffold() {
        let fm = FileManager.default
        Paths.ensureDirectories()

        let readme = Paths.payload.appendingPathComponent("README.txt")
        if !fm.fileExists(atPath: readme.path) {
            let text = """
            KindleBeam payload
            ==================

            Everything here is copied to the Kindle with “Sync Configs & Fonts Wirelessly”.
            Nothing on the Kindle is ever deleted (no rsync --delete).

              payload/koreader/  ->  /mnt/us/koreader/
              payload/fonts/     ->  /mnt/us/fonts/

            Expected layout
            ---------------
              payload/koreader/settings/...          KOReader settings files
              payload/koreader/patches/...           KOReader user patches
              payload/koreader/plugins/...           extra KOReader plugins
              payload/fonts/MyFont-Regular.ttf       custom reading fonts
              payload/fonts/MyFont-Bold.ttf

            Notes
            -----
            * Subfolders are mirrored, so each file should sit at the path it
              should have on the Kindle.
            * KOReader picks up fonts from /mnt/us/fonts after a restart.
            * Existing Kindle files that are not in payload/ are left alone.
            * There is no exclude list: delete a file here to stop sending it.
            """
            try? text.write(to: readme, atomically: true, encoding: .utf8)
        }

        for sub in ["koreader", "fonts"] {
            let dir = Paths.payload.appendingPathComponent(sub, isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let placeholder = dir.appendingPathComponent(".keep")
            if !fm.fileExists(atPath: placeholder.path) {
                fm.createFile(atPath: placeholder.path, contents: Data())
            }
        }
    }
}
