import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

enum CaptureGeometry {
    static let maxWidth: Int = 1280
    static let maxHeight: Int = 720

    /// Computes even target dimensions preserving aspect ratio, scaling down only,
    /// and strictly capped at 1280x720.
    static func targetDimensions(
        contentWidth: CGFloat,
        contentHeight: CGFloat,
        scale: CGFloat
    ) -> (width: Int, height: Int)? {
        guard contentWidth.isFinite,
              contentHeight.isFinite,
              scale.isFinite,
              contentWidth > 0,
              contentHeight > 0
        else {
            return nil
        }

        let effectiveScale = max(1.0, scale)
        let rawWidth = Double(contentWidth * effectiveScale)
        let rawHeight = Double(contentHeight * effectiveScale)
        guard rawWidth >= 2, rawHeight >= 2 else { return nil }

        let downscale = min(1.0, min(Double(maxWidth) / rawWidth, Double(maxHeight) / rawHeight))
        var width = Int((rawWidth * downscale).rounded(.down))
        var height = Int((rawHeight * downscale).rounded(.down))

        // NV12 requires even dimensions (4:2:0 chroma subsampling).
        width = max(2, min(maxWidth, width & ~1))
        height = max(2, min(maxHeight, height & ~1))
        return (width, height)
    }
}

enum SampleFrameOutcome: Sendable {
    case frame(data: Data, width: Int, height: Int)
    case idle
    case blank
    case suspended
    case started
    case stopped
    case invalid
}

enum NV12FramePacker {
    static func expectedByteCount(width: Int, height: Int) -> Int {
        width * height + width * (height / 2)
    }

    /// Packs a 2-plane NV12 (`420v` or `420f`) CVPixelBuffer into tightly packed NV12 bytes
    /// with zero row-stride padding: Y plane (`width * height`) followed immediately by
    /// interleaved UV plane (`width * (height / 2)`).
    static func pack(
        _ pixelBuffer: CVPixelBuffer,
        maxWidth: Int = CaptureGeometry.maxWidth,
        maxHeight: Int = CaptureGeometry.maxHeight
    ) -> (data: Data, width: Int, height: Int)? {
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        else {
            return nil
        }

        guard CVPixelBufferIsPlanar(pixelBuffer),
              CVPixelBufferGetPlaneCount(pixelBuffer) == 2
        else {
            return nil
        }

        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let yPlaneWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yPlaneHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let yBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)

        let uvPlaneWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvPlaneHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        let uvBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

        let width = yPlaneWidth & ~1
        let height = yPlaneHeight & ~1
        let chromaRows = height / 2

        guard width >= 2,
              height >= 2,
              width <= maxWidth,
              height <= maxHeight,
              yBytesPerRow >= width,
              uvPlaneWidth * 2 >= width,
              uvPlaneHeight >= chromaRows,
              uvBytesPerRow >= width,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)
        else {
            return nil
        }

        let yPackedBytes = width * height
        let uvPackedBytes = width * chromaRows
        var packed = Data(count: yPackedBytes + uvPackedBytes)

        packed.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.baseAddress else { return }

            if yBytesPerRow == width {
                memcpy(dst, yBase, yPackedBytes)
            } else {
                for row in 0..<height {
                    memcpy(dst.advanced(by: row * width), yBase.advanced(by: row * yBytesPerRow), width)
                }
            }

            let uvDst = dst.advanced(by: yPackedBytes)
            if uvBytesPerRow == width {
                memcpy(uvDst, uvBase, uvPackedBytes)
            } else {
                for row in 0..<chromaRows {
                    memcpy(uvDst.advanced(by: row * width), uvBase.advanced(by: row * uvBytesPerRow), width)
                }
            }
        }

        return (packed, width, height)
    }

    /// Inspects a ScreenCaptureKit CMSampleBuffer attachment status and packs `.complete` frames.
    static func extractFrame(from sampleBuffer: CMSampleBuffer) -> SampleFrameOutcome {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
            let rawStatus = attachments.first?[.status] as? Int,
            let status = SCFrameStatus(rawValue: rawStatus)
        else {
            return .invalid
        }

        switch status {
        case .complete:
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                  let packed = pack(pixelBuffer)
            else {
                return .invalid
            }
            return .frame(data: packed.data, width: packed.width, height: packed.height)
        case .idle:
            return .idle
        case .blank:
            return .blank
        case .suspended:
            return .suspended
        case .started:
            return .started
        case .stopped:
            return .stopped
        @unknown default:
            return .invalid
        }
    }
}
