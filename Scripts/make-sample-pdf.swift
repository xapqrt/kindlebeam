#!/usr/bin/env swift
//
// make-sample-pdf.swift — writes a small multi-page PDF used by Scripts/selftest.sh.
// No external tools: CoreGraphics + CoreText only.
//
// usage: swift Scripts/make-sample-pdf.swift /tmp/sample.pdf [--title <title>] [--author <author>]
//

import Foundation
import CoreGraphics
import CoreText
import ImageIO

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write(Data("usage: make-sample-pdf.swift <out.pdf> [--title <t>] [--author <a>]\n".utf8))
    exit(2)
}

let outputPath = (args[1] as NSString).expandingTildeInPath

var metaTitle: String?
var metaAuthor: String?
var argIndex = 2
while argIndex + 1 < args.count {
    switch args[argIndex] {
    case "--title": metaTitle = args[argIndex + 1]
    case "--author": metaAuthor = args[argIndex + 1]
    default: break
    }
    argIndex += 2
}

var auxiliaryInfo: [CFString: Any] = [:]
if let metaTitle { auxiliaryInfo[kCGPDFContextTitle] = metaTitle }
if let metaAuthor { auxiliaryInfo[kCGPDFContextAuthor] = metaAuthor }

let pageSize = CGSize(width: 612, height: 792)
var mediaBox = CGRect(origin: .zero, size: pageSize)

guard let ctx = CGContext(URL(fileURLWithPath: outputPath) as CFURL,
                          mediaBox: &mediaBox,
                          auxiliaryInfo.isEmpty ? nil : (auxiliaryInfo as CFDictionary)) else {
    FileHandle.standardError.write(Data("cannot create PDF at \(outputPath)\n".utf8))
    exit(1)
}

func font(_ name: String, _ size: CGFloat) -> CTFont {
    CTFontCreateWithName(name as CFString, size, nil)
}

func makeLine(_ text: String, fontName: String, size: CGFloat) -> CTLine {
    let attributes: [NSAttributedString.Key: Any] = [
        kCTFontAttributeName as NSAttributedString.Key: font(fontName, size),
        kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 0, green: 0, blue: 0, alpha: 1),
    ]
    return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
}

/// Width of a line without touching the PDF content stream.
func measure(_ text: String, fontName: String, size: CGFloat) -> CGFloat {
    CGFloat(CTLineGetTypographicBounds(makeLine(text, fontName: fontName, size: size), nil, nil, nil))
}

/// Draws one line and returns its width.
@discardableResult
func draw(_ text: String, fontName: String, size: CGFloat, x: CGFloat, y: CGFloat) -> CGFloat {
    let line = makeLine(text, fontName: fontName, size: size)
    ctx.textPosition = CGPoint(x: x, y: y)
    CTLineDraw(line, ctx)
    return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
}

let header = "THE ANALYTIC ENGINE"
let margin: CGFloat = 64

struct Page {
    var blocks: [(text: String, style: Style)]
    enum Style { case heading, body, bullet }
}

let bodyParagraphs: [String] = [
    "The engine was designed in an age when calculation meant turning a handle and watching brass wheels carry a number from one column to the next. Its inventor believed that machinery could remove the drudgery of arithmetic without removing the judgement of the person who set the problem.",
    "Every operation was described in advance on a chain of cards, each card telling the machine which store to read, which mill to engage, and where to place the result. Once the cards were prepared the engine needed no further human intervention, only a steady supply of motive power and an occasional drop of oil on the moving parts.",
    "This separation of instruction from execution is the part that still matters. A table of numbers is a result; a deck of cards that can produce any table is a method. The distinction survives every change of technology since, from punched cards to magnetic tape to the files we exchange today.",
    "Critics of the design argued that a machine able to hold a thousand numbers would be asked to do work nobody needed. The answer, written in a letter to a friend, was that the engine would be asked first for the tables it was already possible to compute by hand, and only later for the tables that had never been attempted because nobody could afford the labour.",
]

