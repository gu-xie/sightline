@preconcurrency import AVFoundation
import Foundation
import XCTest
@testable import MediaKit

final class AudioConversionAndQueueTests: XCTestCase {
    func testInputConverter48kStereoFloat32To24kMonoInt16LE() throws {
        let sourceFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let converter = try InputPCMConverter(sourceFormat: sourceFormat)

        // Generate 100 ms of a 1 kHz sine wave at 48 kHz stereo (amplitude 0.5).
        let inputFrames: AVAudioFrameCount = 4_800
        let inputBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputFrames))
        inputBuffer.frameLength = inputFrames
        let channels = try XCTUnwrap(inputBuffer.floatChannelData)

        let frequency: Double = 1_000
        for i in 0..<Int(inputFrames) {
            let sample = Float(0.5 * sin(2.0 * Double.pi * frequency * Double(i) / 48_000.0))
            channels[0][i] = sample
            channels[1][i] = sample
        }

        let converted = try XCTUnwrap(converter.convert(inputBuffer))
        XCTAssertEqual(converted.count % 2, 0, "Output must be 16-bit PCM aligned")

        let outputSamples = decodeLittleEndianInt16(converted)
        // 4800 frames at 48 kHz -> ~2400 frames at 24 kHz (allow small polyphase resampler priming margin).
        XCTAssertGreaterThanOrEqual(outputSamples.count, 2_300)
        XCTAssertLessThanOrEqual(outputSamples.count, 2_450)

        // Check peak amplitude (~0.5 * 32767 = ~16383) and approximate 1 kHz zero-crossing rate.
        let peak = outputSamples.map { abs(Int($0)) }.max() ?? 0
        XCTAssertGreaterThan(peak, 12_000)
        XCTAssertLessThan(peak, 22_000)

        var zeroCrossings = 0
        for idx in 1..<outputSamples.count {
            if (outputSamples[idx - 1] < 0 && outputSamples[idx] >= 0)
                || (outputSamples[idx - 1] >= 0 && outputSamples[idx] < 0)
            {
                zeroCrossings += 1
            }
        }
        // 100 ms of 1 kHz sine has 100 cycles = ~200 zero crossings.
        XCTAssertGreaterThan(zeroCrossings, 175)
        XCTAssertLessThan(zeroCrossings, 225)
    }

    func testInputConverter44100MonoAnd4ChannelInterface() throws {
        let format441 = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)
        )
        let converter441 = try InputPCMConverter(sourceFormat: format441)
        let buf441 = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format441, frameCapacity: 4_410))
        buf441.frameLength = 4_410
        let ch441 = try XCTUnwrap(buf441.floatChannelData)[0]
        for i in 0..<4_410 {
            ch441[i] = Float(0.4 * sin(2.0 * Double.pi * 500.0 * Double(i) / 44_100.0))
        }

        let out441 = try XCTUnwrap(converter441.convert(buf441))
        let samples441 = decodeLittleEndianInt16(out441)
        XCTAssertGreaterThanOrEqual(samples441.count, 2_300)
        XCTAssertLessThanOrEqual(samples441.count, 2_450)

        // Multi-channel (4ch) audio interface format with explicit layout.
        let layout4ch = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Quadraphonic))
        let format4ch = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: layout4ch
        )
        let converter4ch = try InputPCMConverter(sourceFormat: format4ch)
        let buf4ch = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format4ch, frameCapacity: 960))
        buf4ch.frameLength = 960
        let ch4 = try XCTUnwrap(buf4ch.floatChannelData)
        for i in 0..<960 {
            ch4[0][i] = 0.5
            ch4[1][i] = 0.0
            ch4[2][i] = 0.0
            ch4[3][i] = 0.0
        }

        let out4ch = try XCTUnwrap(converter4ch.convert(buf4ch))
        let samples4ch = decodeLittleEndianInt16(out4ch)
        XCTAssertFalse(samples4ch.isEmpty)
        let maxAbs = samples4ch.map { abs(Int($0)) }.max() ?? 0
        // CoreAudio quadraphonic downmix weights a single active channel by ~-10 dB (~5180 at 0.5 amplitude).
        XCTAssertGreaterThan(maxAbs, 4_000)
    }

    func testInputConverterDirect24kMonoInt16LittleEndianPreservesExactSamples() throws {
        let wireFormat = AudioFormatSpec.makeWireFormat()
        let converter = try InputPCMConverter(sourceFormat: wireFormat)

        let expected: [Int16] = [Int16.min, -12_345, -1, 0, 1, 12_345, Int16.max]
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: AVAudioFrameCount(expected.count)))
        buffer.frameLength = AVAudioFrameCount(expected.count)
        let dst = try XCTUnwrap(buffer.int16ChannelData)[0]
        for (i, sample) in expected.enumerated() {
            dst[i] = sample
        }

        let data = try XCTUnwrap(converter.convert(buffer))
        XCTAssertEqual(data.count, expected.count * 2)
        XCTAssertEqual(decodeLittleEndianInt16(data), expected)

        // Verify explicit little-endian byte ordering for 0x1234 (4660).
        let endianBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: 1))
        endianBuffer.frameLength = 1
        try XCTUnwrap(endianBuffer.int16ChannelData)[0][0] = 0x1234
        let endianData = try XCTUnwrap(converter.convert(endianBuffer))
        XCTAssertEqual([UInt8](endianData), [0x34, 0x12])
    }

    func testInputConverterHandlesInvalidFormatAndEmptyBufferSafely() throws {
        let invalidFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 0, channels: 1, interleaved: false)
        )
        XCTAssertThrowsError(try InputPCMConverter(sourceFormat: invalidFormat)) { error in
            XCTAssertEqual(error as? AudioServiceError, .invalidHardwareFormat(sampleRate: 0, channels: 1))
        }

        let validFormat = AudioFormatSpec.makeWireFormat()
        let converter = try InputPCMConverter(sourceFormat: validFormat)
        let emptyBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: validFormat, frameCapacity: 16))
        emptyBuffer.frameLength = 0
        XCTAssertNil(converter.convert(emptyBuffer))
    }

    func testPlaybackConverterInt16LEToFloat32AndOddByteSafety() throws {
        let converter = try PlaybackPCMConverter()

        let samples: [Int16] = [0, 16_384, -16_384, 32_767, -32_768]
        let pcm = encodeLittleEndianInt16(samples)
        let buffer = try XCTUnwrap(converter.makeBuffer(from: pcm))

        XCTAssertEqual(buffer.format.sampleRate, 24_000)
        XCTAssertEqual(buffer.format.channelCount, 1)
        XCTAssertEqual(Int(buffer.frameLength), samples.count)

        let floats = try XCTUnwrap(buffer.floatChannelData)[0]
        XCTAssertEqual(floats[0], 0.0, accuracy: 0.001)
        XCTAssertEqual(floats[1], 0.5, accuracy: 0.002)
        XCTAssertEqual(floats[2], -0.5, accuracy: 0.002)
        XCTAssertEqual(floats[3], 1.0, accuracy: 0.002)
        XCTAssertEqual(floats[4], -1.0, accuracy: 0.002)

        // Empty and 1-byte inputs return nil safely.
        XCTAssertNil(converter.makeBuffer(from: Data()))
        XCTAssertNil(converter.makeBuffer(from: Data([0xFF])))

        // 5-byte input safely ignores trailing odd byte and yields 2 frames.
        var oddData = encodeLittleEndianInt16([8_192, -8_192])
        oddData.append(0xAB)
        let oddBuffer = try XCTUnwrap(converter.makeBuffer(from: oddData))
        XCTAssertEqual(oddBuffer.frameLength, 2)

        // Large playback chunk (> 4096 frames) converts all frames without silent truncation.
        let largeSamples = (0..<9_600).map { Int16(($0 % 2 == 0) ? 12_000 : -12_000) }
        let largeBuffer = try XCTUnwrap(converter.makeBuffer(from: encodeLittleEndianInt16(largeSamples)))
        XCTAssertEqual(Int(largeBuffer.frameLength), largeSamples.count)
    }

    func testBoundedCaptureQueueDropsOldestAndEnforcesGeneration() {
        let queue = BoundedCaptureQueue(maxBytes: 12, maxChunks: 3)
        let gen1 = queue.activateNewGeneration()

        // First enqueue schedules drain; subsequent enqueues coalesce (return false).
        XCTAssertTrue(queue.enqueue(Data([1, 0, 1, 0]), forGeneration: gen1))
        XCTAssertFalse(queue.enqueue(Data([2, 0, 2, 0]), forGeneration: gen1))
        XCTAssertFalse(queue.enqueue(Data([3, 0, 3, 0]), forGeneration: gen1))
        XCTAssertFalse(queue.enqueue(Data([4, 0, 4, 0]), forGeneration: gen1))
        XCTAssertFalse(queue.enqueue(Data([5, 0, 5, 0]), forGeneration: gen1))

        XCTAssertEqual(queue.queuedChunkCount, 3)
        XCTAssertEqual(queue.queuedBytes, 12)
        XCTAssertEqual(queue.droppedChunkCount, 2)

        // Wrong generation cannot drain or enqueue.
        XCTAssertTrue(queue.drain(forGeneration: gen1 + 1).isEmpty)
        XCTAssertFalse(queue.enqueue(Data([9, 0]), forGeneration: gen1 + 1))

        let drained = queue.drain(forGeneration: gen1)
        XCTAssertEqual(drained, [Data([3, 0, 3, 0]), Data([4, 0, 4, 0]), Data([5, 0, 5, 0])])

        // Oversized single chunk keeps freshest even-aligned tail within maxBytes.
        let oversized = Data(0..<20)
        XCTAssertTrue(queue.enqueue(oversized, forGeneration: gen1))
        let trimmed = queue.drain(forGeneration: gen1)
        XCTAssertEqual(trimmed.count, 1)
        XCTAssertEqual(trimmed[0], Data(8..<20))

        // Deactivate purges everything and rejects old generation.
        XCTAssertTrue(queue.enqueue(Data([7, 0]), forGeneration: gen1))
        _ = queue.deactivate()
        XCTAssertEqual(queue.queuedChunkCount, 0)
        XCTAssertFalse(queue.isGenerationActive(gen1))
        XCTAssertTrue(queue.drain(forGeneration: gen1).isEmpty)
    }

    func testBoundedPlaybackQueueDropsOldestAndIgnoresFlushedCompletions() throws {
        let queue = BoundedPlaybackQueue(maxBytes: 12, maxBuffers: 2, maxInFlight: 2)
        let format = AudioFormatSpec.makePlaybackFormat()

        func makeBuf(_ marker: Float) throws -> AVAudioPCMBuffer {
            let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
            b.frameLength = 2
            try XCTUnwrap(b.floatChannelData)[0][0] = marker
            return b
        }

        // First 2 enqueued and popped into in-flight slots.
        let gen1 = queue.enqueue(try makeBuf(1), byteCount: 4)
        _ = queue.enqueue(try makeBuf(2), byteCount: 4)
        let p1 = try XCTUnwrap(queue.popNextReady(forGeneration: gen1))
        let p2 = try XCTUnwrap(queue.popNextReady(forGeneration: gen1))
        XCTAssertEqual(try XCTUnwrap(p1.floatChannelData)[0][0], 1)
        XCTAssertEqual(try XCTUnwrap(p2.floatChannelData)[0][0], 2)
        XCTAssertNil(queue.popNextReady(forGeneration: gen1))
        XCTAssertEqual(queue.inFlightCount, 2)

        // Next 4 are queued in a capacity-2 queue -> markers 3 and 4 dropped, 5 and 6 retained.
        _ = queue.enqueue(try makeBuf(3), byteCount: 4)
        _ = queue.enqueue(try makeBuf(4), byteCount: 4)
        _ = queue.enqueue(try makeBuf(5), byteCount: 4)
        _ = queue.enqueue(try makeBuf(6), byteCount: 4)
        XCTAssertEqual(queue.queuedBufferCount, 2)
        XCTAssertEqual(queue.droppedBufferCount, 2)

        // Completing one in-flight releases slot without claiming a replacement slot yet.
        XCTAssertTrue(queue.completeInFlight(forGeneration: gen1))
        XCTAssertEqual(queue.inFlightCount, 1)
        // Second completion before pump coalesces (returns false).
        XCTAssertFalse(queue.completeInFlight(forGeneration: gen1))
        XCTAssertEqual(queue.inFlightCount, 0)

        queue.clearPumpScheduled(forGeneration: gen1)
        let popped = try XCTUnwrap(queue.popNextReady(forGeneration: gen1))
        XCTAssertEqual(try XCTUnwrap(popped.floatChannelData)[0][0], 5)
        XCTAssertEqual(queue.inFlightCount, 1)

        // Releasing a failed schedule decrements inFlightCount cleanly without pumping.
        queue.releaseInFlightWithoutPump(forGeneration: gen1)
        XCTAssertEqual(queue.inFlightCount, 0)

        // Flush invalidates old generation; stale completions must not alter new generation state.
        let newGen = queue.flush()
        XCTAssertEqual(queue.queuedBufferCount, 0)
        XCTAssertEqual(queue.inFlightCount, 0)

        let gen2 = queue.enqueue(try makeBuf(99), byteCount: 4)
        XCTAssertEqual(gen2, newGen)
        XCTAssertNotNil(queue.popNextReady(forGeneration: newGen))
        XCTAssertEqual(queue.inFlightCount, 1)

        XCTAssertFalse(queue.completeInFlight(forGeneration: gen1))
        XCTAssertEqual(queue.inFlightCount, 1)
    }

    func testPreferredTapBufferFramesRespectsSupported100To400msRange() {
        XCTAssertEqual(AudioFormatSpec.preferredTapBufferFrames(for: 16_000), 1_600)
        XCTAssertEqual(AudioFormatSpec.preferredTapBufferFrames(for: 24_000), 2_400)
        XCTAssertEqual(AudioFormatSpec.preferredTapBufferFrames(for: 44_100), 4_410)
        XCTAssertEqual(AudioFormatSpec.preferredTapBufferFrames(for: 48_000), 4_800)
        XCTAssertEqual(AudioFormatSpec.preferredTapBufferFrames(for: 96_000), 9_600)
        XCTAssertEqual(AudioFormatSpec.preferredTapBufferFrames(for: 0), 2_400)
        XCTAssertEqual(AudioFormatSpec.preferredTapBufferFrames(for: .nan), 2_400)
    }

    func testInputConverterSupportsReal400msTapBuffersAt44100And48000PreservingFirstAndFinalSamples() throws {
        // 44.1 kHz mono 400 ms callback (17,640 frames) -> ~9,600 samples (~19,200 bytes) with no truncation.
        let format441 = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)
        )
        let converter441 = try InputPCMConverter(sourceFormat: format441)
        let frames441: AVAudioFrameCount = 17_640
        let buf441 = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format441, frameCapacity: frames441))
        buf441.frameLength = frames441
        let ch441 = try XCTUnwrap(buf441.floatChannelData)[0]
        for i in 0..<Int(frames441) {
            // Distinct amplitude envelope: active tone at start (0..4410), quiet middle, active tone at end.
            let amp: Double = (i < 4_410 || i >= 13_230) ? 0.6 : 0.0
            ch441[i] = Float(amp * sin(2.0 * Double.pi * 800.0 * Double(i) / 44_100.0))
        }

        let out441 = try XCTUnwrap(converter441.convert(buf441))
        XCTAssertEqual(out441.count % 2, 0)
        let samples441 = decodeLittleEndianInt16(out441)
        XCTAssertGreaterThanOrEqual(samples441.count, 9_500)
        XCTAssertLessThanOrEqual(samples441.count, 9_660)

        let headPeak = samples441.prefix(2_400).map { abs(Int($0)) }.max() ?? 0
        let midPeak = samples441.dropFirst(3_000).prefix(3_000).map { abs(Int($0)) }.max() ?? 0
        let tailPeak = samples441.suffix(2_400).map { abs(Int($0)) }.max() ?? 0
        XCTAssertGreaterThan(headPeak, 12_000, "First captured samples must be preserved")
        XCTAssertLessThan(midPeak, 500, "Middle silence should remain quiet")
        XCTAssertGreaterThan(tailPeak, 12_000, "Final captured samples must be preserved")

        // 48 kHz stereo 400 ms callback (19,200 frames) -> ~9,600 samples (~19,200 bytes).
        let format48 = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let converter48 = try InputPCMConverter(sourceFormat: format48)
        let frames48: AVAudioFrameCount = 19_200
        let buf48 = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format48, frameCapacity: frames48))
        buf48.frameLength = frames48
        let ch48 = try XCTUnwrap(buf48.floatChannelData)
        for i in 0..<Int(frames48) {
            let s = Float(0.5 * sin(2.0 * Double.pi * 1_000.0 * Double(i) / 48_000.0))
            ch48[0][i] = s
            ch48[1][i] = s
        }
        let out48 = try XCTUnwrap(converter48.convert(buf48))
        let samples48 = decodeLittleEndianInt16(out48)
        XCTAssertGreaterThanOrEqual(samples48.count, 9_500)
        XCTAssertLessThanOrEqual(samples48.count, 9_660)
    }

    func testInputConverterAdaptsWhenActualTapBufferFormatDiffersFromNegotiatedFormat() throws {
        // Negotiated format: 48 kHz stereo Float32.
        let negotiated = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let converter = try InputPCMConverter(sourceFormat: negotiated)

        // Actual live tap buffer arrives as 44.1 kHz mono Float32 (100 ms = 4,410 frames).
        let actual441 = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)
        )
        let buf441 = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: actual441, frameCapacity: 4_410))
        buf441.frameLength = 4_410
        let data441 = try XCTUnwrap(buf441.floatChannelData)[0]
        for i in 0..<4_410 {
            data441[i] = Float(0.5 * sin(2.0 * Double.pi * 600.0 * Double(i) / 44_100.0))
        }

        let converted441 = try XCTUnwrap(converter.convert(buf441))
        let samples441 = decodeLittleEndianInt16(converted441)
        XCTAssertEqual(converter.sourceFormat.sampleRate, 44_100)
        XCTAssertEqual(converter.sourceFormat.channelCount, 1)
        XCTAssertGreaterThanOrEqual(samples441.count, 2_300)
        XCTAssertLessThanOrEqual(samples441.count, 2_450)
        XCTAssertGreaterThan(samples441.map { abs(Int($0)) }.max() ?? 0, 12_000)

        // Subsequent buffer arrives as 16 kHz mono Float32 (100 ms = 1,600 frames) -> upsamples to ~2,400 frames.
        let actual16k = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let buf16k = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: actual16k, frameCapacity: 1_600))
        buf16k.frameLength = 1_600
        let data16k = try XCTUnwrap(buf16k.floatChannelData)[0]
        for i in 0..<1_600 {
            data16k[i] = Float(0.5 * sin(2.0 * Double.pi * 400.0 * Double(i) / 16_000.0))
        }

        let converted16k = try XCTUnwrap(converter.convert(buf16k))
        let samples16k = decodeLittleEndianInt16(converted16k)
        XCTAssertEqual(converter.sourceFormat.sampleRate, 16_000)
        XCTAssertGreaterThanOrEqual(samples16k.count, 2_300)
        XCTAssertLessThanOrEqual(samples16k.count, 2_460)
    }

    func testDefaultBoundedCaptureQueueHandles400msBurstsWithoutTruncationAndBoundsBacklog() {
        let queue = BoundedCaptureQueue()
        let gen = queue.activateNewGeneration()

        // Two back-to-back 400 ms bursts with resampler headroom (19,216 B each = 38,432 B <= 40,320 B).
        let burst1 = Data((0..<19_216).map { UInt8($0 & 0xFF) })
        let burst2 = Data((0..<19_216).map { UInt8(($0 &+ 7) & 0xFF) })

        XCTAssertTrue(queue.enqueue(burst1, forGeneration: gen))
        XCTAssertFalse(queue.enqueue(burst2, forGeneration: gen))
        XCTAssertEqual(queue.droppedChunkCount, 0, "Normal 2x 400 ms burst must not drop or truncate")
        XCTAssertEqual(queue.queuedBytes, 38_432)

        let drained = queue.drain(forGeneration: gen)
        XCTAssertEqual(drained, [burst1, burst2])

        // A 3x 400 ms backlog exceeding ~2x max tap drops only the oldest burst and remains bounded.
        let burst3 = Data(repeating: 0x33, count: 19_200)
        XCTAssertTrue(queue.enqueue(burst1, forGeneration: gen))
        XCTAssertFalse(queue.enqueue(burst2, forGeneration: gen))
        XCTAssertFalse(queue.enqueue(burst3, forGeneration: gen))
        XCTAssertEqual(queue.droppedChunkCount, 1)
        XCTAssertLessThanOrEqual(queue.queuedBytes, AudioFormatSpec.defaultCaptureMaxBytes)
        XCTAssertEqual(queue.drain(forGeneration: gen), [burst2, burst3])
    }

    func testBoundedCaptureQueueMutePurgesFencesEpochsAndUnmuteHostTimeFence() {
        let queue = BoundedCaptureQueue(maxBytes: 64, maxChunks: 8)
        let maxAge: UInt64 = 1_000
        let token1 = queue.activateNewToken()
        XCTAssertFalse(queue.isMuted)
        XCTAssertFalse(queue.hasActiveUnmuteFence)

        // Enqueue unmuted audio, then mute -> purges queue and advances epoch.
        let epochBeforeMute = try! XCTUnwrap(
            queue.beginCapture(
                forGeneration: token1.generation,
                bufferStartHostTime: 500,
                nowHostTime: 600,
                maxReliableHostTimeAge: maxAge
            )
        )
        XCTAssertEqual(epochBeforeMute, token1.inputEpoch)
        XCTAssertTrue(queue.enqueue(Data([1, 0, 2, 0]), forGeneration: token1.generation, inputEpoch: epochBeforeMute))
        XCTAssertEqual(queue.queuedChunkCount, 1)

        let mutedToken = try! XCTUnwrap(queue.setMuted(true))
        XCTAssertTrue(queue.isMuted)
        XCTAssertEqual(queue.queuedChunkCount, 0)
        XCTAssertEqual(queue.queuedBytes, 0)
        XCTAssertNotEqual(mutedToken.inputEpoch, token1.inputEpoch)

        // Stale in-flight conversion from before mute is rejected even if attempted while muted or after unmute.
        XCTAssertFalse(queue.enqueue(Data([3, 0]), forGeneration: token1.generation, inputEpoch: epochBeforeMute))
        XCTAssertTrue(queue.drain(forGeneration: token1.generation, inputEpoch: epochBeforeMute).isEmpty)
        XCTAssertNil(
            queue.beginCapture(
                forGeneration: token1.generation,
                bufferStartHostTime: 700,
                nowHostTime: 800,
                maxReliableHostTimeAge: maxAge
            )
        )

        // Route rebuild preserves mute state.
        let rebuiltToken = try! XCTUnwrap(queue.rotateTokenForRebuild())
        XCTAssertTrue(queue.isMuted)
        XCTAssertNotEqual(rebuiltToken.generation, token1.generation)
        XCTAssertNil(
            queue.beginCapture(
                forGeneration: rebuiltToken.generation,
                bufferStartHostTime: 900,
                nowHostTime: 950,
                maxReliableHostTimeAge: maxAge
            )
        )

        // Unmute arms hostTime fence at 1_000.
        let unmutedToken = try! XCTUnwrap(queue.setMuted(false, unmuteHostTime: 1_000))
        XCTAssertFalse(queue.isMuted)
        XCTAssertTrue(queue.hasActiveUnmuteFence)

        // Pre-mute in-flight enqueue still rejected after unmute (ABA safety).
        XCTAssertFalse(queue.enqueue(Data([4, 0]), forGeneration: token1.generation, inputEpoch: epochBeforeMute))
        XCTAssertFalse(queue.enqueue(Data([4, 0]), forGeneration: rebuiltToken.generation, inputEpoch: rebuiltToken.inputEpoch))

        // Reliable hostTime < unmuteHostTime (spanned unmute) -> dropped, fence remains active.
        XCTAssertNil(
            queue.beginCapture(
                forGeneration: rebuiltToken.generation,
                bufferStartHostTime: 900,
                nowHostTime: 1_050,
                maxReliableHostTimeAge: maxAge
            )
        )
        XCTAssertTrue(queue.hasActiveUnmuteFence)

        // Reliable hostTime == unmuteHostTime (exact boundary) -> dropped, fence remains active.
        XCTAssertNil(
            queue.beginCapture(
                forGeneration: rebuiltToken.generation,
                bufferStartHostTime: 1_000,
                nowHostTime: 1_060,
                maxReliableHostTimeAge: maxAge
            )
        )
        XCTAssertTrue(queue.hasActiveUnmuteFence)

        // Reliable hostTime > unmuteHostTime -> accepted and clears fence.
        let postUnmuteEpoch = queue.beginCapture(
            forGeneration: rebuiltToken.generation,
            bufferStartHostTime: 1_001,
            nowHostTime: 1_100,
            maxReliableHostTimeAge: maxAge
        )
        XCTAssertEqual(postUnmuteEpoch, unmutedToken.inputEpoch)
        XCTAssertFalse(queue.hasActiveUnmuteFence)

        // Unreliable hostTime fallbacks (nil, zero, future, stale-epoch): each skips exactly the next buffer.
        let unreliableCases: [(start: UInt64?, unmuteAt: UInt64, now: UInt64)] = [
            (nil, 2_000, 2_100),
            (0, 3_000, 3_100),
            (4_500, 4_000, 4_100), // future hostTime (> now)
            (4_000, 6_000, 6_100), // age 2_100 > maxAge 1_000
        ]
        for testCase in unreliableCases {
            _ = queue.setMuted(true)
            let token = try! XCTUnwrap(queue.setMuted(false, unmuteHostTime: testCase.unmuteAt))
            XCTAssertTrue(queue.hasActiveUnmuteFence)
            // First buffer skipped and clears fence.
            XCTAssertNil(
                queue.beginCapture(
                    forGeneration: rebuiltToken.generation,
                    bufferStartHostTime: testCase.start,
                    nowHostTime: testCase.now,
                    maxReliableHostTimeAge: maxAge
                )
            )
            XCTAssertFalse(queue.hasActiveUnmuteFence)
            // Next buffer accepted even with unreliable timestamp.
            XCTAssertEqual(
                queue.beginCapture(
                    forGeneration: rebuiltToken.generation,
                    bufferStartHostTime: testCase.start,
                    nowHostTime: testCase.now + 100,
                    maxReliableHostTimeAge: maxAge
                ),
                token.inputEpoch
            )
        }

        // New activation and deactivation reset mute state.
        _ = queue.setMuted(true)
        XCTAssertTrue(queue.isMuted)
        _ = queue.activateNewToken()
        XCTAssertFalse(queue.isMuted)
        XCTAssertFalse(queue.hasActiveUnmuteFence)

        _ = queue.setMuted(true)
        XCTAssertTrue(queue.isMuted)
        _ = queue.deactivateToken()
        XCTAssertFalse(queue.isMuted)
        XCTAssertFalse(queue.hasActiveUnmuteFence)
    }

    func testBoundedCaptureQueueFinishAndDrainAtomicallyRevokesAndPreventsReplays() {
        let queue = BoundedCaptureQueue(maxBytes: 64, maxChunks: 8)
        let token = queue.activateNewToken()

        XCTAssertTrue(queue.enqueue(Data([1, 0, 2, 0]), forGeneration: token.generation, inputEpoch: token.inputEpoch))
        XCTAssertFalse(queue.enqueue(Data([3, 0, 4, 0]), forGeneration: token.generation, inputEpoch: token.inputEpoch))

        let finished = queue.finishAndDrain()
        XCTAssertTrue(finished.wasActive)
        XCTAssertEqual(finished.chunks, [Data([1, 0, 2, 0]), Data([3, 0, 4, 0])])
        XCTAssertFalse(queue.isGenerationActive(token.generation))
        XCTAssertEqual(queue.queuedChunkCount, 0)

        // All subsequent operations on the revoked session fail cleanly with no replay.
        XCTAssertNil(
            queue.beginCapture(
                forGeneration: token.generation,
                bufferStartHostTime: 100,
                nowHostTime: 200,
                maxReliableHostTimeAge: 1_000
            )
        )
        XCTAssertFalse(queue.enqueue(Data([5, 0]), forGeneration: token.generation, inputEpoch: token.inputEpoch))
        XCTAssertTrue(queue.drain(forGeneration: token.generation, inputEpoch: token.inputEpoch).isEmpty)
        XCTAssertNil(queue.rotateTokenForRebuild())
        XCTAssertNil(queue.setMuted(false, unmuteHostTime: 300))

        let secondFinish = queue.finishAndDrain()
        XCTAssertFalse(secondFinish.wasActive)
        XCTAssertTrue(secondFinish.chunks.isEmpty)

        // Finishing while muted returns empty chunks and revokes input.
        let token2 = queue.activateNewToken()
        _ = queue.enqueue(Data([9, 0]), forGeneration: token2.generation, inputEpoch: token2.inputEpoch)
        _ = queue.setMuted(true)
        let mutedFinish = queue.finishAndDrain()
        XCTAssertTrue(mutedFinish.wasActive)
        XCTAssertTrue(mutedFinish.chunks.isEmpty)
        XCTAssertFalse(queue.isMuted)
        XCTAssertFalse(queue.isGenerationActive(token2.generation))
    }

    func testBoundedCaptureQueueSeededMuteUnmuteRebuildFinishFuzzInvariants() {
        struct SplitMix64 {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
            mutating func nextInt(_ upperBound: Int) -> Int {
                Int(next() % UInt64(upperBound))
            }
        }

        struct InFlightTap {
            let generation: UInt64
            let inputEpoch: UInt64
            let sampleId: UInt32
            let wasForbidden: Bool
        }

        for seed: UInt64 in [0xA11C_E001, 0xBADC_0FFE, 0xDEAD_BEEF, 0x1357_2468] {
            var rng = SplitMix64(state: seed)
            let queue = BoundedCaptureQueue(maxBytes: 64, maxChunks: 8)
            let maxAge: UInt64 = 1_000

            var nowHostTime: UInt64 = 10_000
            var activeToken = queue.activateNewToken()
            var isActive = true
            var isMuted = false
            var hasActiveFence = false
            var hasUnmuteFloor = false
            var lastUnmuteHostTime: UInt64 = 0
            var nextSampleId: UInt32 = 1
            var inFlight: [InFlightTap] = []
            var forbiddenSampleIds = Set<UInt32>()
            var deliveredSampleIds = Set<UInt32>()

            func encodeSampleId(_ id: UInt32) -> Data {
                var le = id.littleEndian
                return Data(bytes: &le, count: MemoryLayout<UInt32>.size)
            }

            func decodeSampleId(_ data: Data) -> UInt32 {
                data.withUnsafeBytes { raw -> UInt32 in
                    let b0 = UInt32(raw[0])
                    let b1 = UInt32(raw[1]) << 8
                    let b2 = UInt32(raw[2]) << 16
                    let b3 = UInt32(raw[3]) << 24
                    return b0 | b1 | b2 | b3
                }
            }

            func verifyDelivered(_ chunks: [Data]) {
                for chunk in chunks {
                    XCTAssertEqual(chunk.count, 4)
                    let id = decodeSampleId(chunk)
                    XCTAssertFalse(
                        forbiddenSampleIds.contains(id),
                        "Seed \(seed): forbidden/muted/pre-unmute sample \(id) leaked!"
                    )
                    XCTAssertTrue(
                        deliveredSampleIds.insert(id).inserted,
                        "Seed \(seed): sample \(id) was replayed twice!"
                    )
                }
            }

            for _ in 0..<600 {
                nowHostTime += UInt64(1 + rng.nextInt(50))
                let action = rng.nextInt(100)

                switch action {
                case 0..<15: // Mute
                    if let updated = queue.setMuted(true) {
                        activeToken = updated
                    }
                    if isActive && !isMuted {
                        isMuted = true
                        hasActiveFence = false
                        hasUnmuteFloor = false
                        // Any still-in-flight conversions from before mute are now forbidden.
                        for i in 0..<inFlight.count {
                            forbiddenSampleIds.insert(inFlight[i].sampleId)
                        }
                    }
                    XCTAssertEqual(queue.isMuted, isActive ? isMuted : false)
                    XCTAssertEqual(queue.hasActiveUnmuteFence, isActive && !isMuted && hasActiveFence)

                case 15..<30: // Unmute
                    if let updated = queue.setMuted(false, unmuteHostTime: nowHostTime) {
                        activeToken = updated
                    }
                    if isActive && isMuted {
                        isMuted = false
                        lastUnmuteHostTime = nowHostTime
                        hasActiveFence = true
                        hasUnmuteFloor = true
                    }
                    XCTAssertEqual(queue.isMuted, isActive ? isMuted : false)
                    XCTAssertEqual(queue.hasActiveUnmuteFence, isActive && !isMuted && hasActiveFence)

                case 30..<55: // Begin tap capture (with mix of reliable spanning, reliable post-unmute, unreliable)
                    let sampleId = nextSampleId
                    nextSampleId &+= 1
                    let mode = rng.nextInt(5)
                    let startHostTime: UInt64?

                    switch mode {
                    case 0: // Reliable pre-unmute / spanning unmute (even out-of-order after fence lifted)
                        if hasUnmuteFloor {
                            let back = UInt64(rng.nextInt(40))
                            startHostTime = max(1, lastUnmuteHostTime > back ? lastUnmuteHostTime - back : 1)
                        } else {
                            startHostTime = max(1, nowHostTime - 10)
                        }
                    case 1: // Reliable strictly post-unmute
                        let start = max(lastUnmuteHostTime + 1, nowHostTime - UInt64(rng.nextInt(5)))
                        startHostTime = min(start, nowHostTime)
                    case 2: // Unreliable nil
                        startHostTime = nil
                    case 3: // Unreliable future
                        startHostTime = nowHostTime + 200
                    default: // Unreliable too-old
                        startHostTime = nowHostTime > (maxAge + 100) ? nowHostTime - maxAge - 100 : 0
                    }

                    let useStaleGen = rng.nextInt(10) == 0
                    let gen = useStaleGen ? activeToken.generation &- 1 : activeToken.generation

                    let expectedDrop: Bool
                    if !isActive || useStaleGen || isMuted {
                        expectedDrop = true
                    } else if hasUnmuteFloor {
                        let reliable: Bool
                        if let start = startHostTime,
                           lastUnmuteHostTime > 0,
                           nowHostTime >= lastUnmuteHostTime,
                           start > 0,
                           start <= nowHostTime,
                           (nowHostTime - start) <= maxAge
                        {
                            reliable = true
                        } else {
                            reliable = false
                        }

                        if reliable {
                            if let start = startHostTime, start > lastUnmuteHostTime {
                                hasActiveFence = false
                                expectedDrop = false
                            } else {
                                expectedDrop = true
                            }
                        } else if hasActiveFence {
                            hasActiveFence = false
                            expectedDrop = true
                        } else {
                            expectedDrop = false
                        }
                    } else {
                        expectedDrop = false
                    }

                    let epoch = queue.beginCapture(
                        forGeneration: gen,
                        bufferStartHostTime: startHostTime,
                        nowHostTime: nowHostTime,
                        maxReliableHostTimeAge: maxAge
                    )

                    if expectedDrop {
                        forbiddenSampleIds.insert(sampleId)
                        XCTAssertNil(epoch, "Seed \(seed): beginCapture accepted forbidden buffer (mode=\(mode))")
                    } else {
                        let acceptedEpoch = try! XCTUnwrap(epoch, "Seed \(seed): expected buffer to be accepted")
                        inFlight.append(
                            InFlightTap(
                                generation: gen,
                                inputEpoch: acceptedEpoch,
                                sampleId: sampleId,
                                wasForbidden: false
                            )
                        )
                    }
                    XCTAssertEqual(queue.hasActiveUnmuteFence, isActive && !isMuted && hasActiveFence)

                case 55..<75: // Complete a random in-flight conversion -> enqueue
                    if !inFlight.isEmpty {
                        let idx = rng.nextInt(inFlight.count)
                        let tap = inFlight.remove(at: idx)
                        let accepted = queue.enqueue(
                            encodeSampleId(tap.sampleId),
                            forGeneration: tap.generation,
                            inputEpoch: tap.inputEpoch
                        )
                        if forbiddenSampleIds.contains(tap.sampleId) {
                            XCTAssertFalse(accepted, "Seed \(seed): forbidden in-flight tap enqueued!")
                        }
                    }

                case 75..<85: // Drain active or stale epoch
                    let stale = rng.nextInt(5) == 0
                    let chunks = queue.drain(
                        forGeneration: stale ? activeToken.generation &- 1 : activeToken.generation,
                        inputEpoch: stale ? activeToken.inputEpoch &- 1 : activeToken.inputEpoch
                    )
                    verifyDelivered(chunks)

                case 85..<91: // Route rebuild
                    let wasMutedBeforeRebuild = isMuted
                    if let rotated = queue.rotateTokenForRebuild() {
                        XCTAssertTrue(isActive)
                        activeToken = rotated
                        XCTAssertEqual(queue.isMuted, wasMutedBeforeRebuild, "Seed \(seed): rebuild changed mute state")
                        XCTAssertEqual(queue.hasActiveUnmuteFence, !isMuted && hasActiveFence)
                    } else {
                        XCTAssertFalse(isActive)
                    }

                case 91..<96: // Finish and drain
                    let finished = queue.finishAndDrain()
                    XCTAssertEqual(finished.wasActive, isActive)
                    if isMuted || !isActive {
                        XCTAssertTrue(finished.chunks.isEmpty)
                    } else {
                        verifyDelivered(finished.chunks)
                    }
                    isActive = false
                    isMuted = false
                    hasActiveFence = false
                    hasUnmuteFloor = false
                    activeToken = BoundedCaptureQueue.CaptureToken(
                        generation: finished.generation,
                        inputEpoch: finished.inputEpoch
                    )

                default: // Restart new session
                    activeToken = queue.activateNewToken()
                    isActive = true
                    isMuted = false
                    hasActiveFence = false
                    hasUnmuteFloor = false
                    lastUnmuteHostTime = 0
                    XCTAssertFalse(queue.isMuted)
                    XCTAssertFalse(queue.hasActiveUnmuteFence)
                }

                // Queue capacity invariants always hold.
                XCTAssertLessThanOrEqual(queue.queuedBytes, queue.maxBytes)
                XCTAssertLessThanOrEqual(queue.queuedChunkCount, queue.maxChunks)
            }
        }
    }
}

private func encodeLittleEndianInt16(_ samples: [Int16]) -> Data {
    var data = Data(capacity: samples.count * 2)
    for sample in samples {
        var le = sample.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    return data
}

private func decodeLittleEndianInt16(_ data: Data) -> [Int16] {
    let count = data.count / 2
    var result: [Int16] = []
    result.reserveCapacity(count)
    data.withUnsafeBytes { raw in
        for i in 0..<count {
            let lo = UInt16(raw[i * 2])
            let hi = UInt16(raw[i * 2 + 1])
            result.append(Int16(bitPattern: lo | (hi << 8)))
        }
    }
    return result
}
