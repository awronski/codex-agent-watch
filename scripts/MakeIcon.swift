import AppKit

// Original vector artwork for the app bundle. Render each icon at its own
// device resolution so the waveform remains legible in the Dock and Finder.
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 255) / 255,
                                           CGFloat((hex >> 8) & 255) / 255,
                                           CGFloat(hex & 255) / 255, alpha])!
}

func draw(at pixels: Int, to url: URL) throws {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    context.setLineJoin(.round)
    context.setLineCap(.round)

    func gradient(_ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
        context.saveGState()
        context.addPath(path)
        context.clip()
        let shading = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        context.drawLinearGradient(shading, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }
    func shadow(_ path: CGPath, y: CGFloat, blur: CGFloat, color: CGColor) {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: y * scale), blur: blur * scale, color: color)
        context.addPath(path)
        context.setFillColor(color)
        context.fillPath()
        context.restoreGState()
    }

    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 190, cornerHeight: 190, transform: nil)
    shadow(tile, y: -19, blur: 34, color: color(0x10193A, alpha: 0.45))
    gradient(tile, [color(0x578EFF), color(0x385BF9), color(0x4332BF)],
             from: CGPoint(x: 405, y: 930), to: CGPoint(x: 642, y: 111))
    context.addPath(tile)
    context.setStrokeColor(color(0xFFFFFF, alpha: 0.32))
    context.setLineWidth(5)
    context.strokePath()

    let bubble = CGMutablePath()
    bubble.move(to: CGPoint(x: 401, y: 760))
    bubble.addLine(to: CGPoint(x: 623, y: 760))
    bubble.addCurve(to: CGPoint(x: 796, y: 584), control1: CGPoint(x: 741, y: 760), control2: CGPoint(x: 796, y: 704))
    bubble.addLine(to: CGPoint(x: 796, y: 486))
    bubble.addCurve(to: CGPoint(x: 622, y: 313), control1: CGPoint(x: 796, y: 370), control2: CGPoint(x: 741, y: 313))
    bubble.addLine(to: CGPoint(x: 476, y: 313))
    bubble.addCurve(to: CGPoint(x: 321, y: 234), control1: CGPoint(x: 426, y: 270), control2: CGPoint(x: 383, y: 245))
    bubble.addCurve(to: CGPoint(x: 302, y: 262), control1: CGPoint(x: 300, y: 230), control2: CGPoint(x: 291, y: 246))
    bubble.addQuadCurve(to: CGPoint(x: 334, y: 323), control: CGPoint(x: 325, y: 299))
    bubble.addCurve(to: CGPoint(x: 228, y: 486), control1: CGPoint(x: 263, y: 348), control2: CGPoint(x: 228, y: 395))
    bubble.addLine(to: CGPoint(x: 228, y: 584))
    bubble.addCurve(to: CGPoint(x: 401, y: 760), control1: CGPoint(x: 228, y: 704), control2: CGPoint(x: 283, y: 760))
    bubble.closeSubpath()
    shadow(bubble, y: -11, blur: 20, color: color(0x141465, alpha: 0.54))
    gradient(bubble, [color(0xFFFFFF), color(0xE5EBFF)], from: CGPoint(x: 455, y: 693), to: CGPoint(x: 555, y: 256))

    context.setStrokeColor(color(0x364FEA))
    context.setLineWidth(pixels <= 32 ? 56 : 43)
    context.addLines(between: [CGPoint(x: 318, y: 520), CGPoint(x: 399, y: 520),
                               CGPoint(x: 463, y: 647), CGPoint(x: 546, y: 412),
                               CGPoint(x: 608, y: 520), CGPoint(x: 698, y: 520)])
    context.strokePath()

    let badge = CGPath(ellipseIn: CGRect(x: 649, y: 636, width: 187, height: 187), transform: nil)
    shadow(badge, y: -5, blur: 13, color: color(0x17285A, alpha: 0.4))
    gradient(badge, [color(0x4BE89D), color(0x09AF63)], from: CGPoint(x: 735, y: 818), to: CGPoint(x: 750, y: 647))
    context.addPath(badge)
    context.setStrokeColor(color(0xFFFFFF))
    context.setLineWidth(pixels <= 32 ? 28 : 22)
    context.strokePath()

    let representation = NSBitmapImageRep(cgImage: context.makeImage()!)
    try representation.representation(using: .png, properties: [:])!.write(to: url)
}

for size in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let suffix = factor == 2 ? "@2x" : ""
        try draw(at: size * factor, to: output.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
