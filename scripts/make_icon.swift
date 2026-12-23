#!/usr/bin/env swift
// Draws the Hyperglide app icon into an .iconset folder.
//
//   swift scripts/make_icon.swift <output.iconset>
//   iconutil -c icns <output.iconset> -o AppIcon.icns
//
// Hyperglide: the logo (logo.png next to this script, 1024 x 1024 with transparency) on a near-black tile.
// The tile is drawn with CoreGraphics in a 1024-unit design space (y pointing down), and every size is
// rendered separately from the full-size logo.

import CoreGraphics
import Foundation
import ImageIO

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift make_icon.swift <output.iconset>\n".utf8))
    exit(2)
}
let outputDirectory = URL(fileURLWithPath: arguments[1], isDirectory: true)

guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
    FileHandle.standardError.write(Data("error: sRGB color space unavailable\n".utf8))
    exit(1)
}

let logoURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("logo.png")
guard let logoSource = CGImageSourceCreateWithURL(logoURL as CFURL, nil),
      let logo = CGImageSourceCreateImageAtIndex(logoSource, 0, nil), logo.width >= 1024, logo.width == logo.height else {
    FileHandle.standardError.write(Data("error: no square logo of at least 1024 pixels at \(logoURL.path)\n".utf8))
    exit(1)
}

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

// MARK: - Shapes (design space: 1024 x 1024, origin top-left)

/// The rounded square of the macOS icon grid: 824 units with a 100-unit margin for the shadow.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tileRadius: CGFloat = 185

// MARK: - Drawing

func drawIcon(in context: CGContext, pixels: Int) {
    let scale = CGFloat(pixels) / 1024
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    context.setShouldAntialias(true)
    context.interpolationQuality = .high

    let tilePath = CGPath(roundedRect: tile, cornerWidth: tileRadius, cornerHeight: tileRadius, transform: nil)

    // Shadow offset and blur ignore the transform, so they are given in device pixels
    // (y up: a negative offset falls downward).
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale, color: color(0x000000, alpha: 0.35))
    context.addPath(tilePath)
    context.setFillColor(color(0x03040A))
    context.fillPath()
    context.restoreGState()

    // The logo fills the tile's width. Images draw upside down in this flipped space, so it is flipped back.
    context.saveGState()
    context.addPath(tilePath)
    context.clip()
    context.translateBy(x: 0, y: tile.minY + tile.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(logo, in: tile)
    context.restoreGState()

    // Hairline highlight along the tile's edge.
    context.saveGState()
    context.addPath(CGPath(roundedRect: tile.insetBy(dx: 2, dy: 2), cornerWidth: tileRadius - 2,
                           cornerHeight: tileRadius - 2, transform: nil))
    context.setStrokeColor(color(0xFFFFFF, alpha: 0.08))
    context.setLineWidth(4)
    context.strokePath()
    context.restoreGState()
}

func writePNG(pixels: Int, to url: URL) throws {
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo) else {
        throw IconError.message("could not create a \(pixels)x\(pixels) bitmap context")
    }
    drawIcon(in: context, pixels: pixels)
    guard let image = context.makeImage() else {
        throw IconError.message("could not render the \(pixels)x\(pixels) image")
    }
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw IconError.message("could not create \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw IconError.message("could not write \(url.path)")
    }
}

enum IconError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self { case .message(let text): return text }
    }
}

// MARK: - Main

/// Every image an .iconset needs: (point size, scale).
let variants: [(points: Int, scale: Int)] = [
    (16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2),
]

do {
    try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    for variant in variants {
        let suffix = variant.scale == 2 ? "@2x" : ""
        let name = "icon_\(variant.points)x\(variant.points)\(suffix).png"
        try writePNG(pixels: variant.points * variant.scale, to: outputDirectory.appendingPathComponent(name))
    }
    print("Wrote \(variants.count) icon images to \(outputDirectory.path)")
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
