#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: generate-icon.swift OUTPUT.icns\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])
let fm = FileManager.default
let tempDir = fm.temporaryDirectory.appendingPathComponent("phoenix-icon-\(UUID().uuidString)")
let iconsetDir = tempDir.appendingPathComponent("AppIcon.iconset")
try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tempDir) }

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // macOS app icon inset (~10% padding) and squircle rounded rect
    let inset = s * 0.098
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Soft drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.036,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35)
    )
    ctx.addPath(bgPath)
    ctx.setFillColor(CGColor(red: 0.34, green: 0.39, blue: 0.95, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient fill clipped to squircle
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        CGColor(red: 0.35, green: 0.40, blue: 0.98, alpha: 1.0),
        CGColor(red: 0.56, green: 0.28, blue: 0.95, alpha: 1.0),
        CGColor(red: 0.93, green: 0.35, blue: 0.35, alpha: 1.0)
    ] as CFArray
    let locations: [CGFloat] = [0.0, 0.62, 1.0]
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations)!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: rect.minX, y: rect.maxY),
        end: CGPoint(x: rect.maxX, y: rect.minY),
        options: []
    )

    // Subtle radial highlight at top
    let glowColors = [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.26),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
    ] as CFArray
    let glowGradient = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glowGradient,
        startCenter: CGPoint(x: s * 0.5, y: rect.maxY),
        startRadius: 0,
        endCenter: CGPoint(x: s * 0.5, y: rect.maxY),
        endRadius: rect.width * 0.72,
        options: []
    )

    // Inner subtle rim stroke
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp SF Symbol Phoenix flame centered in icon
    let symbolConfig = NSImage.SymbolConfiguration(pointSize: rect.width * 0.48, weight: .semibold)
    if let symbol = NSImage(systemSymbolName: "flame.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfig) {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = nsCtx
        let symSize = symbol.size
        let drawRect = CGRect(
            x: (s - symSize.width) / 2.0,
            y: (s - symSize.height) / 2.0,
            width: symSize.width,
            height: symSize.height
        )
        NSColor.white.set()
        symbol.draw(in: drawRect)
        NSRect(origin: .zero, size: NSSize(width: s, height: s)).fill(using: .sourceIn)
        NSGraphicsContext.restoreGraphicsState()

        if let symCG = rep.cgImage {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -s * 0.015),
                blur: s * 0.04,
                color: CGColor(red: 0.12, green: 0.04, blue: 0.24, alpha: 0.42)
            )
            ctx.draw(symCG, in: CGRect(x: 0, y: 0, width: s, height: s))
            ctx.restoreGState()
        }
    }

    let cgImage = ctx.makeImage()!
    let bitmap = NSBitmapImageRep(cgImage: cgImage)
    return bitmap.representation(using: .png, properties: [:])!
}

let entries: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for entry in entries {
    let png = renderIcon(size: entry.pixels)
    try png.write(to: iconsetDir.appendingPathComponent(entry.name))
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetDir.path, "-o", outputICNS.path]
try process.run()
process.waitUntilExit()
if process.terminationStatus != 0 {
    fputs("iconutil failed with exit code \(process.terminationStatus)\n", stderr)
    exit(process.terminationStatus)
}
