@preconcurrency import AVFoundation
import Foundation

enum AudioFormatSpec {
    static let targetSampleRate: Double = 24_000
    static let targetChannels: AVAudioChannelCount = 1
    static let bytesPerSample: Int = MemoryLayout<Int16>.size
    static let bytesPerSecond: Int = Int(targetSampleRate) * bytesPerSample
    /// `AVAudioNode.installTap` documents supported buffer durations in `[100, 400]` ms.
    static let minTapDurationSeconds: Double = 0.1
    static let maxTapDurationSeconds: Double = 0.4
    static let maxTapOutputBytes: Int = Int((targetSampleRate * maxTapDurationSeconds).rounded()) * bytesPerSample // 19,200 B (400 ms)
    /// Bounded ~2x max tap backlog (800 ms + 40 ms resampler headroom) so normal 400 ms bursts never truncate.
    static let defaultCaptureMaxBytes: Int = 40_320 // 840 ms of 24 kHz mono 16-bit PCM
    static let defaultCaptureMaxChunks: Int = 96
    /// Split large tap callbacks (>100 ms) into <=100 ms even-aligned slices during delivery without holding back tail samples.
    static let defaultDeliveryChunkBytes: Int = 4_800 // 100 ms of 24 kHz mono 16-bit PCM
    static let defaultPlaybackMaxBytes: Int = 240_000 // 5 s of 24 kHz mono 16-bit PCM
    static let defaultPlaybackMaxBuffers: Int = 200
    static let defaultMaxInFlightPlaybackBuffers: Int = 8

    static func makeWireFormat() -> AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: true
        )!
    }

    static func makePlaybackFormat() -> AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: false
        )!
    }

    static func isValidHardwareFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate.isFinite
            && format.sampleRate > 0
            && format.channelCount > 0
    }

    static func preferredTapBufferFrames(for sampleRate: Double) -> AVAudioFrameCount {
        guard sampleRate.isFinite, sampleRate > 0 else { return 2_400 }
        let frames = Int((sampleRate * minTapDurationSeconds).rounded())
        return AVAudioFrameCount(max(256, min(frames, 65_536)))
    }
}

/// Converts arbitrary hardware input PCM buffers into 24 kHz mono signed 16-bit little-endian PCM.
/// Constructed once per audio graph configuration, reused across tap callbacks, and safely adapts
/// if the live tap delivers a buffer whose actual format differs from the initially negotiated format.
final class InputPCMConverter: @unchecked Sendable {
    private(set) var sourceFormat: AVAudioFormat
    let targetFormat: AVAudioFormat

    private var converter: AVAudioConverter
    private var scratchOutputBuffer: AVAudioPCMBuffer?

    init(sourceFormat: AVAudioFormat, targetFormat: AVAudioFormat = AudioFormatSpec.makeWireFormat()) throws {
        guard AudioFormatSpec.isValidHardwareFormat(sourceFormat) else {
            throw AudioServiceError.invalidHardwareFormat(
                sampleRate: sourceFormat.sampleRate,
                channels: sourceFormat.channelCount
            )
        }
        guard let converter = Self.makeConverter(from: sourceFormat, to: targetFormat) else {
            throw AudioServiceError.converterUnavailable
        }
        self.sourceFormat = sourceFormat
        self.targetFormat = targetFormat
        self.converter = converter
    }

