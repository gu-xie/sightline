import AppKit

/// Render the exact same artwork used by the running app.
@main
struct IconGenerator {
    @MainActor static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileNoSuchFile) }
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in 1...2 {
                let side = points * scale
                guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                        bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { throw CocoaError(.fileWriteUnknown) }
                SightlineBrand.drawColorMark(in: context, rect: CGRect(x: 0, y: 0, width: side, height: side),
                                             pixelSize: CGFloat(side))
                guard let image = context.makeImage(),
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { throw CocoaError(.fileWriteUnknown) }
                let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
                try data.write(to: folder.appendingPathComponent(name))
            }
        }
    }
}
