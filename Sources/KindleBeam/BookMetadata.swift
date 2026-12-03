import Foundation
import PDFKit
import NaturalLanguage

// MARK: - Book metadata

/// Metadata written into the EPUB package document (content.opf).
///
/// Kindle and KOReader take the shelf title from `dc:title` and the author line
/// from `dc:creator`, so both need to be derived from the PDF itself rather than
/// from the raw download filename or a fixed placeholder.
struct BookMetadata: Equatable {
    var title: String
    var author: String?
    var language: String
}

enum BookMetadataExtractor {

    static let fallbackLanguage = "en"

    // MARK: Entry point

    static func metadata(for document: PDFDocument, fileURL: URL) -> BookMetadata {
        let attributes = document.documentAttributes ?? [:]
        let rawTitle = attributes[PDFDocumentAttribute.titleAttribute] as? String
        let rawAuthor = attributes[PDFDocumentAttribute.authorAttribute] as? String
        let fileName = fileURL.lastPathComponent

        let title = cleanPDFTitle(rawTitle, fileName: fileName) ?? titleFromFileName(fileName)
        let author = cleanAuthor(rawAuthor)
        let language = detectedLanguage(for: document) ?? fallbackLanguage

        return BookMetadata(title: title, author: author, language: language)
    }

    // MARK: Title from PDF metadata

