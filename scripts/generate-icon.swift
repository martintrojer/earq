#!/usr/bin/env swift  // Generates assets/AppIcon.icns for earqd.app (Concept 4: Outlined Ear + DSP Pulse).
// Usage: swift scripts/generate-icon.swift
import AppKit
import CoreGraphics
import Foundation

func drawEarDSPPulse(ctx: CGContext, rect: CGRect, strokeColor: CGColor, accentColor: CGColor) {
    let w = rect.width, h = rect.height, ox = rect.minX, oy = rect.minY
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * w, y: oy + y * h) }
    let lw = w * 0.068

    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineWidth(lw)
    ctx.setStrokeColor(strokeColor)

    // Upper outer ear helix (open on right for pulse)
    let upper = CGMutablePath()
    upper.move(to: p(0.22, 0.54))
    upper.addCurve(to: p(0.49, 0.88), control1: p(0.18, 0.78), control2: p(0.32, 0.89))
    upper.addCurve(to: p(0.75, 0.63), control1: p(0.67, 0.87), control2: p(0.77, 0.76))
    ctx.addPath(upper)
    ctx.strokePath()

    // Lower lobe
    let lower = CGMutablePath()
    lower.move(to: p(0.69, 0.36))
    lower.addCurve(to: p(0.44, 0.12), control1: p(0.64, 0.21), control2: p(0.56, 0.11))
    lower.addCurve(to: p(0.28, 0.25), control1: p(0.34, 0.13), control2: p(0.29, 0.18))
    ctx.addPath(lower)
    ctx.strokePath()

    // DSP waveform pulse entering the ear canal
    ctx.setStrokeColor(accentColor)
    ctx.setLineWidth(lw * 0.96)
    let pulse = CGMutablePath()
    let pts: [(CGFloat, CGFloat)] = [
        (0.31, 0.49), (0.40, 0.49), (0.47, 0.68), (0.56, 0.31),
        (0.65, 0.63), (0.72, 0.43), (0.78, 0.49), (0.89, 0.49),
    ]
    for (i, pt) in pts.enumerated() {
        if i == 0 { pulse.move(to: p(pt.0, pt.1)) } else { pulse.addLine(to: p(pt.0, pt.1)) }
    }
    ctx.addPath(pulse)
    ctx.strokePath()
    ctx.restoreGState()
}

func renderIcon(pixels: Int) -> Data {
    let s = CGFloat(pixels)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS Big Sur+ icon inset (~10% padding) + continuous-style rounded squircle
    let pad = s * 0.098
    let iconRect = CGRect(x: pad, y: pad, width: s - 2 * pad, height: s - 2 * pad)
    let radius = iconRect.width * 0.225
    let squircle = NSBezierPath(roundedRect: iconRect, xRadius: radius, yRadius: radius)

    ctx.saveGState()
    let grad = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [
            CGColor(red: 0.14, green: 0.16, blue: 0.21, alpha: 1),
            CGColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1),
        ] as CFArray,
        locations: [0, 1]
    )!
    ctx.addPath(squircle.cgPath)
    ctx.clip()
    ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: iconRect.midX, y: iconRect.maxY),
        end: CGPoint(x: iconRect.midX, y: iconRect.minY),
        options: []
    )
    // Subtle top edge highlight
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.10))
    ctx.setLineWidth(max(1, s * 0.008))
    ctx.addPath(squircle.cgPath)
    ctx.strokePath()
    ctx.restoreGState()

    let artRect = iconRect.insetBy(dx: iconRect.width * 0.14, dy: iconRect.height * 0.14)
    drawEarDSPPulse(
        ctx: ctx,
        rect: artRect,
        strokeColor: CGColor(red: 0.94, green: 0.96, blue: 0.98, alpha: 1),
        accentColor: CGColor(red: 0.30, green: 0.80, blue: 0.98, alpha: 1)
    )

    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let root = URL(fileURLWithPath: fm.currentDirectoryPath)
let assetsDir = root.appendingPathComponent("assets")
let iconset = assetsDir.appendingPathComponent("AppIcon.iconset")
let icns = assetsDir.appendingPathComponent("AppIcon.icns")

try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in sizes {
    try renderIcon(pixels: px).write(to: iconset.appendingPathComponent(name))
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}
try? fm.removeItem(at: iconset)
let readmePng = assetsDir.appendingPathComponent("icon.png")
try renderIcon(pixels: 256).write(to: readmePng)
print("generated \(icns.path) and \(readmePng.path)")
