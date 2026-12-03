import Foundation
import AppKit
import PDFKit

/// Cheap first-page thumbnails for the queue rows. Runs off the main thread's
/// critical path because it is only called from SwiftUI body, which is fast for
/// small PDFs and cached afterwards.
enum PDFDocumentLite {
    static func firstPageImage(path: String, size: NSSize = NSSize(width: 60, height: 80)) -> NSImage? {
        guard let doc = PDFDocument(url: URL(fileURLWithPath: path)),
              let page = doc.page(at: 0) else { return nil }
        return page.thumbnail(of: size, for: .mediaBox)
    }
}
