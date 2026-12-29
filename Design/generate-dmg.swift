import AppKit

// Draw only the background. Finder supplies both draggable icons and their names.
@main
struct InstallerArtwork {
    static let width = 624
    static let height = 372
    @MainActor static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileNoSuchFile) }
        let base = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        for scale in 1...2 {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale,
                    pixelsHigh: height * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileWriteUnknown) }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            paint()
            NSGraphicsContext.restoreGraphicsState()
            bitmap.size = NSSize(width: width, height: height)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let name = scale == 1 ? "install.png" : "install@2x.png"
            try data.write(to: base.appendingPathComponent(name))
        }
    }

    @MainActor private static func paint() {
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        let ink = NSColor(srgbRed: 0.03, green: 0.17, blue: 0.20, alpha: 1)
        let teal = NSColor(srgbRed: 0.03, green: 0.51, blue: 0.49, alpha: 1)
        NSGradient(starting: .white, ending: NSColor(srgbRed: 0.87, green: 0.96, blue: 0.95, alpha: 1))?
            .draw(in: bounds, angle: 75)

        func center(_ text: String, at y: CGFloat, font: NSFont, color: NSColor) {
            let value = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            value.draw(at: NSPoint(x: (bounds.midX - value.size().width / 2).rounded(),
                                   y: (bounds.maxY - y - value.size().height / 2).rounded()))
        }
        let bold = NSFont.systemFont(ofSize: 30, weight: .bold)
        let rounded = bold.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 30) }
        center("Sightline", at: 46, font: rounded ?? bold, color: ink)
        center("Drag Sightline into Applications.", at: 82, font: .systemFont(ofSize: 16), color: ink)
        for side in [CGFloat(-1), 1] {
            for index in 0..<20 {
                let x = bounds.midX + side * (130 + 10 * CGFloat(index))
                let y = bounds.maxY - 48
                let magnitude = 2 + 23 * pow(sin(CGFloat(index) * 0.42), 2) * CGFloat(index) / 20
                teal.withAlphaComponent(0.05 + 0.016 * CGFloat(index)).setFill()
                NSBezierPath(roundedRect: NSRect(x: x - 1.6, y: y - magnitude, width: 3.2,
                                                  height: magnitude * 2), xRadius: 1.6, yRadius: 1.6).fill()
            }
        }
        let arrow = NSBezierPath()
        let y = bounds.maxY - 192
        arrow.move(to: NSPoint(x: 279, y: y))
        arrow.line(to: NSPoint(x: 345, y: y))
        arrow.move(to: NSPoint(x: 331, y: y + 14))
        arrow.line(to: NSPoint(x: 345, y: y))
        arrow.line(to: NSPoint(x: 331, y: y - 14))
        arrow.lineWidth = 4
        arrow.lineJoinStyle = .round
        arrow.lineCapStyle = .round
        teal.setStroke()
        arrow.stroke()
        center("Once opened, Sightline lives in your menu bar.", at: 332,
               font: .systemFont(ofSize: 13, weight: .medium), color: ink.withAlphaComponent(0.75))
    }
}
