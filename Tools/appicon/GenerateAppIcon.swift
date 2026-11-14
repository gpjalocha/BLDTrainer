// Renders BLDTrainer's app icon: an isometric cube seen from above with three faces visible —
// top face carries a "B" stylized as a blindfold whose straps run out to the face's side
// corners, left face "L", right face "D".
//
// Run:  swift Tools/appicon/GenerateAppIcon.swift <output.png> [size]
//
// Everything is drawn as paths (glyph outlines pulled from the font via CTFontCreatePathForGlyph)
// so each letter can be transformed into its face's plane and reads as painted on the cube.

import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Geometry

/// A visible cube face: an affine map taking local face coordinates — x to the right along the
/// face, y *down* the face, both in 0...1 — to icon-space points (y down, origin top-left).
struct Face {
    let origin: CGPoint
    let xAxis: CGVector
    let yAxis: CGVector

    var transform: CGAffineTransform {
        CGAffineTransform(a: xAxis.dx, b: xAxis.dy,
                          c: yAxis.dx, d: yAxis.dy,
                          tx: origin.x, ty: origin.y)
    }

    /// The face outline as a quad, in icon space.
    var path: CGPath {
        let p = CGMutablePath()
        let m = transform
        p.move(to: CGPoint(x: 0, y: 0).applying(m))
        p.addLine(to: CGPoint(x: 1, y: 0).applying(m))
        p.addLine(to: CGPoint(x: 1, y: 1).applying(m))
        p.addLine(to: CGPoint(x: 0, y: 1).applying(m))
        p.closeSubpath()
        return p
    }
}

// MARK: - Text

/// Outline of `text` set in `font`, as a path in typographic space (y up, origin on the baseline
/// at the start of the run).
func textPath(_ text: String, font: CTFont) -> CGPath {
    let attributed = NSAttributedString(string: text, attributes: [
        kCTFontAttributeName as NSAttributedString.Key: font,
    ])
    let line = CTLineCreateWithAttributedString(attributed)
    let combined = CGMutablePath()
    guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return combined }
    for run in runs {
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
        CTRunGetPositions(run, CFRangeMake(0, count), &positions)
        let runFont = unsafeBitCast(
            CFDictionaryGetValue(CTRunGetAttributes(run),
                                 Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()),
            to: CTFont.self)
        for i in 0..<count {
            guard let glyph = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) else { continue }
            var move = CGAffineTransform(translationX: positions[i].x, y: positions[i].y)
            combined.addPath(glyph, transform: move)
            _ = move
        }
    }
    return combined
}

/// Places a typographic-space path (y up) into a face's local space (y down, 0...1), centered on
/// `center` and scaled so its height is `heightFraction` of the face.
func placeOnFace(_ path: CGPath, center: CGPoint, heightFraction: CGFloat) -> CGPath {
    let bounds = path.boundingBoxOfPath
    guard bounds.height > 0 else { return path }
    let scale = heightFraction / bounds.height
    // Flip y (typographic up → face down) and centre the glyph bounds on `center`.
    var t = CGAffineTransform.identity
        .translatedBy(x: center.x, y: center.y)
        .scaledBy(x: scale, y: -scale)
        .translatedBy(x: -bounds.midX, y: -bounds.midY)
    return path.copy(using: &t) ?? path
}

func transformed(_ path: CGPath, _ transform: CGAffineTransform) -> CGPath {
    var t = transform
    return path.copy(using: &t) ?? path
}

// MARK: - Colors

func rgb(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
}

// MARK: - Icon

