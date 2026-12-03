import Foundation
import AppKit
import PDFKit

// MARK: - Headless CLI (used by the self-test and for scripting)

enum CLI {
    static let usage = """
    KindleBeam — PDF/EPUB beam to a Kindle over SSH

      KindleBeam                            start the app
      KindleBeam --convert <file.pdf> [--mode regular|technical|keep] [--out <dir>]
      KindleBeam --describe-metadata <file.pdf>
      KindleBeam --generate-key [--key <path>]
      KindleBeam --print-public-key [--key <path>]
      KindleBeam --version
    """

    /// Returns an exit code when this launch is a CLI invocation, nil for the GUI.
    static func runIfRequested() -> Int32? {
        let args = Array(CommandLine.arguments.dropFirst())
        guard !args.isEmpty else { return nil }
        guard args.contains("--convert") || args.contains("--version") || args.contains("--help")
                || args.contains("-h") || args.contains("--generate-key") || args.contains("--print-public-key")
                || args.contains("--describe-metadata")
        else {
            return nil   // e.g. launched by LaunchServices with -psn_… → normal GUI
        }

        if args.contains("--version") {
            print("KindleBeam 1.0")
            return 0
        }
        if args.contains("--help") || args.contains("-h") {
            print(usage)
            return 0
        }

        if let index = args.firstIndex(of: "--generate-key") {
            _ = index
            let keyPath = value(of: "--key", in: args) ?? SSHKeyManager.defaultKeyPath
            Paths.ensureDirectories()
            let semaphore = DispatchSemaphore(value: 0)
            var code: Int32 = 1
            Task {
                let result = await SSHKeyManager.ensureKey(at: keyPath)
                switch result {
                case .success(let pub):
                    print("public key: \(pub)")
                    code = 0
                case .failure(let message):
                    FileHandle.standardError.write(Data((message + "\n").utf8))
                }
                semaphore.signal()
            }
            semaphore.wait()
            return code
        }

        if args.contains("--print-public-key") {
            let keyPath = value(of: "--key", in: args) ?? SSHKeyManager.defaultKeyPath
            guard SSHKeyManager.publicKeyExists(at: keyPath),
                  let text = SSHKeyManager.publicKeyText(at: keyPath) else {
                FileHandle.standardError.write(Data("no key at \(keyPath).pub\n".utf8))
                return 1
            }
            print(keyPath + ".pub")
            print(text)
            return 0
        }

        if args.contains("--describe-metadata") {
            guard let path = value(of: "--describe-metadata", in: args) else {
                FileHandle.standardError.write(Data("--describe-metadata needs a file path\n".utf8))
                return 2
            }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.isReadableFile(atPath: url.path),
                  let document = PDFDocument(url: url) else {
                FileHandle.standardError.write(Data("cannot read \(url.path)\n".utf8))
                return 2
            }
            let metadata = BookMetadataExtractor.metadata(for: document, fileURL: url)
            print("file: \(url.lastPathComponent)")
            print("title: \(metadata.title)")
            print("author: \(metadata.author ?? "")")
            print("language: \(metadata.language)")
            return 0
        }

        guard let input = value(of: "--convert", in: args) else {
            FileHandle.standardError.write(Data(("--convert needs a file path\n" + usage + "\n").utf8))
            return 2
        }

        let modeName = value(of: "--mode", in: args) ?? "regular"
        let normalizedMode: ConversionMode?
        switch modeName.lowercased() {
        case "regular", "reflow", "reflowable": normalizedMode = .regular
        case "technical", "math", "fixed", "fixedlayout", "fixed-layout": normalizedMode = .technical
        case "keep", "keeppdf", "keep-pdf", "pdf": normalizedMode = .keepPDF
        default: normalizedMode = ConversionMode(rawValue: modeName)
        }
        guard let mode = normalizedMode else {
            FileHandle.standardError.write(Data("unknown --mode \(modeName) (regular|technical|keep)\n".utf8))
            return 2
        }

        let inputURL = URL(fileURLWithPath: (input as NSString).expandingTildeInPath)
        guard FileManager.default.isReadableFile(atPath: inputURL.path) else {
            FileHandle.standardError.write(Data("cannot read \(inputURL.path)\n".utf8))
            return 2
        }

        let outDir: URL
        if let out = value(of: "--out", in: args) {
            outDir = URL(fileURLWithPath: (out as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            outDir = inputURL.deletingLastPathComponent()
        }
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        do {
            let result = try PDFConverter.convert(
                pdf: inputURL,
                to: outDir,
                mode: mode,
                progress: { fraction, note in
                    FileHandle.standardError.write(Data(String(format: "  [%.0f%%] %@\n", fraction * 100, note).utf8))
                }
            )
            print("input: \(inputURL.path)")
            print("mode: \(mode.rawValue)")
            print("pages: \(result.pageCount)")
            print("output: \(result.outputURL.path)")
            if !result.notes.isEmpty {
                print("notes: \(result.notes.joined(separator: " | "))")
            }
            return 0
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            FileHandle.standardError.write(Data("conversion failed: \(message)\n".utf8))
            return 1
        }
    }

    private static func value(of flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }
}
