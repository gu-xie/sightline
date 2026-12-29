import AppKit
import CoreGraphics

@MainActor
enum SightlineBrand {
    /// Monochrome 18pt macOS menu bar template symbol matching the Sightline app mark.
    static func menuIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            drawMenuSymbol(in: ctx, rect: rect)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Full-color Sightline optical-acoustic app mark rendered at the requested point size.
    static func mark(size: CGFloat) -> NSImage {
        let side = max(size, 1)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let scale = max(abs(ctx.convertToDeviceSpace(CGSize(width: 1, height: 1)).width), 1)
            let pixelSize = min(rect.width, rect.height) * scale
            drawColorMark(in: ctx, rect: rect, pixelSize: pixelSize)
            return true
        }
        image.isTemplate = false
        return image
    }

    // MARK: - Menu Bar Template Symbol (18pt)

    private static func drawMenuSymbol(in ctx: CGContext, rect: CGRect) {
        let side = min(rect.width, rect.height)
        let s = side / 18.0
        let cx = rect.midX
        let cy = rect.midY

        ctx.saveGState()
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        let ink = CGColor(gray: 0.0, alpha: 1.0)
        ctx.setFillColor(ink)
        ctx.setStrokeColor(ink)

        // Outer optical focus brackets (left & right precision arcs, synced at +/-48 deg).
        let arcRadius = 6.65 * s
        let arcHalfAngle = 48.0 * CGFloat.pi / 180.0
        ctx.setLineWidth(1.65 * s)
        ctx.setLineCap(.round)

        ctx.beginPath()
        ctx.addArc(center: CGPoint(x: cx, y: cy), radius: arcRadius,
                   startAngle: -arcHalfAngle, endAngle: arcHalfAngle, clockwise: false)
        ctx.strokePath()

        ctx.beginPath()
        ctx.addArc(center: CGPoint(x: cx, y: cy), radius: arcRadius,
                   startAngle: .pi - arcHalfAngle, endAngle: .pi + arcHalfAngle, clockwise: false)
        ctx.strokePath()

        // Centered 3-bar harmonic voice core along the vertical sightline axis.
        fillCapsule(in: ctx, center: CGPoint(x: cx, y: cy),
                    width: 1.90 * s, height: 10.0 * s)
        fillCapsule(in: ctx, center: CGPoint(x: cx - 3.20 * s, y: cy),
                    width: 1.60 * s, height: 5.2 * s)
        fillCapsule(in: ctx, center: CGPoint(x: cx + 3.20 * s, y: cy),
                    width: 1.60 * s, height: 5.2 * s)

        ctx.restoreGState()
    }

    // MARK: - Full-Color App Mark (Normalized 1024px Grid)

    static func drawColorMark(in ctx: CGContext, rect: CGRect, pixelSize: CGFloat) {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let side = min(rect.width, rect.height)
        let originX = rect.midX - side * 0.5
        let originY = rect.midY - side * 0.5
        let u = side / 1024.0

        // Gentle optical size compensation below 64px while keeping 16px bar gaps clean.
        let smallFactor: CGFloat = pixelSize >= 64 ? 0 : min(max((64.0 - pixelSize) / 48.0, 0), 1)
        let tinyFactor: CGFloat = pixelSize >= 24 ? 0 : min(max((24.0 - pixelSize) / 8.0, 0), 1)

        ctx.saveGState()
        ctx.translateBy(x: originX, y: originY)
        ctx.scaleBy(x: u, y: u)
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.interpolationQuality = .high

        // Apple macOS HIG silhouette: 824x824 G2-continuous rounded square centered in 1024x1024.
        let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
        let tilePath = continuousSquirclePath(in: tileRect, cornerRatio: 0.2237, smoothing: 0.60)

        // 1. Ambient & contact drop shadows beneath the squircle.
        if pixelSize >= 24 {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -18 * u),
                          blur: 28 * u,
                          color: rgba(colorSpace, 0.005, 0.025, 0.038, 0.34))
            ctx.addPath(tilePath)
            ctx.setFillColor(rgba(colorSpace, 0.02, 0.08, 0.12, 1.0))
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -4 * u),
                          blur: 7 * u,
                          color: rgba(colorSpace, 0.004, 0.018, 0.028, 0.26))
            ctx.addPath(tilePath)
            ctx.setFillColor(rgba(colorSpace, 0.02, 0.08, 0.12, 1.0))
            ctx.fillPath()
            ctx.restoreGState()
        }

        // 2. Clipped midnight-teal plate interior.
        ctx.saveGState()
        ctx.addPath(tilePath)
        ctx.clip()

        // Rich deep midnight-teal vertical body gradient.
        drawLinearGradient(
            in: ctx, colorSpace: colorSpace,
            stops: [
                (0.0, (0.056, 0.186, 0.242, 1.0)),
                (0.46, (0.028, 0.114, 0.158, 1.0)),
                (1.0, (0.015, 0.064, 0.094, 1.0))
            ],
            start: CGPoint(x: 512, y: 924),
            end: CGPoint(x: 512, y: 100)
        )

        // Subtle overhead directional studio illumination.
        drawRadialGradient(
            in: ctx, colorSpace: colorSpace,
            stops: [
                (0.0, (0.118, 0.375, 0.445, 0.38)),
                (0.52, (0.055, 0.215, 0.275, 0.14)),
                (1.0, (0.020, 0.090, 0.130, 0.0))
            ],
            center: CGPoint(x: 512, y: 825),
            startRadius: 0,
            endRadius: 530
        )

        // Recessed optical chamber (machined dark-teal lens barrel).
        let wellRadius: CGFloat = 336
        let wellRect = CGRect(x: 512 - wellRadius, y: 512 - wellRadius,
                              width: wellRadius * 2, height: wellRadius * 2)
        let wellPath = CGPath(ellipseIn: wellRect, transform: nil)

        ctx.saveGState()
        ctx.addPath(wellPath)
        ctx.clip()

        drawLinearGradient(
            in: ctx, colorSpace: colorSpace,
            stops: [
                (0.0, (0.010, 0.044, 0.066, 0.78)),
                (0.50, (0.020, 0.082, 0.116, 0.50)),
                (1.0, (0.062, 0.228, 0.280, 0.38))
            ],
            start: CGPoint(x: 512, y: 512 + wellRadius),
            end: CGPoint(x: 512, y: 512 - wellRadius)
        )

        // Restrained cyan-mint optical core bounce inside the chamber.
        drawRadialGradient(
            in: ctx, colorSpace: colorSpace,
            stops: [
                (0.0, (0.180, 0.805, 0.785, 0.24)),
                (0.45, (0.080, 0.450, 0.500, 0.11)),
                (1.0, (0.020, 0.110, 0.150, 0.0))
            ],
            center: CGPoint(x: 512, y: 512),
            startRadius: 0,
            endRadius: 315
        )

        // Subtle horizontal sightline datum filament.
        if pixelSize >= 64 {
            let filamentRect = CGRect(x: 184, y: 510.75, width: 656, height: 2.5)
            ctx.saveGState()
            ctx.clip(to: filamentRect)
            drawLinearGradient(
                in: ctx, colorSpace: colorSpace,
                stops: [
                    (0.0, (0.34, 0.92, 0.88, 0.0)),
                    (0.24, (0.36, 0.93, 0.88, 0.16)),
                    (0.50, (0.60, 0.98, 0.94, 0.28)),
                    (0.76, (0.36, 0.93, 0.88, 0.16)),
                    (1.0, (0.34, 0.92, 0.88, 0.0))
                ],
                start: CGPoint(x: 184, y: 512),
                end: CGPoint(x: 840, y: 512)
            )
            ctx.restoreGState()
        }

        ctx.restoreGState() // end optical well clip

        // Optical bezel hairline catching lower-lip top-down bounce.
        if pixelSize >= 48 {
            ctx.saveGState()
            if let bezelStroke = CGPath(__byStroking: wellPath, transform: nil,
                                        lineWidth: 2.5, lineCap: .round, lineJoin: .round, miterLimit: 4) {
                ctx.addPath(bezelStroke)
                ctx.clip()
                drawLinearGradient(
                    in: ctx, colorSpace: colorSpace,
                    stops: [
                        (0.0, (0.14, 0.50, 0.56, 0.12)),
                        (0.55, (0.28, 0.78, 0.80, 0.16)),
                        (1.0, (0.64, 0.97, 0.93, 0.32))
                    ],
                    start: CGPoint(x: 512, y: 512 + wellRadius),
                    end: CGPoint(x: 512, y: 512 - wellRadius)
                )
            }
            ctx.restoreGState()
        }

        // Precision inner calibration ring & subtle sightline ticks (large sizes).
        if pixelSize >= 96 {
            ctx.saveGState()
            ctx.setStrokeColor(rgba(colorSpace, 0.45, 0.93, 0.90, 0.09))
            ctx.setLineWidth(1.5)
            ctx.addEllipse(in: CGRect(x: 512 - 288, y: 512 - 288, width: 576, height: 576))
            ctx.strokePath()

            // Horizontal rangefinder ticks at 9 and 3 o'clock.
            ctx.setFillColor(rgba(colorSpace, 0.40, 0.92, 0.88, 0.44))
            fillCapsule(in: ctx, center: CGPoint(x: 512 - 311, y: 512), width: 30, height: 8.5)
            fillCapsule(in: ctx, center: CGPoint(x: 512 + 311, y: 512), width: 30, height: 8.5)

            // Quieter vertical datum ticks at 12 and 6 o'clock.
            ctx.setFillColor(rgba(colorSpace, 0.40, 0.92, 0.88, 0.22))
            fillCapsule(in: ctx, center: CGPoint(x: 512, y: 512 + 312), width: 6.5, height: 20)
            fillCapsule(in: ctx, center: CGPoint(x: 512, y: 512 - 312), width: 6.5, height: 20)
            ctx.restoreGState()
        }

        // Gentle optical scale boost for 16px/32px hero legibility.
        let heroScale: CGFloat = 1.0 + 0.07 * smallFactor
        ctx.saveGState()
        ctx.translateBy(x: 512, y: 512)
        ctx.scaleBy(x: heroScale, y: heroScale)
        ctx.translateBy(x: -512, y: -512)

        // 3. Hero Optical Focus Brackets (Left & Right Arcs, synced at +/-48 deg).
        let arcRadius: CGFloat = 238 + 20 * tinyFactor
        let arcWidth: CGFloat = 48 + 8 * smallFactor - 4 * tinyFactor
        let arcHalfAngle = 48.0 * CGFloat.pi / 180.0

        let arcsPath = CGMutablePath()
        arcsPath.addArc(center: CGPoint(x: 512, y: 512), radius: arcRadius,
                        startAngle: -arcHalfAngle, endAngle: arcHalfAngle, clockwise: false)
        let leftArcSubpath = CGMutablePath()
        leftArcSubpath.addArc(center: CGPoint(x: 512, y: 512), radius: arcRadius,
                              startAngle: .pi - arcHalfAngle, endAngle: .pi + arcHalfAngle, clockwise: false)
        arcsPath.addPath(leftArcSubpath)

        if let strokedArcs = CGPath(__byStroking: arcsPath, transform: nil,
                                    lineWidth: arcWidth, lineCap: .round, lineJoin: .round, miterLimit: 4) {
            if pixelSize >= 32 {
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -10 * u),
                              blur: 18 * u,
                              color: rgba(colorSpace, 0.0, 0.02, 0.03, 0.54))
                ctx.addPath(strokedArcs)
                ctx.setFillColor(rgba(colorSpace, 0.04, 0.24, 0.28, 1.0))
                ctx.fillPath()
                ctx.restoreGState()
            }

            if pixelSize >= 48 {
                ctx.saveGState()
                ctx.setShadow(offset: .zero,
                              blur: 24 * u,
                              color: rgba(colorSpace, 0.24, 0.90, 0.85, 0.26))
                ctx.addPath(strokedArcs)
                ctx.setFillColor(rgba(colorSpace, 0.16, 0.74, 0.78, 0.86))
                ctx.fillPath()
                ctx.restoreGState()
            }

            ctx.saveGState()
            ctx.addPath(strokedArcs)
            ctx.clip()
            drawLinearGradient(
                in: ctx, colorSpace: colorSpace,
                stops: [
                    (0.0, (0.585, 0.988, 0.905, 1.0)),
                    (0.36, (0.255, 0.905, 0.845, 1.0)),
                    (0.74, (0.105, 0.725, 0.790, 1.0)),
                    (1.0, (0.060, 0.525, 0.630, 1.0))
                ],
                start: CGPoint(x: 512, y: 726),
                end: CGPoint(x: 512, y: 298)
            )

            // Subtle upper-edge specular glaze.
            if pixelSize >= 64 {
                ctx.saveGState()
                ctx.translateBy(x: 0, y: -7)
                ctx.addPath(strokedArcs)
                ctx.addRect(CGRect(x: 150, y: 150, width: 724, height: 724))
                ctx.clip(using: .evenOdd)
                drawLinearGradient(
                    in: ctx, colorSpace: colorSpace,
                    stops: [
                        (0.0, (0.94, 1.0, 0.98, 0.30)),
                        (0.50, (0.75, 1.0, 0.96, 0.08)),
                        (1.0, (0.75, 1.0, 0.96, 0.0))
                    ],
                    start: CGPoint(x: 512, y: 730),
                    end: CGPoint(x: 512, y: 460)
                )
                ctx.restoreGState()
            }
            ctx.restoreGState()
        }

        // 4. Hero Acoustic Voice Core (3-Bar Vertical Sightline Triad, 2:1 harmonic ratio).
        let centerBarWidth: CGFloat = 55 + 6 * smallFactor - 12 * tinyFactor
        let centerBarHeight: CGFloat = 312 + 8 * smallFactor
        let sideBarWidth: CGFloat = 48 + 5 * smallFactor - 12 * tinyFactor
        let sideBarHeight: CGFloat = 156 + 8 * smallFactor
        let sideBarOffset: CGFloat = 104 + 18 * tinyFactor

        let leftBarPath = capsulePath(center: CGPoint(x: 512 - sideBarOffset, y: 512),
                                      width: sideBarWidth, height: sideBarHeight)
        let rightBarPath = capsulePath(center: CGPoint(x: 512 + sideBarOffset, y: 512),
                                       width: sideBarWidth, height: sideBarHeight)
        let centerBarPath = capsulePath(center: CGPoint(x: 512, y: 512),
                                        width: centerBarWidth, height: centerBarHeight)

        for barPath in [leftBarPath, rightBarPath] {
            if pixelSize >= 32 {
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -8 * u),
                              blur: 14 * u,
                              color: rgba(colorSpace, 0.0, 0.02, 0.03, 0.48))
                ctx.addPath(barPath)
                ctx.setFillColor(rgba(colorSpace, 0.06, 0.30, 0.34, 1.0))
                ctx.fillPath()
                ctx.restoreGState()
            }

            if pixelSize >= 48 {
                ctx.saveGState()
                ctx.setShadow(offset: .zero,
                              blur: 18 * u,
                              color: rgba(colorSpace, 0.26, 0.90, 0.86, 0.22))
                ctx.addPath(barPath)
                ctx.setFillColor(rgba(colorSpace, 0.18, 0.78, 0.80, 0.90))
                ctx.fillPath()
                ctx.restoreGState()
            }

            ctx.saveGState()
            ctx.addPath(barPath)
            ctx.clip()
            drawLinearGradient(
                in: ctx, colorSpace: colorSpace,
                stops: [
                    (0.0, (0.640, 0.990, 0.915, 1.0)),
                    (0.45, (0.240, 0.885, 0.840, 1.0)),
                    (1.0, (0.080, 0.600, 0.690, 1.0))
                ],
                start: CGPoint(x: 512, y: 512 + sideBarHeight * 0.5),
                end: CGPoint(x: 512, y: 512 - sideBarHeight * 0.5)
            )
            ctx.restoreGState()
        }

        // Focused luminous halo behind the central sightline bar.
        if pixelSize >= 48 {
            drawRadialGradient(
                in: ctx, colorSpace: colorSpace,
                stops: [
                    (0.0, (0.48, 0.98, 0.91, 0.26)),
                    (0.55, (0.22, 0.86, 0.83, 0.10)),
                    (1.0, (0.10, 0.60, 0.66, 0.0))
                ],
                center: CGPoint(x: 512, y: 516),
                startRadius: 0,
                endRadius: 175
            )
        }

        // Primary central sightline bar (luminous focal anchor).
        if pixelSize >= 32 {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -10 * u),
                          blur: 18 * u,
                          color: rgba(colorSpace, 0.0, 0.02, 0.03, 0.54))
            ctx.addPath(centerBarPath)
            ctx.setFillColor(rgba(colorSpace, 0.10, 0.46, 0.50, 1.0))
            ctx.fillPath()
            ctx.restoreGState()
        }

        ctx.saveGState()
        ctx.addPath(centerBarPath)
        ctx.clip()
        drawLinearGradient(
            in: ctx, colorSpace: colorSpace,
            stops: [
                (0.0, (0.790, 0.995, 0.945, 1.0)),
                (0.26, (0.520, 0.980, 0.895, 1.0)),
                (0.68, (0.215, 0.885, 0.835, 1.0)),
                (1.0, (0.088, 0.680, 0.768, 1.0))
            ],
            start: CGPoint(x: 512, y: 512 + centerBarHeight * 0.5),
            end: CGPoint(x: 512, y: 512 - centerBarHeight * 0.5)
        )

        // Restrained optical glass top-cap glaze.
        if pixelSize >= 64 {
            drawRadialGradient(
                in: ctx, colorSpace: colorSpace,
                stops: [
                    (0.0, (1.0, 1.0, 1.0, 0.16)),
                    (1.0, (1.0, 1.0, 1.0, 0.0))
                ],
                center: CGPoint(x: 512, y: 512 + centerBarHeight * 0.5 - 24),
                startRadius: 0,
                endRadius: 68
            )
        }
        ctx.restoreGState()

        ctx.restoreGState() // end heroScale transform

        // 5. Inner top bevel highlight along the macOS squircle rim.
        if pixelSize >= 32 {
            ctx.saveGState()
            if let rimPath = CGPath(__byStroking: tilePath, transform: nil,
                                    lineWidth: 5.5, lineCap: .round, lineJoin: .round, miterLimit: 4) {
                ctx.addPath(rimPath)
                ctx.clip()
                drawLinearGradient(
                    in: ctx, colorSpace: colorSpace,
                    stops: [
                        (0.0, (0.72, 0.98, 0.96, 0.30)),
                        (0.24, (0.45, 0.90, 0.88, 0.10)),
                        (0.76, (0.20, 0.65, 0.70, 0.02)),
                        (1.0, (0.32, 0.84, 0.86, 0.12))
                    ],
                    start: CGPoint(x: 512, y: 924),
                    end: CGPoint(x: 512, y: 100)
                )
            }
            ctx.restoreGState()
        }

        ctx.restoreGState() // end tile clip

        // Crisp outer hairline so the dark midnight-teal plate holds its edge on light desktops.
        if pixelSize >= 32 {
            ctx.saveGState()
            ctx.addPath(tilePath)
            ctx.setStrokeColor(rgba(colorSpace, 0.0, 0.020, 0.032, 0.28))
            ctx.setLineWidth(max(1.5, 1.0 / u))
            ctx.strokePath()
            ctx.restoreGState()
        }

        ctx.restoreGState()
    }

    // MARK: - Vector Helpers

    private static func fillCapsule(in ctx: CGContext, center: CGPoint, width: CGFloat, height: CGFloat) {
        ctx.addPath(capsulePath(center: center, width: width, height: height))
        ctx.fillPath()
    }

    private static func capsulePath(center: CGPoint, width: CGFloat, height: CGFloat) -> CGPath {
        let rect = CGRect(x: center.x - width * 0.5, y: center.y - height * 0.5, width: width, height: height)
        let radius = min(width, height) * 0.5
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// Exact G2-continuous macOS rounded-square squircle (flat straight edges + smooth cubic-to-arc corners).
    private static func continuousSquirclePath(in rect: CGRect, cornerRatio: CGFloat, smoothing: CGFloat) -> CGPath {
        let side = min(rect.width, rect.height)
        let half = side * 0.5
        let r = cornerRatio * side
        let p = min((1.0 + smoothing) * r, half)
        let alpha = (CGFloat.pi * 0.25) * smoothing
        let qx = r * (1.0 - sin(alpha))
        let qy = r * (1.0 - cos(alpha))
        let tx = qx + qy / tan(alpha)
        let d2 = qy / sin(alpha)
        let d1 = min(1.5 * d2 * d2 / (r * sin(alpha)), p - tx)
        let c1 = tx + d1

        let minX = rect.minX
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY

        let path = CGMutablePath()
        // Start on top edge approaching top-right corner, traverse clockwise.
        path.move(to: CGPoint(x: maxX - p, y: maxY))

        // Top-right corner
        path.addCurve(to: CGPoint(x: maxX - qx, y: maxY - qy),
                      control1: CGPoint(x: maxX - c1, y: maxY),
                      control2: CGPoint(x: maxX - tx, y: maxY))
        path.addArc(center: CGPoint(x: maxX - r, y: maxY - r), radius: r,
                    startAngle: .pi * 0.5 - alpha, endAngle: alpha, clockwise: true)
        path.addCurve(to: CGPoint(x: maxX, y: maxY - p),
                      control1: CGPoint(x: maxX, y: maxY - tx),
                      control2: CGPoint(x: maxX, y: maxY - c1))

        // Right edge to bottom-right corner
        path.addLine(to: CGPoint(x: maxX, y: minY + p))
        path.addCurve(to: CGPoint(x: maxX - qy, y: minY + qx),
                      control1: CGPoint(x: maxX, y: minY + c1),
                      control2: CGPoint(x: maxX, y: minY + tx))
        path.addArc(center: CGPoint(x: maxX - r, y: minY + r), radius: r,
                    startAngle: -alpha, endAngle: -(.pi * 0.5 - alpha), clockwise: true)
        path.addCurve(to: CGPoint(x: maxX - p, y: minY),
                      control1: CGPoint(x: maxX - tx, y: minY),
                      control2: CGPoint(x: maxX - c1, y: minY))

        // Bottom edge to bottom-left corner
        path.addLine(to: CGPoint(x: minX + p, y: minY))
        path.addCurve(to: CGPoint(x: minX + qx, y: minY + qy),
                      control1: CGPoint(x: minX + c1, y: minY),
                      control2: CGPoint(x: minX + tx, y: minY))
        path.addArc(center: CGPoint(x: minX + r, y: minY + r), radius: r,
                    startAngle: -(.pi * 0.5 + alpha), endAngle: -(.pi - alpha), clockwise: true)
        path.addCurve(to: CGPoint(x: minX, y: minY + p),
                      control1: CGPoint(x: minX, y: minY + tx),
                      control2: CGPoint(x: minX, y: minY + c1))

        // Left edge to top-left corner
        path.addLine(to: CGPoint(x: minX, y: maxY - p))
        path.addCurve(to: CGPoint(x: minX + qy, y: maxY - qx),
                      control1: CGPoint(x: minX, y: maxY - c1),
                      control2: CGPoint(x: minX, y: maxY - tx))
        path.addArc(center: CGPoint(x: minX + r, y: maxY - r), radius: r,
                    startAngle: .pi - alpha, endAngle: .pi * 0.5 + alpha, clockwise: true)
        path.addCurve(to: CGPoint(x: minX + p, y: maxY),
                      control1: CGPoint(x: minX + tx, y: maxY),
                      control2: CGPoint(x: minX + c1, y: maxY))

        path.closeSubpath()
        return path
    }

    private static func rgba(
        _ space: CGColorSpace, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat
    ) -> CGColor {
        CGColor(colorSpace: space, components: [r, g, b, a]) ?? CGColor(red: r, green: g, blue: b, alpha: a)
    }

    private static func drawLinearGradient(
        in ctx: CGContext,
        colorSpace: CGColorSpace,
        stops: [(CGFloat, (CGFloat, CGFloat, CGFloat, CGFloat))],
        start: CGPoint,
        end: CGPoint
    ) {
        let colors = stops.map { rgba(colorSpace, $0.1.0, $0.1.1, $0.1.2, $0.1.3) } as CFArray
        let locations = stops.map { $0.0 }
        guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations) else { return }
        ctx.drawLinearGradient(gradient, start: start, end: end,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    private static func drawRadialGradient(
        in ctx: CGContext,
        colorSpace: CGColorSpace,
        stops: [(CGFloat, (CGFloat, CGFloat, CGFloat, CGFloat))],
        center: CGPoint,
        startRadius: CGFloat,
        endRadius: CGFloat
    ) {
        let colors = stops.map { rgba(colorSpace, $0.1.0, $0.1.1, $0.1.2, $0.1.3) } as CFArray
        let locations = stops.map { $0.0 }
        guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations) else { return }
        ctx.drawRadialGradient(gradient,
                               startCenter: center, startRadius: startRadius,
                               endCenter: center, endRadius: endRadius,
                               options: [.drawsAfterEndLocation])
    }
}
