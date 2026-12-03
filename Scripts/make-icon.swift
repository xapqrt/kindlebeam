#!/usr/bin/env swift
//
// make-icon.swift — draws the KindleBeam app icon (1024×1024 PNG) with CoreGraphics.
// usage: swift Scripts/make-icon.swift <out.png>
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <out.png>\n".utf8))
    exit(2)
}
let outPath = (args[1] as NSString).expandingTildeInPath
let size = 1024

guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    exit(1)
}

let S = CGFloat(size)
ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))

// Rounded-square body with an indigo → teal gradient.
let inset: CGFloat = 84
let body = CGRect(x: inset, y: inset, width: S - inset * 2, height: S - inset * 2)
let corner = body.width * 0.225
let path = CGPath(roundedRect: body, cornerWidth: corner, cornerHeight: corner, transform: nil)
ctx.saveGState()
ctx.addPath(path)
ctx.clip()
let colors = [
    CGColor(red: 0.17, green: 0.16, blue: 0.42, alpha: 1),
    CGColor(red: 0.09, green: 0.42, blue: 0.55, alpha: 1),
] as CFArray
if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: body.minX, y: body.maxY),
                           end: CGPoint(x: body.maxX, y: body.minY),
                           options: [])
}
ctx.restoreGState()

// Soft inner highlight along the top edge.
ctx.saveGState()
ctx.addPath(path)
ctx.clip()
ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.07))
ctx.fill(CGRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2))
ctx.restoreGState()

// An open book: two page panels meeting at a spine.
let bookWidth = body.width * 0.52
let bookHeight = body.height * 0.42
let cx = body.midX
let baseY = body.minY + body.height * 0.30

func pagePath(mirror: Bool) -> CGPath {
    let w = bookWidth / 2
    let p = CGMutablePath()
    let x0: CGFloat = mirror ? cx : cx - w
    let lift: CGFloat = 26
    p.move(to: CGPoint(x: x0, y: baseY + 8))
    p.addQuadCurve(to: CGPoint(x: x0 + w, y: baseY),
                   control: CGPoint(x: x0 + w * 0.5, y: baseY + lift))
    p.addLine(to: CGPoint(x: x0 + w, y: baseY + bookHeight - 14))
    p.addQuadCurve(to: CGPoint(x: x0, y: baseY + bookHeight + 4),
                   control: CGPoint(x: x0 + w * 0.5, y: baseY + bookHeight + 22))
    p.closeSubpath()
    return p
}

ctx.setFillColor(CGColor(red: 0.99, green: 0.98, blue: 0.95, alpha: 1))
ctx.addPath(pagePath(mirror: false))
ctx.fillPath()
ctx.setFillColor(CGColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1))
ctx.addPath(pagePath(mirror: true))
ctx.fillPath()

// Text lines on the left page.
ctx.setFillColor(CGColor(red: 0.20, green: 0.23, blue: 0.36, alpha: 0.55))
let lineX = cx - bookWidth / 2 + 34
for i in 0..<4 {
    let w = bookWidth / 2 - (i == 3 ? 96 : 70)
    ctx.fill(CGRect(x: lineX, y: baseY + bookHeight - 90 - CGFloat(i) * 34,
                    width: w, height: 12))
}

// A beam of three dots leaving the book to the upper right.
ctx.setFillColor(CGColor(red: 0.55, green: 0.86, blue: 0.94, alpha: 0.95))
let dotStart = CGPoint(x: cx + bookWidth * 0.30, y: baseY + bookHeight + 90)
for i in 0..<3 {
    let r = CGFloat(26 - i * 6)
    let p = CGPoint(x: dotStart.x + CGFloat(i) * 74, y: dotStart.y + CGFloat(i) * 40)
    ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
}

guard let image = ctx.makeImage() else { exit(1) }
let url = URL(fileURLWithPath: outPath)
try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { exit(1) }
print("icon: \(outPath)")