    /// Accepts a PDF `/Title` only when it carries real information. Word exports,
    /// "Untitled", bare filenames and identifier soup all fall through to nil so the
    /// caller can derive a title from the filename instead.
    static func cleanPDFTitle(_ raw: String?, fileName: String) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }

        text = collapseWhitespace(text)
        text = stripDocumentToolPrefix(text)
        text = stripJunkAffixes(text)
        text = collapseWhitespace(text)
        text = trimSeparatorEdges(text)

        guard text.count >= 2, text.contains(where: { $0.isLetter }) else { return nil }

        let key = comparisonKey(text)
        guard key.count >= 2 else { return nil }

        // Bare placeholders that say nothing about the book.
        let lower = text.lowercased()
        if lower.hasPrefix("untitled") { return nil }
        let junkTitles: Set<String> = [
            "unknown", "unknown title", "no title", "title", "document", "new document",
            "document1", "pdf", "book", "ebook", "scan", "scanned document", "none", "null",
            "microsoft word document", "microsoft word", "word document", "1", "-",
        ]
        if junkTitles.contains(lower) { return nil }

        // Metadata that is just the filename is not metadata.
        let baseName = (fileName as NSString).deletingPathExtension
        if key == comparisonKey(baseName) { return nil }
        if key == comparisonKey(titleFromFileName(fileName)) { return nil }

        // Word/InDesign leftovers: "Report.docx", "book.indd", "scan.pdf".
        let documentExtensions = [".doc", ".docx", ".docm", ".indd", ".idml", ".qxd",
                                  ".rtf", ".txt", ".pdf", ".odt", ".pages", ".wpd"]
        if documentExtensions.contains(where: { lower.hasSuffix($0) }) { return nil }

        if looksLikeIdentifier(text) { return nil }

        return text
    }

    // MARK: Title from filename

    /// Derives a human title from a download filename. Handles the usual
    /// library/site noise and applies title case:
    ///
    ///     the_maze_runner_-_full_novel_pdf        -> The Maze Runner
    ///     Madhushala ( PDFDrive )                 -> Madhushala
    ///     Book01-Asimov's New Guide ... _HASH     -> Asimov's New Guide to Science
    static func titleFromFileName(_ fileName: String) -> String {
        var name = fileName
        // Multi-part extensions: "title.mobi.pdf", "Title.pdf.pdf".
        let bookExtensions: Set<String> = [
            "pdf", "epub", "mobi", "azw", "azw3", "djvu", "djv", "fb2", "lit", "prc",
            "odt", "doc", "docx", "rtf", "txt", "chm", "cbz", "cbr",
        ]
        while true {
            let ext = (name as NSString).pathExtension.lowercased()
            guard bookExtensions.contains(ext) else { break }
            let stripped = (name as NSString).deletingPathExtension
            guard !stripped.isEmpty else { break }
            name = stripped
        }

        name = name.replacingOccurrences(of: "\u{00A0}", with: " ")
        name = stripDocumentToolPrefix(name)
        name = stripJunkAffixes(name)

        // Leading site names: "libgen.li - Clean Title", "z-lib.org Title".
        name = name.replacingOccurrences(
            of: #"^(?:libgen(?:\.\w+)?|z-?lib(?:\.org)?|pdfdrive|1lib(?:\.\w+)?|dokumen\.pub)\s*[-_–—]+\s*"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )

        // "Book01-", "ebook 12 -" style numbering added by ripping tools.
        name = name.replacingOccurrences(
            of: #"^(?:book|ebook|eb)\s*\d{1,3}[-_ ]+"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )

        name = collapseWhitespace(name)
        name = trimSeparatorEdges(name)

        // SHOUTED filenames are not acronyms.
        if !name.contains(where: { $0.isLowercase }) {
            name = name.lowercased()
        }

        // Slugged filenames use hyphens as word separators ("the-tragedy-of-the-
        // commons"); keep single hyphens that look like name joins ("Spider-Man").
        let hyphenCount = name.filter { $0 == "-" || $0 == "–" || $0 == "—" }.count
        if !name.contains(" "), hyphenCount >= 2 {
            name = name.replacingOccurrences(of: "-", with: " ")
        }
        name = name.replacingOccurrences(of: "_+", with: " ", options: .regularExpression)
        name = name.replacingOccurrences(of: #"\s*[-–—]{2,}\s*"#,
                                         with: " ", options: .regularExpression)
        name = name.replacingOccurrences(of: #"\s*-{1}\s+"#, with: " - ",
                                         options: .regularExpression)
        name = collapseWhitespace(name)
        name = trimSeparatorEdges(name)

        let cleaned = titleCased(name)
        return cleaned.isEmpty ? "Untitled" : cleaned
    }

    // MARK: Author

    /// Returns nil (no `dc:creator` at all) rather than inventing an author.
    static func cleanAuthor(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }

        text = collapseWhitespace(text)
        if text.lowercased().hasPrefix("by ") {
            text = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }
        text = trimSeparatorEdges(text)
        guard text.count >= 2, text.contains(where: { $0.isLetter }) else { return nil }

        let lower = text.lowercased()
        let junkAuthors: Set<String> = [
            "unknown", "unknown author", "author", "authors", "anonymous", "none", "null",
            "n/a", "na", "administrator", "admin", "user", "owner", "pc", "windows user",
            "your name", "kindlebeam", "microsoft", "microsoft word", "microsoft office",
            "word", "adobe", "adobe acrobat", "acrobat", "calibre", "untitled", "document",
            "scan", "scanned by", "pdf", "pdfdrive", "z-lib", "libgen", "1lib",
        ]
        if junkAuthors.contains(lower) { return nil }
        if lower.hasPrefix("microsoft word") { return nil }
        if lower.hasPrefix("administrator") { return nil }
        if looksLikeURL(text) || looksLikeIdentifier(text) { return nil }

        return text
    }

    // MARK: Language

    /// Uses NLLanguageRecognizer on the first pages; nil when the document has too
    /// little text or no confident guess, so callers can fall back to "en".
    static func detectedLanguage(for document: PDFDocument) -> String? {
        var sample = ""
        let pageLimit = min(3, document.pageCount)
        for index in 0..<pageLimit {
            guard let pageText = document.page(at: index)?.string, !pageText.isEmpty else { continue }
            sample += pageText + "\n"
            if sample.count >= 6000 { break }
        }
        sample = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sample.count >= 40, sample.contains(where: { $0.isLetter }) else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(sample.prefix(6000)))
        guard let dominant = recognizer.dominantLanguage else { return nil }

        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        let confidence = hypotheses[dominant] ?? 0
        guard confidence >= 0.35 else { return nil }

        let code = dominant.rawValue
        guard !code.isEmpty, code != "und" else { return nil }
        return code
    }

    // MARK: - Text helpers

    static func collapseWhitespace(_ text: String) -> String {
        text.replacingOccurrences(of: #"[\s\u{00A0}]+"#, with: " ",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func trimSeparatorEdges(_ text: String) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let junk = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "-_–—.,;:"))
        while let first = out.first, junk.contains(first.unicodeScalars.first!) {
            out.removeFirst()
        }
        while let last = out.last, junk.contains(last.unicodeScalars.first!) {
            out.removeLast()
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// "Microsoft Word - Foundation's Edge - Isaac Asimov" is how Word names its
    /// PDFs; the title is the first segment.
    private static func stripDocumentToolPrefix(_ text: String) -> String {
        let prefixes = [
            "microsoft word - ", "microsoft word – ", "microsoft powerpoint - ",
            "microsoft powerpoint – ", "microsoft publisher - ", "microsoft excel - ",
        ]
        for prefix in prefixes where text.lowercased().hasPrefix(prefix) {
            var rest = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if let dash = rest.range(of: " - ") {
                let head = String(rest[rest.startIndex..<dash.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                if head.count >= 2 { rest = head }
            }
            return rest
        }
        return text
    }

    /// Strips site tags, format tokens, hashes and UUIDs from either end of a name.
    /// Applied repeatedly so "book_-_full_novel_pdf" loses both tails.
    private static func stripJunkAffixes(_ input: String) -> String {
        let patterns: [String] = [
            // UUID tails from Word/Acrobat exports.
            #"[-_ ]*[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\s*$"#,
            // ( PDFDrive ), [z-lib.org], (libgen.li), [ Anna's Archive ]
            #"\s*[\(\[]\s*(?:pdf\s*drive|pdfdrive|z-?lib(?:\.org)?|libgen(?:\.\w+)?|1lib(?:\.\w+)?|dokumen\.pub|anna'?s\s*archive[^\)\]]*)\s*[\)\]]"#,
            // (pdf), [epub], (ocr)
            #"\s*[\(\[]\s*(?:pdf|epub|mobi|azw3?|djvu|ocr|scanned|retail)\s*[\)\]]"#,
            // trailing format tokens: "_pdf", "-epub", " pdf"
            #"[-_ ]+(?:pdf|epub|mobi|azw3?|djvu|ocr|scanned|retail)\s*$"#,
            // "- full novel", "_complete_book", "- unabridged edition"
            #"[-_ ]+(?:full|complete|unabridged)[-_ ]+(?:novel|book|text|edition)\s*$"#,
            #"[-_ ]+novel\s*$"#,
            // site names left bare at the end
            #"[-_ ]+(?:libgen(?:\.\w+)?|z-?lib(?:\.org)?|pdfdrive|1lib(?:\.\w+)?|dokumen\.pub|cdekey)\s*$"#,
            // long hex / long unbroken id tails
            #"[-_ ]+[0-9A-Fa-f]{16,}\s*$"#,
            #"[-_ ]+[A-Za-z0-9]{20,}\s*$"#,
            // trailing duplicate markers: "(1)", "[2]"
            #"\s*[\(\[]\s*\d{1,4}\s*[\)\]]\s*$"#,
        ]

        var out = input
        for _ in 0..<8 {
            let before = out
            for pattern in patterns {
                out = out.replacingOccurrences(
                    of: pattern, with: "",
                    options: [.regularExpression, .caseInsensitive]
                )
                out = out.trimmingCharacters(in: .whitespaces)
            }
            if out == before { break }
        }
        return out
    }

    static func titleCased(_ text: String) -> String {
        let smallWords: Set<String> = [
            "a", "an", "and", "as", "at", "but", "by", "down", "for", "from", "in",
            "into", "nor", "of", "off", "on", "onto", "or", "out", "over", "per",
            "so", "than", "that", "the", "to", "up", "upon", "via", "vs", "with",
            "within", "without", "yet",
        ]
        let words = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return "" }

        return words.enumerated().map { index, word in
            capitalizeWord(word,
                           isEdge: index == 0 || index == words.count - 1,
                           smallWords: smallWords)
        }.joined(separator: " ")
    }

    private static func capitalizeWord(_ word: String, isEdge: Bool,
                                       smallWords: Set<String>) -> String {
        let letters = word.filter { $0.isLetter }
        guard !letters.isEmpty else { return word }

        // Keep short acronyms (USA, ISBN, NASA, HTML) and deliberate internal
        // capitals (iPhone, eBay, McDonald).
        let lower = word.lowercased()
        let trimmedLower = lower.trimmingCharacters(in: .punctuationCharacters)
        if letters.count >= 2, letters.count <= 5,
           letters.allSatisfy({ $0.isUppercase }),
           !smallWords.contains(trimmedLower) {
            return word
        }
        if letters.dropFirst().contains(where: { $0.isUppercase }) { return word }

        // Hyphenated compounds: "state-of-the-art" -> "State-of-the-Art".
        if word.contains("-") {
            let parts = word.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            let rebuilt = parts.enumerated().map { partIndex, part -> String in
                let partIsSmall = !(isEdge && partIndex == 0) && partIndex < parts.count - 1
                return capitalizeWord(part, isEdge: !partIsSmall, smallWords: smallWords)
            }.joined(separator: "-")
            return rebuilt
        }

        if !isEdge, smallWords.contains(trimmedLower) { return lower }
        if lower == "i" { return "I" }

        guard let firstLetter = lower.firstIndex(where: { $0.isLetter }) else { return lower }
        let prefix = lower[lower.startIndex..<firstLetter]
        let head = lower[firstLetter].uppercased()
        let tail = lower[lower.index(after: firstLetter)...]
        return prefix + head + tail
    }

    // MARK: Detection helpers

    static func comparisonKey(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let scalars = text.lowercased().unicodeScalars.filter { allowed.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    /// Long unbroken hex/base-ish tokens are ids, not titles or authors.
    static func looksLikeIdentifier(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.range(of: #"^[0-9a-fA-F]{16,}$"#, options: .regularExpression) != nil {
            return true
        }
        if trimmed.range(of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#,
                         options: .regularExpression) != nil {
            return true
        }
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        if compact.count >= 20, !trimmed.contains(" "),
           compact.rangeOfCharacter(from: .decimalDigits) != nil,
           compact.rangeOfCharacter(from: .letters) != nil {
            return true
        }
        return false
    }

    static func looksLikeURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("http://") || lower.contains("https://") || lower.contains("www.") {
            return true
        }
        return lower.range(of: #"^[a-z0-9.-]+\.(com|net|org|io|ru|li|se|info|pub|to)(/|$)"#,
                           options: .regularExpression) != nil
    }
}
