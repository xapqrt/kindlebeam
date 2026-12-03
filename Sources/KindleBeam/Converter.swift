import Foundation
import PDFKit
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

// MARK: - Errors

enum ConversionError: LocalizedError {
    case cannotOpenPDF(String)
    case emptyPDF(String)
    case noTextExtracted
    case writeFailed(String)
    case zipFailed(String)
    case validationFailed(String)

    var errorDescription: String? {
        switch self {
        case .cannotOpenPDF(let p): return "Cannot open PDF: \(p)"
        case .emptyPDF(let p): return "PDF has no pages: \(p)"
        case .noTextExtracted:
            return "No extractable text found. This looks like a scanned PDF — use “Math / technical” (page images) or “Keep PDF”."
        case .writeFailed(let m): return "Write failed: \(m)"
        case .zipFailed(let m): return "zip failed: \(m)"
        case .validationFailed(let m): return "EPUB validation failed: \(m)"
        }
    }
}

// MARK: - Result

struct ConversionResult {
    var outputURL: URL
    var pageCount: Int
    var notes: [String]
}

// MARK: - Converter

enum PDFConverter {

    static let xmlEscapeMap: [Character: String] = [
        "&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", "'": "&apos;",
    ]

    static func escapeXML(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 16)
        for ch in s {
            if let e = xmlEscapeMap[ch] { out += e } else if ch == "\u{0}" { continue } else { out.append(ch) }
        }
        return out
    }

    // MARK: Entry point

    static func convert(
        pdf: URL,
        to outputDirectory: URL,
        mode: ConversionMode,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws -> ConversionResult {
        if mode == .keepPDF {
            return ConversionResult(outputURL: pdf, pageCount: 0, notes: ["Sent untouched."])
        }

        guard let document = PDFDocument(url: pdf) else {
            throw ConversionError.cannotOpenPDF(pdf.lastPathComponent)
        }
        guard document.pageCount > 0 else {
            throw ConversionError.emptyPDF(pdf.lastPathComponent)
        }

        let baseName = pdf.deletingPathExtension().lastPathComponent
        let metadata = BookMetadataExtractor.metadata(for: document, fileURL: pdf)

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let staging = outputDirectory
            .appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let notes: [String]
        switch mode {
        case .regular:
            notes = try buildReflowable(document: document, metadata: metadata, staging: staging, progress: progress)
        case .technical:
            notes = try buildFixedLayout(document: document, metadata: metadata, staging: staging, progress: progress)
        case .keepPDF:
            notes = []
        }

        progress?(0.9, "Packaging EPUB…")

        let epubURL = outputDirectory.appendingPathComponent(sanitizeFileName(baseName) + ".epub")
        try? FileManager.default.removeItem(at: epubURL)
        let zipResult = try EPUBPackager.zip(staging: staging, to: epubURL)
        let validationNotes = try EPUBPackager.validate(epub: epubURL)

        progress?(1.0, "EPUB ready")
        var allNotes = notes + validationNotes + zipResult.notes
        let authorNote = metadata.author.map { " — \($0)" } ?? " — no author"
        allNotes.append("Metadata: “\(metadata.title)”\(authorNote) [\(metadata.language)]")
        return ConversionResult(outputURL: epubURL, pageCount: document.pageCount, notes: allNotes)
    }

    static func sanitizeFileName(_ name: String) -> String {
        var cleaned = name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { cleaned = "document" }
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.isEmpty { cleaned = "document" }
        return cleaned
    }

    // MARK: - Layout-aware text extraction

    struct LayoutLine {
        var text: String
        var fontSize: CGFloat
        var minX: CGFloat
        var maxX: CGFloat
        var minY: CGFloat
        var pageIndex: Int
    }

    /// Reads one line per visual line, keeping font size and horizontal offset so
    /// headings, indents and paragraph gaps can be detected instead of guessed from
    /// raw string length.
    static func extractLayout(_ document: PDFDocument) -> [LayoutLine] {
        var result: [LayoutLine] = []

        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            var pageLines: [LayoutLine] = []

            let pageSelection = page.numberOfCharacters > 0
                ? page.selection(for: NSRange(location: 0, length: page.numberOfCharacters))
                : nil
            let lineSelections = pageSelection?.selectionsByLine() ?? []

            for selection in lineSelections {
                let raw = (selection.string ?? "")
                    .replacingOccurrences(of: "\u{00AD}", with: "")
                    .replacingOccurrences(of: "\u{FEFF}", with: "")
                let text = raw.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }

                var size: CGFloat = 0
                let attributed = selection.attributedString
                attributed?.enumerateAttribute(.font, in: NSRange(location: 0, length: attributed?.length ?? 0)) { value, range, _ in
                    if let font = value as? NSFont, font.pointSize > size {
                        size = font.pointSize
                    }
                }

                let bounds = selection.bounds(for: page)
                pageLines.append(LayoutLine(
                    text: text,
                    fontSize: size,
                    minX: bounds.minX,
                    maxX: bounds.maxX,
                    minY: bounds.minY,
                    pageIndex: pageIndex
                ))
            }

            // Some PDFs return nothing from selectionsByLine(): fall back to page.string.
            if pageLines.isEmpty, let raw = page.string, !raw.isEmpty {
                let split = raw.replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                var y: CGFloat = 0
                for piece in split {
                    let text = String(piece).trimmingCharacters(in: .whitespaces)
                    if text.isEmpty { y += 12; continue }
                    pageLines.append(LayoutLine(text: text, fontSize: 0,
                                                minX: 0, maxX: 0, minY: y, pageIndex: pageIndex))
                    y += 12
                }
            }

            result.append(contentsOf: pageLines)
        }

        // Fill in missing font sizes with the document's typical size.
        let known = result.filter { $0.fontSize > 0 }.map { $0.fontSize }
        let fallbackSize = median(known) ?? 11
        for index in result.indices where result[index].fontSize <= 0 {
            result[index].fontSize = fallbackSize
        }

        return result
    }

    static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    static func normalizeForCompare(_ s: String) -> String {
        let lowered = s.lowercased()
        let digits = lowered.map { $0.isNumber ? "#" : $0 }
        return String(digits).trimmingCharacters(in: .whitespaces)
    }

    static func isPageNumber(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return false }
        let stripped = t.replacingOccurrences(of: " ", with: "")
        if stripped.range(of: "^[0-9]{1,4}$", options: .regularExpression) != nil { return true }
        if stripped.range(of: "^[-–—]?[0-9]{1,4}[-–—]?$", options: .regularExpression) != nil { return true }
        if t.range(of: "^(page|p\\.)?\\s*[0-9]{1,4}\\s*(of|/)\\s*[0-9]{1,4}$",
                   options: [.regularExpression, .caseInsensitive]) != nil { return true }
        return false
    }

    /// Removes running headers/footers (lines repeating at page edges) and bare page numbers.
    static func strippedRunningHeads(_ lines: [LayoutLine]) -> (kept: [LayoutLine], removed: [String]) {
        var byPage: [Int: [LayoutLine]] = [:]
        for line in lines { byPage[line.pageIndex, default: []].append(line) }
        let pageCount = byPage.count
        guard pageCount > 0 else { return (lines, []) }

        var counter: [String: Int] = [:]
        for (_, pageLines) in byPage {
            guard let first = pageLines.first, let last = pageLines.last else { continue }
            counter[normalizeForCompare(first.text), default: 0] += 1
            if pageLines.count > 1 { counter[normalizeForCompare(last.text), default: 0] += 1 }
        }

        let threshold = max(2, Int((Double(pageCount) * 0.4).rounded(.up)))
        let repeated = Set(counter.filter { $0.value >= threshold && $0.key.count < 90 }.keys)

        var kept: [LayoutLine] = []
        var removed: [String] = []

        for (_, pageLines) in byPage.sorted(by: { $0.key < $1.key }) {
            for (i, line) in pageLines.enumerated() {
                let isEdge = (i == 0 || i == pageLines.count - 1)
                if isEdge && repeated.contains(normalizeForCompare(line.text)) {
                    removed.append(line.text)
                    continue
                }
                if isPageNumber(line.text) && (isEdge || line.fontSize <= 10.5) {
                    removed.append(line.text)
                    continue
                }
                kept.append(line)
            }
        }
        return (kept, Array(Set(removed)).sorted())
    }

    // MARK: - Paragraph & heading reconstruction

    struct Block {
        enum Kind { case heading, paragraph }
        var kind: Kind
        var level: Int
        var text: String
    }

    static let headingPattern = try! NSRegularExpression(
        pattern: "^(chapter|part|book|section|prologue|epilogue|introduction|conclusion|appendix|act)\\b",
        options: [.caseInsensitive]
    )

    static func buildBlocks(lines: [LayoutLine]) -> [Block] {
        guard !lines.isEmpty else { return [] }

        let bodySize = median(lines.map { $0.fontSize }) ?? 11
        let bodyLines = lines.filter { abs($0.fontSize - bodySize) < 0.6 }
        let leftMargin = bodyLines.map { $0.minX }.min() ?? (lines.map { $0.minX }.min() ?? 0)
        let medianWidth = median(bodyLines.map { $0.maxX - $0.minX }) ?? 400

        // Typical baseline-to-baseline distance, used to spot paragraph gaps.
        var gaps: [CGFloat] = []
        for (a, b) in zip(lines, lines.dropFirst()) where a.pageIndex == b.pageIndex && a.minY > b.minY {
            let gap = a.minY - b.minY
            if gap > 1 && gap < 60 && abs(a.fontSize - b.fontSize) < 0.6 { gaps.append(gap) }
        }
        let leading = median(gaps) ?? (bodySize * 1.35)

        var blocks: [Block] = []
        var paragraph: [String] = []
        var lastLine: LayoutLine?
        var previousWasHeading = false

        func flush() {
            guard !paragraph.isEmpty else { return }
            let joined = paragraph.joined(separator: " ")
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if !joined.isEmpty {
                blocks.append(Block(kind: .paragraph, level: 0, text: joined))
            }
            paragraph.removeAll()
        }

        func startsNewParagraph(_ line: LayoutLine) -> Bool {
            guard let previous = lastLine else { return true }
            if line.pageIndex != previous.pageIndex { return true }
            if previousWasHeading { return true }

            let sizeChanged = abs(line.fontSize - previous.fontSize) > 0.8
            if sizeChanged { return true }

            let gap = previous.minY - line.minY
            if gap > leading * 1.45 { return true }

            // First-line indent relative to the page's left margin.
            if line.minX - leftMargin > 6 { return true }

            // Short final line of a justified block ends the paragraph.
            let previousWidth = previous.maxX - previous.minX
            if previousWidth < medianWidth * 0.72,
               let last = previous.text.last, ".!?:\"'”’".contains(last) {
                return true
            }
            return false
        }

        for line in lines {
            let text = line.text
            let largeFont = line.fontSize > bodySize * 1.18
            let shortLine = (line.maxX - line.minX) < medianWidth * 0.9

            let allCaps: Bool = {
                let letters = text.filter { $0.isLetter }
                guard letters.count >= 3 else { return false }
                let upper = letters.filter { $0.isUppercase }.count
                return Double(upper) / Double(letters.count) > 0.9 && text.count <= 60
            }()

            let matchesPattern = headingPattern.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)) != nil

            let isHeading = (largeFont && shortLine && text.count <= 90)
                || (allCaps && text.count <= 60)
                || (matchesPattern && shortLine && text.count <= 70)

            if isHeading {
                flush()
                let level = line.fontSize > bodySize * 1.35 ? 1 : (largeFont ? 2 : 1)
                blocks.append(Block(kind: .heading, level: level, text: text))
                previousWasHeading = true
                lastLine = line
                continue
            }

            let bullet = text.hasPrefix("•") || text.hasPrefix("·") || text.hasPrefix("- ") || text.hasPrefix("– ")

            if bullet || paragraph.isEmpty || startsNewParagraph(line) {
                flush()
            }

            // De-hyphenate across a line break.
            if let last = paragraph.last, last.hasSuffix("-"),
               let first = text.first, first.isLowercase, !last.hasSuffix("--") {
                var trimmed = last
                trimmed.removeLast()
                paragraph[paragraph.count - 1] = trimmed + text
            } else {
                paragraph.append(text)
            }

            previousWasHeading = false
            lastLine = line
        }
        flush()

        // Split headings that swallowed a run-on: keep them short.
        return blocks.filter { !$0.text.isEmpty }
    }

    // MARK: - Reflowable EPUB 3

    static func buildReflowable(
        document: PDFDocument,
        metadata: BookMetadata,
        staging: URL,
        progress: (@Sendable (Double, String) -> Void)?
    ) throws -> [String] {
        let title = metadata.title
        let language = metadata.language
        progress?(0.05, "Extracting text…")
        let rawLines = extractLayout(document)
        let (keptLines, removed) = strippedRunningHeads(rawLines)

        let totalChars = keptLines.reduce(0) { $0 + $1.text.count }
        guard totalChars > 20 else { throw ConversionError.noTextExtracted }

        progress?(0.3, "Rebuilding paragraphs…")
        let blocks = buildBlocks(lines: keptLines)
        guard !blocks.isEmpty else { throw ConversionError.noTextExtracted }

        // Split into chapters at top-level headings; otherwise into fixed-size chunks.
        var chapters: [[Block]] = []
        var current: [Block] = []
        let maxBlocksPerChapter = 120

        for block in blocks {
            // A level-1 heading opens a new chapter once there is content behind it.
            if block.kind == .heading && block.level <= 1 && !current.isEmpty && current.count > 4 {
                chapters.append(current)
                current = []
            }
            current.append(block)
            if current.count >= maxBlocksPerChapter {
                chapters.append(current)
                current = []
            }
        }
        if !current.isEmpty { chapters.append(current) }
        if chapters.isEmpty { chapters.append(blocks) }

        let fm = FileManager.default
        let oebps = staging.appendingPathComponent("OEBPS", isDirectory: true)
        let text = oebps.appendingPathComponent("text", isDirectory: true)
        let meta = staging.appendingPathComponent("META-INF", isDirectory: true)
        for dir in [staging, oebps, text, meta] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try "application/epub+zip".write(to: staging.appendingPathComponent("mimetype"),
                                        atomically: true, encoding: .utf8)

        let container = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        try container.write(to: meta.appendingPathComponent("container.xml"), atomically: true, encoding: .utf8)

        let css = """
        html, body { margin: 0; padding: 0; }
        body { font-family: "Georgia", "Iowan Old Style", serif; line-height: 1.5; padding: 0 6%; }
        h1 { font-size: 1.5em; line-height: 1.25; margin: 1.6em 0 0.8em; page-break-before: always; text-align: left; }
        h1:first-child { page-break-before: auto; }
        h2 { font-size: 1.15em; margin: 1.3em 0 0.5em; text-align: left; }
        p { margin: 0 0 0.85em; text-indent: 0; text-align: justify; hyphens: auto; }
        p + p { text-indent: 1.2em; }
        hr.pagebreak { border: none; margin: 1.2em 0; }
        """
        try css.write(to: oebps.appendingPathComponent("style.css"), atomically: true, encoding: .utf8)

        var manifest: [String] = []
        var spine: [String] = []
        var navItems: [(String, String)] = []

        progress?(0.5, "Writing chapters…")
        let chapterCount = chapters.count

        for (index, chapter) in chapters.enumerated() {
            let id = String(format: "chap%03d", index + 1)
            let href = "text/\(id).xhtml"
            var body = ""
            for block in chapter {
                switch block.kind {
                case .heading:
                    let tag = block.level <= 1 ? "h1" : "h2"
                    body += "<\(tag)>\(escapeXML(block.text))</\(tag)>\n"
                case .paragraph:
                    body += "<p>\(escapeXML(block.text))</p>\n"
                }
            }
            var chapterTitle = "Chapter \(index + 1)"
            if let heading = chapter.first(where: { $0.kind == .heading }) {
                chapterTitle = heading.text
            } else if let firstPara = chapter.first(where: { $0.kind == .paragraph }) {
                chapterTitle = String(firstPara.text.prefix(48))
            }

            let xhtml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="\(language)" lang="\(language)">
            <head>
              <meta charset="UTF-8"/>
              <title>\(escapeXML(chapterTitle))</title>
              <link rel="stylesheet" type="text/css" href="../style.css"/>
            </head>
            <body>
            \(body)</body>
            </html>
            """
            try xhtml.write(to: text.appendingPathComponent("\(id).xhtml"), atomically: true, encoding: .utf8)

            manifest.append("    <item id=\"\(id)\" href=\"\(href)\" media-type=\"application/xhtml+xml\"/>")
            spine.append("    <itemref idref=\"\(id)\"/>")
            navItems.append((chapterTitle, href))

            if chapterCount > 0 {
                progress?(0.5 + 0.3 * Double(index + 1) / Double(chapterCount), "Writing chapter \(index + 1) of \(chapterCount)…")
            }
        }

        let bookID = UUID().uuidString.lowercased()
        let navList = navItems.map { #"      <li><a href="\#($0.1)">\#(escapeXML($0.0))</a></li>"# }.joined(separator: "\n")

        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="\(language)" lang="\(language)">
        <head>
          <meta charset="UTF-8"/>
          <title>Contents</title>
          <link rel="stylesheet" type="text/css" href="style.css"/>
        </head>
        <body>
          <nav epub:type="toc" id="toc">
            <h1>Contents</h1>
            <ol>
        \(navList)
            </ol>
          </nav>
        </body>
        </html>
        """
        try nav.write(to: oebps.appendingPathComponent("nav.xhtml"), atomically: true, encoding: .utf8)

        let tocList = navItems.enumerated().map { idx, item in
            """
                <navPoint id="navPoint-\(idx + 1)" playOrder="\(idx + 1)">
                  <navLabel><text>\(escapeXML(item.0))</text></navLabel>
                  <content src="\(item.1)"/>
                </navPoint>
            """
        }.joined(separator: "\n")

        let ncx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <head>
            <meta name="dtb:uid" content="\(bookID)"/>
            <meta name="dtb:depth" content="1"/>
            <meta name="dtb:totalPageCount" content="0"/>
            <meta name="dtb:maxPageNumber" content="0"/>
          </head>
          <docTitle><text>\(escapeXML(title))</text></docTitle>
          <navMap>
        \(tocList)
          </navMap>
        </ncx>
        """
        try ncx.write(to: oebps.appendingPathComponent("toc.ncx"), atomically: true, encoding: .utf8)

        manifest.append("    <item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>")
        manifest.append("    <item id=\"ncx\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/>")
        manifest.append("    <item id=\"css\" href=\"style.css\" media-type=\"text/css\"/>")

        let opf = opfDocument(
            bookID: bookID,
            title: title,
            author: metadata.author,
            language: language,
            manifest: manifest,
            spine: spine,
            extraMetadata: "",
            extraSpineAttributes: " toc=\"ncx\""
        )
        try opf.write(to: oebps.appendingPathComponent("content.opf"), atomically: true, encoding: .utf8)

        var notes: [String] = ["Reflowable EPUB 3", "\(chapterCount) chapter(s) from \(document.pageCount) pages"]
        if !removed.isEmpty {
            notes.append("Stripped \(removed.count) repeated header/footer/page-number line(s)")
        }
        return notes
    }

    static var identifierUUID: String { UUID().uuidString.lowercased() }

    static func opfDocument(
        bookID: String,
        title: String,
        author: String?,
        language: String,
        manifest: [String],
        spine: [String],
        extraMetadata: String,
        extraSpineAttributes: String
    ) -> String {
        let modified = ISO8601DateFormatter().string(from: Date())
        var creatorLine = ""
        if let author, !author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            creatorLine = "    <dc:creator>\(escapeXML(author))</dc:creator>\n"
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid" xml:lang="\(language)">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="bookid">urn:uuid:\(bookID)</dc:identifier>
            <dc:title>\(escapeXML(title))</dc:title>
            <dc:language>\(language)</dc:language>
        \(creatorLine)    <meta property="dcterms:modified">\(modified)</meta>
            <meta name="generator" content="KindleBeam"/>
        \(extraMetadata)
          </metadata>
          <manifest>
        \(manifest.joined(separator: "\n"))
          </manifest>
          <spine\(extraSpineAttributes)>
        \(spine.joined(separator: "\n"))
          </spine>
        </package>
        """
    }

    // MARK: - Fixed-layout EPUB 3 (page images)

    static func buildFixedLayout(
        document: PDFDocument,
        metadata: BookMetadata,
        staging: URL,
        progress: (@Sendable (Double, String) -> Void)?
    ) throws -> [String] {
        let title = metadata.title
        let language = metadata.language
        let fm = FileManager.default
        let oebps = staging.appendingPathComponent("OEBPS", isDirectory: true)
        let pagesDir = oebps.appendingPathComponent("pages", isDirectory: true)
        let imagesDir = oebps.appendingPathComponent("images", isDirectory: true)
        let meta = staging.appendingPathComponent("META-INF", isDirectory: true)
        for dir in [staging, oebps, pagesDir, imagesDir, meta] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try "application/epub+zip".write(to: staging.appendingPathComponent("mimetype"),
                                        atomically: true, encoding: .utf8)

        let container = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        try container.write(to: meta.appendingPathComponent("container.xml"), atomically: true, encoding: .utf8)

        let targetWidth: CGFloat = 1264
        var manifest: [String] = []
        var spine: [String] = []
        var navItems: [(String, String)] = []

        let total = document.pageCount
        for index in 0..<total {
            guard let page = document.page(at: index) else { continue }
            let frac = Double(index) / Double(max(1, total))
            progress?(0.08 + 0.68 * frac, "Rendering page \(index + 1) of \(total)…")

            guard let rendered = renderPage(page: page, targetWidth: targetWidth) else { continue }
            let imageName = String(format: "page-%04d.png", index + 1)
            let imageURL = imagesDir.appendingPathComponent(imageName)
            try writePNG(rendered.image, to: imageURL)

            let pageID = String(format: "page%04d", index + 1)
            let pageHref = "pages/\(pageID).xhtml"
            let w = rendered.width
            let h = rendered.height

            let pageXHTML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="\(language)" lang="\(language)">
            <head>
              <meta charset="UTF-8"/>
              <title>Page \(index + 1)</title>
              <meta name="viewport" content="width=\(w), height=\(h)"/>
              <style>
                html, body { margin: 0; padding: 0; background: #fff; }
                img { display: block; width: \(w)px; height: \(h)px; }
              </style>
            </head>
            <body>
              <img src="../images/\(imageName)" alt="Page \(index + 1)"/>
            </body>
            </html>
            """
            try pageXHTML.write(to: pagesDir.appendingPathComponent("\(pageID).xhtml"),
                                atomically: true, encoding: .utf8)

            manifest.append("    <item id=\"\(pageID)\" href=\"\(pageHref)\" media-type=\"application/xhtml+xml\"/>")
            manifest.append("    <item id=\"img\(String(format: "%04d", index + 1))\" href=\"images/\(imageName)\" media-type=\"image/png\"/>")
            spine.append("    <itemref idref=\"\(pageID)\"/>")
            navItems.append(("Page \(index + 1)", pageHref))
        }

        guard !spine.isEmpty else { throw ConversionError.emptyPDF("no pages rendered") }

        let navList = navItems.map { #"      <li><a href="\#($0.1)">\#(escapeXML($0.0))</a></li>"# }.joined(separator: "\n")
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="\(language)" lang="\(language)">
        <head><meta charset="UTF-8"/><title>Contents</title></head>
        <body>
          <nav epub:type="toc" id="toc">
            <h1>Pages</h1>
            <ol>
        \(navList)
            </ol>
          </nav>
        </body>
        </html>
        """
        try nav.write(to: oebps.appendingPathComponent("nav.xhtml"), atomically: true, encoding: .utf8)
        manifest.append("    <item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>")

        let extraMetadata = """
            <meta property="rendition:layout">pre-paginated</meta>
            <meta property="rendition:orientation">portrait</meta>
            <meta property="rendition:spread">none</meta>
        """
        let opf = opfDocument(bookID: UUID().uuidString.lowercased(), title: title,
                              author: metadata.author, language: language,
                              manifest: manifest, spine: spine,
                              extraMetadata: extraMetadata, extraSpineAttributes: "")

        // Rendition metadata belongs in metadata, but PDOC/fixed-layout also uses the
        // prefix attribute; declaring the prefix keeps strict readers happy.
        let finalOPF = opf.replacingOccurrences(
            of: "version=\"3.0\" unique-identifier=\"bookid\"",
            with: "version=\"3.0\" unique-identifier=\"bookid\" prefix=\"rendition: http://www.idpf.org/vocab/rendition/#\""
        )
        try finalOPF.write(to: oebps.appendingPathComponent("content.opf"), atomically: true, encoding: .utf8)

        return ["Fixed-layout EPUB 3", "\(spine.count) page image(s) at \(Int(targetWidth))px wide"]
    }

    struct RenderedPage {
        var image: CGImage
        var width: Int
        var height: Int
    }

    static func renderPage(page: PDFPage, targetWidth: CGFloat) -> RenderedPage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 1, bounds.height > 1 else { return nil }

        let scale = targetWidth / bounds.width
        let pixelWidth = Int(targetWidth.rounded())
        let pixelHeight = Int((bounds.height * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: scale, y: scale)

        page.draw(with: .mediaBox, to: ctx)

        guard let raw = ctx.makeImage() else { return nil }
        let final = applyHighContrast(raw) ?? raw
        return RenderedPage(image: final, width: final.width, height: final.height)
    }

    /// Mild contrast/brightness lift so thin PDF hairlines survive downsampling.
    static func applyHighContrast(_ image: CGImage) -> CGImage? {
        guard let filter = CIFilter(name: "CIColorControls") else { return nil }
        let input = CIImage(cgImage: image)
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(1.12, forKey: kCIInputContrastKey)
        filter.setValue(0.02, forKey: kCIInputBrightnessKey)
        filter.setValue(0.0, forKey: kCIInputSaturationKey)
        guard let output = filter.outputImage else { return nil }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(output, from: input.extent)
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ConversionError.writeFailed("cannot create PNG at \(url.lastPathComponent)")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ConversionError.writeFailed("cannot finalise PNG at \(url.lastPathComponent)")
        }
    }
}

// MARK: - Packaging + validation

enum EPUBPackager {
    struct ZipResult { var notes: [String] }

    /// mimetype must be the first entry and stored uncompressed: -X0 → no extras, store.
    static func zip(staging: URL, to epub: URL) throws -> ZipResult {
        try? FileManager.default.removeItem(at: epub)

        let mimetype = Shell.runSyncHelper("/usr/bin/zip", ["-X0", epub.path, "mimetype"], cwd: staging)
        guard mimetype.ok else {
            throw ConversionError.zipFailed(mimetype.trimmedMessage)
        }

        let rest = Shell.runSyncHelper("/usr/bin/zip", ["-Xr9D", "-q", epub.path, "META-INF", "OEBPS"], cwd: staging)
        guard rest.ok else {
            throw ConversionError.zipFailed(rest.trimmedMessage)
        }

        return ZipResult(notes: [])
    }

    /// Runs the structure checks KOReader-compatible EPUBs need.
    static func validate(epub: URL) throws -> [String] {
        var notes: [String] = []

        let integrity = Shell.runSyncHelper("/usr/bin/unzip", ["-t", epub.path], cwd: nil)
        guard integrity.ok else {
            throw ConversionError.validationFailed("unzip -t: \(integrity.trimmedMessage)")
        }

        let list = Shell.runSyncHelper("/usr/bin/unzip", ["-Z1", epub.path], cwd: nil)
        guard list.ok else {
            throw ConversionError.validationFailed("cannot list archive: \(list.trimmedMessage)")
        }
        let entries = list.stdout.split(separator: "\n").map(String.init)
        guard let first = entries.first, first == "mimetype" else {
            throw ConversionError.validationFailed("first zip entry is \(entries.first ?? "nothing"), expected mimetype")
        }

        let mimetype = Shell.runSyncHelper("/usr/bin/unzip", ["-p", epub.path, "mimetype"], cwd: nil)
        guard mimetype.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "application/epub+zip" else {
            throw ConversionError.validationFailed("mimetype content is wrong")
        }

        let container = Shell.runSyncHelper("/usr/bin/unzip", ["-p", epub.path, "META-INF/container.xml"], cwd: nil)
        guard container.ok, container.stdout.contains("rootfile") else {
            throw ConversionError.validationFailed("META-INF/container.xml missing or malformed")
        }

        let opf = Shell.runSyncHelper("/usr/bin/unzip", ["-p", epub.path, "OEBPS/content.opf"], cwd: nil)
        guard opf.ok, opf.stdout.contains("<spine"), opf.stdout.contains("<metadata") else {
            throw ConversionError.validationFailed("content.opf missing or lacks metadata/spine")
        }

        // XML well-formedness of the key documents.
        let tmp = FileManager.default.temporaryDirectory
        for (name, xml) in [("container.xml", container.stdout), ("content.opf", opf.stdout)] {
            let url = tmp.appendingPathComponent("kb-\(UUID().uuidString)-\(name)")
            try xml.write(to: url, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: url) }
            let lint = Shell.runSyncHelper("/usr/bin/xmllint", ["--noout", url.path], cwd: nil)
            if !lint.ok {
                throw ConversionError.validationFailed("\(name) is not well-formed XML: \(lint.trimmedMessage)")
            }
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: epub.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        notes.append("Validated: \(entries.count) entries, \(TransferItem.byteString(size))")
        return notes
    }
}

extension Shell {
    /// Blocking variant, only used from code already running off the main thread
    /// (conversion runs inside a detached task).
    static func runSyncHelper(_ executable: String, _ arguments: [String], cwd: URL?) -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = cwd }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return ShellResult(status: -1, stdout: "", stderr: "launch failed: \(error.localizedDescription)")
        }

        // Drain concurrently to avoid pipe-buffer deadlock.
        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 15)

        return ShellResult(
            status: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