    private static func makeConverter(
        from sourceFormat: AVAudioFormat,
        to targetFormat: AVAudioFormat
    ) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            return nil
        }
        converter.downmix = true
        if sourceFormat.channelCount > 2 && targetFormat.channelCount == 1 {
            // Safely select channel 0 for multi-channel audio interfaces without standard layouts.
            converter.channelMap = [0]
        }
        return converter
    }

    /// Converts a single input PCM buffer into tightly packed 24 kHz mono Int16 LE bytes.
    /// Must be called serially (one tap thread at a time).
    func convert(_ inputBuffer: AVAudioPCMBuffer) -> Data? {
        let inputFrames = inputBuffer.frameLength
        guard inputFrames > 0 else { return nil }

        let bufferFormat = inputBuffer.format
        // Fast path when hardware already matches 24 kHz mono Int16 interleaved.
        if formatsMatchDirectly(bufferFormat, targetFormat) {
            return extractInt16LittleEndian(from: inputBuffer)
        }

        // Adapt cleanly if the tap delivered a different live format than initially negotiated.
        if !formatsMatchSource(bufferFormat, sourceFormat) {
            guard AudioFormatSpec.isValidHardwareFormat(bufferFormat),
                  let adapted = Self.makeConverter(from: bufferFormat, to: targetFormat)
            else {
                return nil
            }
            self.sourceFormat = bufferFormat
            self.converter = adapted
            self.scratchOutputBuffer = nil
        }

        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let estimatedFrames = Int(ceil(Double(inputFrames) * ratio)) + 64
        let capacity = AVAudioFrameCount(max(64, estimatedFrames))

        let outputBuffer: AVAudioPCMBuffer
        if let existing = scratchOutputBuffer, existing.frameCapacity >= capacity {
            outputBuffer = existing
        } else if let allocated = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) {
            scratchOutputBuffer = allocated
            outputBuffer = allocated
        } else {
            return nil
        }

        let totalInputFrames = inputBuffer.frameLength
        var inputOffset: AVAudioFrameCount = 0
        var accumulated = Data()
        var iterations = 0
        let maxIterations = max(16, Int(totalInputFrames / 256) + 8)

        while iterations < maxIterations {
            iterations += 1
            outputBuffer.frameLength = 0
            var conversionError: NSError?

            let status = converter.convert(to: outputBuffer, error: &conversionError) { inNumberOfPackets, outStatus in
                guard inputOffset < totalInputFrames else {
                    outStatus.pointee = .noDataNow
                    return nil
                }

                let remaining = totalInputFrames - inputOffset
                if inputOffset == 0 && remaining <= inNumberOfPackets {
                    inputOffset = totalInputFrames
                    outStatus.pointee = .haveData
                    return inputBuffer
                }

                let chunkFrames = min(remaining, max(1, inNumberOfPackets))
                guard let slice = Self.makeSlice(of: inputBuffer, offset: inputOffset, frameCount: chunkFrames) else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                inputOffset += chunkFrames
                outStatus.pointee = .haveData
                return slice
            }

            guard conversionError == nil else {
                return accumulated.isEmpty ? nil : accumulated
            }

            if let chunk = extractInt16LittleEndian(from: outputBuffer) {
                accumulated.append(chunk)
            }

            switch status {
            case .haveData:
                if outputBuffer.frameLength == 0 && inputOffset >= totalInputFrames {
                    return accumulated.isEmpty ? nil : accumulated
                }
                continue
            case .inputRanDry:
                if inputOffset < totalInputFrames {
                    continue
                }
                return accumulated.isEmpty ? nil : accumulated
            case .endOfStream, .error:
                return accumulated.isEmpty ? nil : accumulated
            @unknown default:
                return accumulated.isEmpty ? nil : accumulated
            }
        }

        return accumulated.isEmpty ? nil : accumulated
    }

    static func makeSlice(
        of source: AVAudioPCMBuffer,
        offset: AVAudioFrameCount,
        frameCount: AVAudioFrameCount
    ) -> AVAudioPCMBuffer? {
        guard frameCount > 0,
              let slice = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: frameCount)
        else {
            return nil
        }
        slice.frameLength = frameCount

        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: source.audioBufferList))
        let dstList = UnsafeMutableAudioBufferListPointer(slice.mutableAudioBufferList)
        let bytesPerFrame = Int(source.format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0, srcList.count == dstList.count else { return nil }

        let byteOffset = Int(offset) * bytesPerFrame
        let byteCount = Int(frameCount) * bytesPerFrame
        for idx in 0..<srcList.count {
            guard let srcData = srcList[idx].mData, let dstData = dstList[idx].mData else {
                return nil
            }
            memcpy(dstData, srcData.advanced(by: byteOffset), byteCount)
            dstList[idx].mDataByteSize = UInt32(byteCount)
        }
        return slice
    }

    private func formatsMatchSource(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        guard formatsMatchDirectly(lhs, rhs) else { return false }
        if lhs.channelLayout == nil && rhs.channelLayout == nil {
            return true
        }
        return lhs.channelLayout == rhs.channelLayout
    }

    private func formatsMatchDirectly(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.commonFormat == rhs.commonFormat
            && lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.isInterleaved == rhs.isInterleaved
    }

    private func extractInt16LittleEndian(from buffer: AVAudioPCMBuffer) -> Data? {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channelData = buffer.int16ChannelData else { return nil }
        let byteCount = frames * AudioFormatSpec.bytesPerSample
        return Data(bytes: channelData[0], count: byteCount)
    }
}

/// Converts incoming 24 kHz mono signed 16-bit little-endian PCM bytes into an AVAudioPCMBuffer
/// matching the player node's connected format.
final class PlaybackPCMConverter: @unchecked Sendable {
    let sourceFormat: AVAudioFormat
    let targetFormat: AVAudioFormat

    private let converter: AVAudioConverter