func drawIcon(size: CGFloat) -> CGImage? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: Int(size), height: Int(size),
                              bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }

    // Work in y-down icon space (top-left origin), matching the geometry above.
    ctx.translateBy(x: 0, y: size)
    ctx.scaleBy(x: 1, y: -1)

    let s = size / 1024  // all constants below are authored at 1024²

    // Background: soft vertical gradient, dark enough for the white top face to pop.
    let bg = CGGradient(colorsSpace: colorSpace,
                        colors: [rgb(0x243244), rgb(0x0C1118)] as CFArray,
                        locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 0),
                           end: CGPoint(x: 0, y: size), options: [])

    // --- Cube geometry (2:1 isometric) -------------------------------------------------
    let cx = 512 * s
    let cy = 556 * s          // nudged down: the top face is the tallest part of the shape
    let w  = 348 * s          // half-width of the cube
    let hy = w / 2            // isometric vertical drop per half-width
    let d  = 330 * s          // vertical height of the side faces

    let front = CGPoint(x: cx, y: cy)                 // near-bottom corner of the top face
    let left  = CGPoint(x: cx - w, y: cy - hy)
    let right = CGPoint(x: cx + w, y: cy - hy)
    let back  = CGPoint(x: cx, y: cy - 2 * hy)

    // Top face: local x runs back→right, local y runs back→left.
    let topFace = Face(origin: back,
                       xAxis: CGVector(dx: right.x - back.x, dy: right.y - back.y),
                       yAxis: CGVector(dx: left.x - back.x, dy: left.y - back.y))
    // Left face: local x runs left→front (down-right), local y straight down.
    let leftFace = Face(origin: left,
                        xAxis: CGVector(dx: front.x - left.x, dy: front.y - left.y),
                        yAxis: CGVector(dx: 0, dy: d))
    // Right face: local x runs front→right (up-right), local y straight down.
    let rightFace = Face(origin: front,
                         xAxis: CGVector(dx: right.x - front.x, dy: right.y - front.y),
                         yAxis: CGVector(dx: 0, dy: d))

    // Drop shadow under the cube, so it sits on the background instead of floating.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 26 * s), blur: 60 * s,
                  color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.55))
    let silhouette = CGMutablePath()
    silhouette.move(to: back)
    silhouette.addLine(to: right)
    silhouette.addLine(to: CGPoint(x: right.x, y: right.y + d))
    silhouette.addLine(to: CGPoint(x: front.x, y: front.y + d))
    silhouette.addLine(to: CGPoint(x: left.x, y: left.y + d))
    silhouette.addLine(to: left)
    silhouette.closeSubpath()
    ctx.addPath(silhouette)
    ctx.setFillColor(rgb(0x101418))
    ctx.fillPath()
    ctx.restoreGState()

    // --- Faces --------------------------------------------------------------------------
    func fill(_ face: Face, _ color: CGColor) {
        ctx.addPath(face.path)
        ctx.setFillColor(color)
        ctx.fillPath()
    }
    fill(topFace, rgb(0xF3F5F8))     // white top
    fill(leftFace, rgb(0xD23B31))    // red left
    fill(rightFace, rgb(0x2A9D57))   // green right

    // --- Top face: the blindfold "B" ----------------------------------------------------
    // A dark blindfold lies across the face — a thick rounded band with thinner straps running
    // out to the face's left and right corners — and the "B" is knocked out of it in the face
    // colour, so the letter *is* the blindfold rather than sitting next to it.
    let ink = rgb(0x14181F)
    let faceWhite = rgb(0xF3F5F8)
    let bFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 1000, nil)

    ctx.saveGState()
    ctx.addPath(topFace.path)
    ctx.clip()                       // straps stop exactly at the face edges

    // Straps: thin, running past both face corners (the clip trims them to the edge).
    let strapHalf: CGFloat = 0.072
    let straps = CGMutablePath()
    straps.addRect(CGRect(x: -0.10, y: 0.5 - strapHalf, width: 1.20, height: strapHalf * 2))
    ctx.addPath(transformed(straps, topFace.transform))
    ctx.setFillColor(ink)
    ctx.fillPath()

    // Blindfold body.
    let band = CGPath(roundedRect: CGRect(x: 0.185, y: 0.265, width: 0.63, height: 0.47),
                      cornerWidth: 0.10, cornerHeight: 0.10, transform: nil)
    ctx.addPath(transformed(band, topFace.transform))
    ctx.setFillColor(ink)
    ctx.fillPath()

    // The B, cut out of the band.
    let bPath = placeOnFace(textPath("B", font: bFont),
                            center: CGPoint(x: 0.5, y: 0.5), heightFraction: 0.33)
    ctx.addPath(transformed(bPath, topFace.transform))
    ctx.setFillColor(faceWhite)
    ctx.fillPath()
    ctx.restoreGState()

    // --- Side letters -------------------------------------------------------------------
    let sideFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 1000, nil)
    for (face, letter) in [(leftFace, "L"), (rightFace, "D")] {
        let path = placeOnFace(textPath(letter, font: sideFont),
                               center: CGPoint(x: 0.5, y: 0.52), heightFraction: 0.5)
        ctx.saveGState()
        ctx.addPath(face.path)
        ctx.clip()
        ctx.addPath(transformed(path, face.transform))
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // --- Edges --------------------------------------------------------------------------
    ctx.setStrokeColor(CGColor(srgbRed: 0.04, green: 0.06, blue: 0.09, alpha: 0.85))
    ctx.setLineWidth(9 * s)
    ctx.setLineJoin(.round)
    for face in [topFace, leftFace, rightFace] {
        ctx.addPath(face.path)
        ctx.strokePath()
    }

    return ctx.makeImage()
}

// MARK: - Entry point

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: GenerateAppIcon.swift <output.png> [size]\n".data(using: .utf8)!)
    exit(1)
}
let outURL = URL(fileURLWithPath: args[1])
let size = args.count >= 3 ? CGFloat(Int(args[2]) ?? 1024) : 1024

guard let image = drawIcon(size: size),
      let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil)
else {
    FileHandle.standardError.write("failed to render\n".data(using: .utf8)!)
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else {
    FileHandle.standardError.write("failed to write \(outURL.path)\n".data(using: .utf8)!)
    exit(1)
}
print("wrote \(outURL.path) (\(Int(size))×\(Int(size)))")