var pages: [Page] = []

pages.append(Page(blocks: [
    ("Chapter 1", .heading),
    ("The Brass and the Card", .heading),
] + bodyParagraphs.prefix(2).map { ($0, .body) }))

pages.append(Page(blocks:
    bodyParagraphs.dropFirst(2).map { ($0, .body) }))

pages.append(Page(blocks: [
    ("Chapter 2", .heading),
    ("On Tables Nobody Asked For", .heading),
    ("A short list of the quantities the engine was expected to tabulate:", .body),
    ("Logarithms of every integer up to one hundred thousand.", .bullet),
    ("Sines and cosines at intervals of one second of arc.", .bullet),
    ("Differences for interpolation between printed values.", .bullet),
    ("Numerical solutions of differential equations in ballistics.", .bullet),
]))

pages.append(Page(blocks: [
    ("The fourth item on that list is the one that turned a curiosity into an instrument of state. A shell fired at a distant target does not travel in a straight line, and the correction tables had to be recomputed whenever the shape of the projectile changed.", .body),
    ("A worked example follows, drawn from the marginal notes:", .body),
    // A "figure" so the image-rendering path has something non-textual to preserve.
    ("FIGURE", .heading),
]))

for (index, page) in pages.enumerated() {
    ctx.beginPDFPage(nil)

    // Running header — deliberately repeated on every page so the converter
    // can prove it strips them.
    draw(header, fontName: "Helvetica", size: 8, x: margin, y: pageSize.height - 40)

    var y = pageSize.height - 110
    for block in page.blocks {
        switch block.style {
        case .heading:
            y -= 8
            let size: CGFloat = block.text.hasPrefix("Chapter") ? 20 : 15
            draw(block.text, fontName: "Times-Bold", size: size, x: margin, y: y)
            y -= 28
        case .body:
            // Simple greedy wrap.
            let maxWidth = pageSize.width - margin * 2
            var line = ""
            var lines: [String] = []
            for word in block.text.split(separator: " ") {
                let candidate = line.isEmpty ? String(word) : line + " " + word
                if measure(candidate, fontName: "Times-Roman", size: 11) > maxWidth, !line.isEmpty {
                    lines.append(line)
                    line = String(word)
                } else {
                    line = candidate
                }
            }
            if !line.isEmpty { lines.append(line) }
            for text in lines {
                let baseline = CGFloat(CTFontGetAscent(font("Times-Roman", 11))) + 2
                _ = baseline
                draw(text, fontName: "Times-Roman", size: 11, x: margin, y: y)
                y -= 15
            }
            y -= 9
        case .bullet:
            draw("•  " + block.text, fontName: "Times-Roman", size: 11, x: margin + 10, y: y)
            y -= 15
        }
    }

    if index == pages.count - 1 {
        // A figure box: rectangle plus a caption, to make the fixed-layout path meaningful.
        ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.setLineWidth(1.2)
        ctx.stroke(CGRect(x: margin, y: 300, width: 260, height: 140))
        ctx.move(to: CGPoint(x: margin, y: 300))
        ctx.addLine(to: CGPoint(x: margin + 260, y: 440))
        ctx.strokePath()
        ctx.move(to: CGPoint(x: margin, y: 440))
        ctx.addLine(to: CGPoint(x: margin + 260, y: 300))
        ctx.strokePath()
        draw("Fig. 1 — carry propagation between columns", fontName: "Times-Italic", size: 9,
             x: margin, y: 288)
    }

    // Page number, centred in the footer — also to be stripped.
    let number = "\(index + 1)"
    let width = measure(number, fontName: "Helvetica", size: 9)
    draw(number, fontName: "Helvetica", size: 9, x: (pageSize.width - width) / 2, y: 40)

    ctx.endPDFPage()
}

ctx.closePDF()

let size = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size] as? NSNumber)?.intValue ?? 0
print("wrote \(outputPath) (\(size) bytes, \(pages.count) pages)")