    init(
        sourceFormat: AVAudioFormat = AudioFormatSpec.makeWireFormat(),
        targetFormat: AVAudioFormat = AudioFormatSpec.makePlaybackFormat()
    ) throws {
        guard AudioFormatSpec.isValidHardwareFormat(targetFormat) else {
            throw AudioServiceError.invalidHardwareFormat(
                sampleRate: targetFormat.sampleRate,
                channels: targetFormat.channelCount
            )
        }
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw AudioServiceError.converterUnavailable
        }
        self.sourceFormat = sourceFormat
        self.targetFormat = targetFormat
        self.converter = converter
    }

    /// Converts raw 24 kHz mono Int16 LE PCM data into a newly allocated playback buffer.
    /// Any trailing odd byte is ignored safely.
    func makeBuffer(from pcm: Data) -> AVAudioPCMBuffer? {
        let sampleCount = pcm.count / AudioFormatSpec.bytesPerSample
        guard sampleCount > 0 else { return nil }

        let inputFrames = AVAudioFrameCount(sampleCount)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputFrames),
              let dstSamples = inputBuffer.int16ChannelData?[0]
        else {
            return nil
        }

        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(dstSamples, base, sampleCount * AudioFormatSpec.bytesPerSample)
        }
        inputBuffer.frameLength = inputFrames

        // Fast path if target is identical to wire format.
        if targetFormat.commonFormat == sourceFormat.commonFormat
            && targetFormat.sampleRate == sourceFormat.sampleRate
            && targetFormat.channelCount == sourceFormat.channelCount
            && targetFormat.isInterleaved == sourceFormat.isInterleaved
        {
            return inputBuffer
        }

        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(max(1, Int(ceil(Double(sampleCount) * ratio)) + 64))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity),
              let tempBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity)
        else {
            return nil
        }
        outputBuffer.frameLength = 0

        let totalInputFrames = inputBuffer.frameLength
        var inputOffset: AVAudioFrameCount = 0
        var iterations = 0
        let maxIterations = max(16, Int(totalInputFrames / 256) + 8)
        let outBytesPerFrame = Int(targetFormat.streamDescription.pointee.mBytesPerFrame)
        guard outBytesPerFrame > 0 else { return nil }

        while iterations < maxIterations {
            iterations += 1
            tempBuffer.frameLength = 0
            var conversionError: NSError?

            let status = converter.convert(to: tempBuffer, error: &conversionError) { inNumberOfPackets, outStatus in
                guard inputOffset < totalInputFrames else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                let remaining = totalInputFrames - inputOffset
                if inputOffset == 0 && remaining <= inNumberOfPackets {
                    inputOffset = totalInputFrames
                    outStatus.pointee = .haveData
                    return inputBuffer
                }
                let chunkFrames = min(remaining, max(1, inNumberOfPackets))
                guard let slice = InputPCMConverter.makeSlice(
                    of: inputBuffer,
                    offset: inputOffset,
                    frameCount: chunkFrames
                ) else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                inputOffset += chunkFrames
                outStatus.pointee = .haveData
                return slice
            }

            guard conversionError == nil else { break }

            if tempBuffer.frameLength > 0 {
                let remainingOut = outputCapacity - outputBuffer.frameLength
                let framesToCopy = min(tempBuffer.frameLength, remainingOut)
                if framesToCopy > 0 {
                    let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: tempBuffer.audioBufferList))
                    let dstList = UnsafeMutableAudioBufferListPointer(outputBuffer.mutableAudioBufferList)
                    let dstOffsetBytes = Int(outputBuffer.frameLength) * outBytesPerFrame
                    let copyBytes = Int(framesToCopy) * outBytesPerFrame
                    for idx in 0..<min(srcList.count, dstList.count) {
                        if let srcData = srcList[idx].mData, let dstData = dstList[idx].mData {
                            memcpy(dstData.advanced(by: dstOffsetBytes), srcData, copyBytes)
                        }
                    }
                    outputBuffer.frameLength += framesToCopy
                }
            }

            switch status {
            case .haveData:
                if tempBuffer.frameLength == 0 && inputOffset >= totalInputFrames {
                    return outputBuffer.frameLength > 0 ? outputBuffer : nil
                }
                continue
            case .inputRanDry:
                if inputOffset < totalInputFrames {
                    continue
                }
                return outputBuffer.frameLength > 0 ? outputBuffer : nil
            case .endOfStream, .error:
                return outputBuffer.frameLength > 0 ? outputBuffer : nil
            @unknown default:
                return outputBuffer.frameLength > 0 ? outputBuffer : nil
            }
        }

        return outputBuffer.frameLength > 0 ? outputBuffer : nil
    }
}
