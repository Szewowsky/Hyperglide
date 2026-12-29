import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import GlideCore
import XCTest
@testable import Glide

final class AstraCaptureTests: XCTestCase {

    // MARK: - Synthetic buffer builders

    private func makePixelBuffer(
        width: Int,
        height: Int,
        topLeftColor: (r: UInt8, g: UInt8, b: UInt8) = (255, 0, 0),
        otherColor: (r: UInt8, g: UInt8, b: UInt8) = (0, 0, 255)
    ) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }

        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
        let halfW = width / 2
        let halfH = height / 2
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * rowBytes + x * 4
                let color = (x < halfW && y < halfH) ? topLeftColor : otherColor
                p[0] = color.b
                p[1] = color.g
                p[2] = color.r
                p[3] = 255
            }
        }
        return pixels
    }

    private func makeNonInterleavedFloat32StereoSampleBuffer(
        sampleRate: Double,
        frameCount: Int,
        leftAmplitude: Float,
        rightAmplitude: Float,
        frequency: Float = 440
    ) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        XCTAssertEqual(fmtStatus, noErr)
        let unwrappedFmt = try XCTUnwrap(formatDesc)

        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            let phase = 2 * Float.pi * frequency * Float(i) / Float(sampleRate)
            let wave = sin(phase)
            left[i] = leftAmplitude * wave
            right[i] = rightAmplitude * wave
        }

        let channelBytes = frameCount * MemoryLayout<Float>.size
        let totalBytes = channelBytes * 2
        let rawStorage = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: MemoryLayout<Float>.alignment)
        defer { rawStorage.deallocate() }
        _ = left.withUnsafeBytes { memcpy(rawStorage, $0.baseAddress!, channelBytes) }
        _ = right.withUnsafeBytes { memcpy(rawStorage.advanced(by: channelBytes), $0.baseAddress!, channelBytes) }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalBytes,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalBytes,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        XCTAssertEqual(blockStatus, kCMBlockBufferNoErr)
        let unwrappedBlock = try XCTUnwrap(blockBuffer)

        let replaceStatus = CMBlockBufferReplaceDataBytes(
            with: rawStorage,
            blockBuffer: unwrappedBlock,
            offsetIntoDestination: 0,
            dataLength: totalBytes
        )
        XCTAssertEqual(replaceStatus, kCMBlockBufferNoErr)

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: unwrappedBlock,
            formatDescription: unwrappedFmt,
            sampleCount: frameCount,
            presentationTimeStamp: CMTime(value: 0, timescale: CMTimeScale(sampleRate)),
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        XCTAssertEqual(sampleStatus, noErr)
        return try XCTUnwrap(sampleBuffer)
    }

    private func makeInterleavedInt16MonoSampleBuffer(
        sampleRate: Double,
        samples: [Int16]
    ) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        XCTAssertEqual(
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            ),
            noErr
        )
        let unwrappedFmt = try XCTUnwrap(formatDesc)

        if samples.isEmpty {
            var emptySampleBuffer: CMSampleBuffer?
            XCTAssertEqual(
                CMSampleBufferCreate(
                    allocator: kCFAllocatorDefault,
                    dataBuffer: nil,
                    dataReady: true,
                    makeDataReadyCallback: nil,
                    refcon: nil,
                    formatDescription: unwrappedFmt,
                    sampleCount: 0,
                    sampleTimingEntryCount: 0,
                    sampleTimingArray: nil,
                    sampleSizeEntryCount: 0,
                    sampleSizeArray: nil,
                    sampleBufferOut: &emptySampleBuffer
                ),
                noErr
            )
            return try XCTUnwrap(emptySampleBuffer)
        }

        let totalBytes = samples.count * MemoryLayout<Int16>.size
        var blockBuffer: CMBlockBuffer?
        XCTAssertEqual(
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: totalBytes,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: totalBytes,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &blockBuffer
            ),
            kCMBlockBufferNoErr
        )
        let unwrappedBlock = try XCTUnwrap(blockBuffer)

        if !samples.isEmpty {
            let leSamples = samples.map { $0.littleEndian }
            leSamples.withUnsafeBytes { bytes in
                XCTAssertEqual(
                    CMBlockBufferReplaceDataBytes(
                        with: bytes.baseAddress!,
                        blockBuffer: unwrappedBlock,
                        offsetIntoDestination: 0,
                        dataLength: bytes.count
                    ),
                    kCMBlockBufferNoErr
                )
            }
        }

        var sampleBuffer: CMSampleBuffer?
        XCTAssertEqual(
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: unwrappedBlock,
                formatDescription: unwrappedFmt,
                sampleCount: samples.count,
                presentationTimeStamp: CMTime(value: 0, timescale: CMTimeScale(sampleRate)),
                packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            ),
            noErr
        )
        return try XCTUnwrap(sampleBuffer)
    }

    private func decodeJPEGInfo(_ data: Data) throws -> (width: Int, height: Int, rep: NSBitmapImageRep) {
        let rep = try XCTUnwrap(NSBitmapImageRep(data: data))
        return (rep.pixelsWide, rep.pixelsHigh, rep)
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
        }
    }

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        data.subdata(in: offset..<(offset + 2)).withUnsafeBytes {
            UInt16(littleEndian: $0.loadUnaligned(as: UInt16.self))
        }
    }

    private func readPCM16Samples(fromWAV wav: Data) -> [Int16] {
        guard wav.count >= 44 else { return [] }
        let payload = wav.subdata(in: 44..<wav.count)
        let count = payload.count / 2
        return (0..<count).map { idx in
            let offset = idx * 2
            return payload.subdata(in: offset..<(offset + 2)).withUnsafeBytes {
                Int16(littleEndian: $0.loadUnaligned(as: Int16.self))
            }
        }
    }

    private func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (sum / Double(samples.count)).squareRoot()
    }

    // MARK: - Stage 1: Display selection & sizing

    func testDisplaySelectorPicksDisplayUnderCursorAndFallsBack() {
        let primary = AstraScreenDescriptor(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), backingScaleFactor: 2)
        let secondaryRight = AstraScreenDescriptor(displayID: 2, frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440), backingScaleFactor: 1)
        let secondaryAbove = AstraScreenDescriptor(displayID: 3, frame: CGRect(x: 0, y: 982, width: 1920, height: 1080), backingScaleFactor: 1)
        let screens = [primary, secondaryRight, secondaryAbove]

        XCTAssertEqual(
            AstraDisplaySelector.displayID(forMouseLocation: CGPoint(x: 200, y: 300), screens: screens, mainDisplayID: 1),
            1
        )
        XCTAssertEqual(
            AstraDisplaySelector.displayID(forMouseLocation: CGPoint(x: 2000, y: 500), screens: screens, mainDisplayID: 1),
            2
        )
        XCTAssertEqual(
            AstraDisplaySelector.displayID(forMouseLocation: CGPoint(x: 500, y: 1200), screens: screens, mainDisplayID: 1),
            3
        )
        // Edge-clamped cursor right on maxX/maxY of secondaryRight
        XCTAssertEqual(
            AstraDisplaySelector.displayID(forMouseLocation: CGPoint(x: 4072, y: 1440), screens: screens, mainDisplayID: 1),
            2
        )
        // Off-screen cursor falls back to mainDisplayID
        XCTAssertEqual(
            AstraDisplaySelector.displayID(forMouseLocation: CGPoint(x: -500, y: -500), screens: screens, mainDisplayID: 1),
            1
        )
    }

    func testFittedSizeDownscalesTo1280WithoutUpscaling() {
        let widescreen = AstraDisplaySelector.fittedSize(width: 2560, height: 1440, maxDimension: 1280)
        XCTAssertEqual(widescreen.width, 1280)
        XCTAssertEqual(widescreen.height, 720)

        let portrait = AstraDisplaySelector.fittedSize(width: 1080, height: 1920, maxDimension: 1280)
        XCTAssertEqual(portrait.width, 720)
        XCTAssertEqual(portrait.height, 1280)

        let smaller = AstraDisplaySelector.fittedSize(width: 800, height: 600, maxDimension: 1280)
        XCTAssertEqual(smaller.width, 800)
        XCTAssertEqual(smaller.height, 600)
    }

    // MARK: - Stage 2: Video encoding & collector

    func testFrameEncoderDownscalesLargePixelBufferAndPreservesOrientation() throws {
        let encoder = AstraFrameEncoder(maxDimension: 1280, quality: 0.75)
        let buffer = try makePixelBuffer(width: 2560, height: 1440)
        let jpeg = try XCTUnwrap(encoder.encodeJPEG(from: buffer))

        let decoded = try decodeJPEGInfo(jpeg)
        XCTAssertEqual(decoded.width, 1280)
        XCTAssertEqual(decoded.height, 720)

        // Top-left quadrant should be red, bottom-right quadrant should be blue.
        let tl = try XCTUnwrap(decoded.rep.colorAt(x: 100, y: 100)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(tl.redComponent, 0.75)
        XCTAssertLessThan(tl.blueComponent, 0.25)

        let br = try XCTUnwrap(decoded.rep.colorAt(x: 1000, y: 600)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(br.redComponent, 0.25)
        XCTAssertGreaterThan(br.blueComponent, 0.75)
    }

    func testFrameEncoderDoesNotUpscaleSmallPixelBuffer() throws {
        let encoder = AstraFrameEncoder(maxDimension: 1280)
        let buffer = try makePixelBuffer(width: 400, height: 300)
        let jpeg = try XCTUnwrap(encoder.encodeJPEG(from: buffer))
        let decoded = try decodeJPEGInfo(jpeg)
        XCTAssertEqual(decoded.width, 400)
        XCTAssertEqual(decoded.height, 300)
    }

    func testFrameCollectorThrottlesOrdersAndCapsMemory() {
        let collector = AstraFrameCollector(minFrameInterval: 0.5, jitterTolerance: 0.02, maxFrames: 4, maxTotalBytes: 12)

        XCTAssertTrue(collector.append(Data([1, 1, 1]), timestamp: 0.0))
        XCTAssertFalse(collector.append(Data([2, 2, 2]), timestamp: 0.25), "too soon for 2 fps")
        XCTAssertTrue(collector.append(Data([3, 3, 3]), timestamp: 0.50))
        XCTAssertFalse(collector.append(Data([4, 4, 4]), timestamp: 0.40), "out-of-order PTS ignored")
        XCTAssertTrue(collector.append(Data([5, 5, 5]), timestamp: 1.00))
        XCTAssertTrue(collector.append(Data([6, 6, 6]), timestamp: 1.50))
        // Both maxFrames (4) and maxTotalBytes (12) reached
        XCTAssertFalse(collector.append(Data([7, 7, 7]), timestamp: 2.00))

        let collected = collector.takeFrames()
        XCTAssertEqual(collected, [Data([1, 1, 1]), Data([3, 3, 3]), Data([5, 5, 5]), Data([6, 6, 6])])
        XCTAssertEqual(collector.totalBytes, 0)
    }

    // MARK: - Stage 3: Audio conversion & WAV encoding

    func testAudioConverterDownmixesBothStereoChannelsAndResamplesTo16kHzMono() throws {
        let leftOnly = try makeNonInterleavedFloat32StereoSampleBuffer(
            sampleRate: 48_000,
            frameCount: 4_800,
            leftAmplitude: 0.6,
            rightAmplitude: 0
        )
        let converterLeft = AstraAudioConverter(targetSampleRate: 16_000)
        var outLeft = converterLeft.convert(leftOnly)
        outLeft.append(contentsOf: converterLeft.flush())
        XCTAssertEqual(Double(outLeft.count), 1_600, accuracy: 80)
        XCTAssertGreaterThan(rms(outLeft), 1_500)

        let rightOnly = try makeNonInterleavedFloat32StereoSampleBuffer(
            sampleRate: 48_000,
            frameCount: 4_800,
            leftAmplitude: 0,
            rightAmplitude: 0.6
        )
        let converterRight = AstraAudioConverter(targetSampleRate: 16_000)
        var outRight = converterRight.convert(rightOnly)
        outRight.append(contentsOf: converterRight.flush())
        XCTAssertEqual(Double(outRight.count), 1_600, accuracy: 80)
        XCTAssertGreaterThan(rms(outRight), 1_500, "right channel must not be dropped during mono downmix")
    }

    func testAudioConverterHandles44100Int16MonoAndEmptyBufferSafely() throws {
        let inputSamples: [Int16] = (0..<4_410).map { i in
            Int16(12_000 * sin(2 * Double.pi * 440 * Double(i) / 44_100))
        }
        let sbuf = try makeInterleavedInt16MonoSampleBuffer(sampleRate: 44_100, samples: inputSamples)
        let converter = AstraAudioConverter(targetSampleRate: 16_000)
        var out = converter.convert(sbuf)
        out.append(contentsOf: converter.flush())
        XCTAssertEqual(Double(out.count), 1_600, accuracy: 80)
        XCTAssertGreaterThan(rms(out), 3_000)

        let emptyBuf = try makeInterleavedInt16MonoSampleBuffer(sampleRate: 16_000, samples: [])
        XCTAssertTrue(converter.convert(emptyBuf).isEmpty)
    }

    func testWAVEncoderHeaderAndEmptyHandling() {
        XCTAssertTrue(AstraWAVEncoder.encode(pcm16Mono: [], sampleRate: 16_000).isEmpty)

        let samples: [Int16] = [0, 1234, -5678, Int16.max, Int16.min]
        let wav = AstraWAVEncoder.encode(pcm16Mono: samples, sampleRate: 16_000)

        XCTAssertEqual(wav.count, 44 + samples.count * 2)
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(readUInt32LE(wav, offset: 4), UInt32(36 + samples.count * 2))
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
        XCTAssertEqual(readUInt32LE(wav, offset: 16), 16)
        XCTAssertEqual(readUInt16LE(wav, offset: 20), 1)       // PCM
        XCTAssertEqual(readUInt16LE(wav, offset: 22), 1)       // Mono
        XCTAssertEqual(readUInt32LE(wav, offset: 24), 16_000)  // SampleRate
        XCTAssertEqual(readUInt32LE(wav, offset: 28), 32_000)  // ByteRate
        XCTAssertEqual(readUInt16LE(wav, offset: 32), 2)       // BlockAlign
        XCTAssertEqual(readUInt16LE(wav, offset: 34), 16)      // BitsPerSample
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
        XCTAssertEqual(readUInt32LE(wav, offset: 40), UInt32(samples.count * 2))
        XCTAssertEqual(readPCM16Samples(fromWAV: wav), samples)
    }

    func testAudioCollectorHandlesSilenceAndCapsDuration() {
        let silentCollector = AstraAudioCollector(sampleRate: 16_000, maxDurationSeconds: 10)
        silentCollector.append([Int16](repeating: 0, count: 16_000))
        XCTAssertTrue(silentCollector.finalizeWAV().isEmpty, "pure digital silence produces empty audioWAV")

        let emptyCollector = AstraAudioCollector(sampleRate: 16_000, maxDurationSeconds: 10)
        XCTAssertTrue(emptyCollector.finalizeWAV().isEmpty)

        let cappedCollector = AstraAudioCollector(sampleRate: 16_000, maxDurationSeconds: 1.0)
        cappedCollector.append([Int16](repeating: 0, count: 8_000))
        cappedCollector.append([Int16](repeating: 1_000, count: 20_000))
        let wav = cappedCollector.finalizeWAV()
        let decoded = readPCM16Samples(fromWAV: wav)
        XCTAssertEqual(decoded.count, 16_000, "audio must be capped at maxDurationSeconds")
        XCTAssertEqual(decoded.first, 0)
        XCTAssertEqual(decoded.last, 1_000)
    }

    // MARK: - Stage 4: AstraCapture state machine & lifecycle (synthetic fake backend)

    @MainActor
    func testAstraCaptureNormalFlowReturnsOrderedJPEGsAndMonoPCM16WAV() async throws {
        let backend = FakeAstraCaptureBackend()
        let capture = AstraCapture(backend: backend)

        try await capture.start()
        let recorder = try XCTUnwrap(backend.lastRecorder)

        let frame1 = try makePixelBuffer(width: 2560, height: 1440, topLeftColor: (255, 0, 0), otherColor: (255, 0, 0))
        let frame2 = try makePixelBuffer(width: 2560, height: 1440, topLeftColor: (0, 255, 0), otherColor: (0, 255, 0))
        let audio = try makeNonInterleavedFloat32StereoSampleBuffer(
            sampleRate: 48_000,
            frameCount: 4_800,
            leftAmplitude: 0.4,
            rightAmplitude: 0.4
        )

        recorder.sampleQueue.sync {
            recorder.handleVideoPixelBuffer(frame1, timestamp: 0.0)
            recorder.handleVideoPixelBuffer(frame2, timestamp: 0.5)
            recorder.handleAudioSample(audio)
        }

        let result = try await capture.finish()
        XCTAssertEqual(backend.lastStream?.stopCallCount, 1)
        XCTAssertEqual(result.frames.count, 2)

        let info1 = try decodeJPEGInfo(result.frames[0])
        let info2 = try decodeJPEGInfo(result.frames[1])
        XCTAssertEqual(info1.width, 1280)
        XCTAssertEqual(info1.height, 720)
        let color1 = try XCTUnwrap(info1.rep.colorAt(x: 100, y: 100)?.usingColorSpace(.sRGB))
        let color2 = try XCTUnwrap(info2.rep.colorAt(x: 100, y: 100)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(color1.redComponent, 0.75)
        XCTAssertGreaterThan(color2.greenComponent, 0.75)

        XCTAssertEqual(readUInt16LE(result.audioWAV, offset: 22), 1)
        XCTAssertEqual(readUInt32LE(result.audioWAV, offset: 24), 16_000)
        XCTAssertEqual(readUInt16LE(result.audioWAV, offset: 34), 16)
        XCTAssertGreaterThan(rms(readPCM16Samples(fromWAV: result.audioWAV)), 1_000)

        do {
            _ = try await capture.finish()
            XCTFail("Expected second finish() to throw .notStarted")
        } catch let error as AstraCaptureError {
            XCTAssertEqual(error, .notStarted)
        }
    }

    @MainActor
    func testAstraCaptureScreenWithoutAudioAndPureSilenceReturnEmptyWAV() async throws {
        let backend = FakeAstraCaptureBackend()
        let capture = AstraCapture(backend: backend)

        // Case 1: no audio buffers emitted at all
        try await capture.start()
        let frame = try makePixelBuffer(width: 800, height: 600)
        backend.lastRecorder?.sampleQueue.sync {
            backend.lastRecorder?.handleVideoPixelBuffer(frame, timestamp: 0.0)
        }
        let noAudioResult = try await capture.finish()
        XCTAssertEqual(noAudioResult.frames.count, 1)
        XCTAssertTrue(noAudioResult.audioWAV.isEmpty)

        // Case 2: silent audio buffers emitted
        try await capture.start()
        let silentAudio = try makeNonInterleavedFloat32StereoSampleBuffer(
            sampleRate: 48_000,
            frameCount: 4_800,
            leftAmplitude: 0,
            rightAmplitude: 0
        )
        backend.lastRecorder?.sampleQueue.sync {
            backend.lastRecorder?.handleVideoPixelBuffer(frame, timestamp: 0.0)
            backend.lastRecorder?.handleAudioSample(silentAudio)
        }
        let silenceResult = try await capture.finish()
        XCTAssertEqual(silenceResult.frames.count, 1)
        XCTAssertTrue(silenceResult.audioWAV.isEmpty)
    }

    @MainActor
    func testAstraCaptureCancelDuringCreateStreamPreventsStartCapture() async throws {
        let backend = FakeAstraCaptureBackend()
        backend.suspendCreateStream = true
        let capture = AstraCapture(backend: backend)

        let startTask = Task {
            try await capture.start()
        }
        await backend.waitUntilCreateStreamEntered()
        capture.cancel()
        backend.resumeCreateStream()

        do {
            try await startTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertEqual(backend.lastStream?.startCallCount ?? 0, 0)
        }
    }

    @MainActor
    func testAstraCaptureCancelDuringStreamStartCaptureStopsStreamImmediately() async throws {
        let backend = FakeAstraCaptureBackend()
        backend.suspendStartCapture = true
        let capture = AstraCapture(backend: backend)

        let startTask = Task {
            try await capture.start()
        }
        await backend.waitUntilStartCaptureEntered()
        capture.cancel()
        backend.resumeStartCapture()

        do {
            try await startTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertEqual(backend.lastStream?.stopCallCount, 1)
        }

        // Subsequent start() works cleanly.
        backend.suspendStartCapture = false
        try await capture.start()
        capture.cancel()
    }

    @MainActor
    func testAstraCaptureHardLimitStopsStreamAutomaticallyEvenIfShortcutLost() async throws {
        let backend = FakeAstraCaptureBackend()
        let capture = AstraCapture(backend: backend, maxDuration: .milliseconds(80))

        try await capture.start()
        let recorder = try XCTUnwrap(backend.lastRecorder)
        let frame1 = try makePixelBuffer(width: 640, height: 480, topLeftColor: (255, 0, 0), otherColor: (255, 0, 0))
        recorder.sampleQueue.sync {
            recorder.handleVideoPixelBuffer(frame1, timestamp: 0.0)
        }

        // Wait for the automatic stop without calling finish().
        let stream = try XCTUnwrap(backend.lastStream)
        try await waitUntil("automatic stop at the hard limit") { stream.stopCallCount > 0 }
        XCTAssertEqual(backend.lastStream?.stopCallCount, 1, "stream must auto-stop at limit")

        // Frames arriving after the limit must be ignored.
        let frameAfterLimit = try makePixelBuffer(width: 640, height: 480, topLeftColor: (0, 0, 255), otherColor: (0, 0, 255))
        recorder.sampleQueue.sync {
            recorder.handleVideoPixelBuffer(frameAfterLimit, timestamp: 1.0)
        }

        let result = try await capture.finish()
        XCTAssertEqual(result.frames.count, 1)
        XCTAssertEqual(backend.lastStream?.stopCallCount, 1, "already stopped at limit, not stopped twice")
    }

    @MainActor
    func testAstraCapturePermissionDeniedAndStreamErrors() async throws {
        let backend = FakeAstraCaptureBackend()
        backend.permissionGranted = false
        let capture = AstraCapture(backend: backend)

        do {
            try await capture.start()
            XCTFail("Expected screenRecordingPermissionDenied")
        } catch let error as AstraCaptureError {
            XCTAssertEqual(error, .screenRecordingPermissionDenied)
        }

        // Grant permission and simulate unexpected stream stop with error mid-capture.
        backend.permissionGranted = true
        try await capture.start()

        do {
            try await capture.start()
            XCTFail("Expected alreadyCapturing")
        } catch let error as AstraCaptureError {
            XCTAssertEqual(error, .alreadyCapturing)
        }

        backend.triggerUnexpectedError(NSError(domain: "TestSCStream", code: -3801, userInfo: [NSLocalizedDescriptionKey: "Display disconnected"]))
        // Let the MainActor Task from onUnexpectedError run.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        do {
            _ = try await capture.finish()
            XCTFail("Expected captureFailed")
        } catch let error as AstraCaptureError {
            XCTAssertEqual(error, .captureFailed("Display disconnected"))
        }
    }

    @MainActor
    func testAstraCaptureFinishWhileStartingAbortsStartupAndCancelDuringFinishCancels() async throws {
        let backend = FakeAstraCaptureBackend()
        backend.suspendCreateStream = true
        let capture = AstraCapture(backend: backend)

        let startTask = Task {
            try await capture.start()
        }
        await backend.waitUntilCreateStreamEntered()

        do {
            _ = try await capture.finish()
            XCTFail("Expected .notStarted when finish() interrupts start()")
        } catch let error as AstraCaptureError {
            XCTAssertEqual(error, .notStarted)
        }
        backend.resumeCreateStream()
        do {
            try await startTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        // Now test cancel() while finish() is awaiting stopCapture().
        backend.suspendCreateStream = false
        backend.suspendStopCapture = true
        try await capture.start()

        let finishTask = Task {
            try await capture.finish()
        }
        await backend.waitUntilStopCaptureEntered()
        capture.cancel()
        backend.resumeStopCapture()

        do {
            _ = try await finishTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}
    }

    @MainActor
    func testAstraCaptureOverlapDuringStartCaptureIsolatesRecordersAndPreservesSessionB() async throws {
        let backend = FakeAstraCaptureBackend()
        backend.suspendStartCapture = true
        let capture = AstraCapture(backend: backend)

        // Session A hangs in stream.startCapture().
        let startTaskA = Task {
            try await capture.start()
        }
        await backend.waitUntilStartCaptureEntered()
        let recorderA = try XCTUnwrap(backend.recorders.first)
        let streamA = try XCTUnwrap(backend.streams.first)

        // Cancel A while streamA.startCapture() is still suspended, then start Session B immediately.
        capture.cancel()
        backend.suspendStartCapture = false
        try await capture.start()

        XCTAssertEqual(backend.recorders.count, 2)
        let recorderB = backend.recorders[1]
        let streamB = backend.streams[1]
        XCTAssertFalse(recorderA === recorderB, "each capture session must own an isolated recorder")

        let greenFrame1 = try makePixelBuffer(width: 640, height: 480, topLeftColor: (0, 255, 0), otherColor: (0, 255, 0))
        let greenFrame2 = try makePixelBuffer(width: 640, height: 480, topLeftColor: (0, 255, 0), otherColor: (0, 255, 0))
        let redFrameA = try makePixelBuffer(width: 640, height: 480, topLeftColor: (255, 0, 0), otherColor: (255, 0, 0))
        let audioA = try makeNonInterleavedFloat32StereoSampleBuffer(
            sampleRate: 48_000,
            frameCount: 4_800,
            leftAmplitude: 0.7,
            rightAmplitude: 0.7
        )

        recorderB.sampleQueue.sync {
            recorderB.handleVideoPixelBuffer(greenFrame1, timestamp: 0.0)
        }

        // Late sample from A arrives and A resumes -> must neither mix into B nor discard B.
        recorderA.sampleQueue.sync {
            recorderA.handleVideoPixelBuffer(redFrameA, timestamp: 0.0)
            recorderA.handleAudioSample(audioA)
        }
        backend.resumeStartCapture()

        do {
            try await startTaskA.value
            XCTFail("Expected CancellationError for superseded session A")
        } catch is CancellationError {}
        XCTAssertEqual(streamA.stopCallCount, 1)

        // Session B continues accepting frames and finishes with only B's data.
        recorderB.sampleQueue.sync {
            recorderB.handleVideoPixelBuffer(greenFrame2, timestamp: 0.5)
        }

        let resultB = try await capture.finish()
        XCTAssertEqual(streamB.stopCallCount, 1)
        XCTAssertEqual(resultB.frames.count, 2)
        XCTAssertTrue(resultB.audioWAV.isEmpty, "audio from cancelled session A must not leak into B")

        for frameData in resultB.frames {
            let info = try decodeJPEGInfo(frameData)
            let color = try XCTUnwrap(info.rep.colorAt(x: 100, y: 100)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(color.greenComponent, 0.75)
            XCTAssertLessThan(color.redComponent, 0.25)
        }
    }

    @MainActor
    func testAstraCaptureOverlapDuringCompleteFinishIsolatesRecordersAndPreservesSessionB() async throws {
        let backend = FakeAstraCaptureBackend()
        let capture = AstraCapture(backend: backend)

        try await capture.start()
        let recorderA = try XCTUnwrap(backend.recorders.first)
        let redFrameA = try makePixelBuffer(width: 640, height: 480, topLeftColor: (255, 0, 0), otherColor: (255, 0, 0))
        recorderA.sampleQueue.sync {
            recorderA.handleVideoPixelBuffer(redFrameA, timestamp: 0.0)
        }

        backend.suspendStopCapture = true
        let finishTaskA = Task {
            try await capture.finish()
        }
        await backend.waitUntilStopCaptureEntered()

        // Cancel A mid-finish and immediately start B (which awaits A's stopCapture).
        capture.cancel()
        backend.suspendStopCapture = false
        let startTaskB = Task {
            try await capture.start()
        }
        await Task.yield()

        backend.resumeStopCapture()

        do {
            _ = try await finishTaskA.value
            XCTFail("Expected CancellationError for cancelled finish A")
        } catch is CancellationError {}

        try await startTaskB.value
        XCTAssertEqual(backend.recorders.count, 2)
        let recorderB = backend.recorders[1]
        XCTAssertFalse(recorderA === recorderB)

        let greenFrameB = try makePixelBuffer(width: 640, height: 480, topLeftColor: (0, 255, 0), otherColor: (0, 255, 0))
        recorderB.sampleQueue.sync {
            recorderB.handleVideoPixelBuffer(greenFrameB, timestamp: 0.0)
        }

        let resultB = try await capture.finish()
        XCTAssertEqual(resultB.frames.count, 1)
        let firstFrame = try XCTUnwrap(resultB.frames.first)
        let info = try decodeJPEGInfo(firstFrame)
        let color = try XCTUnwrap(info.rep.colorAt(x: 100, y: 100)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(color.greenComponent, 0.75)
        XCTAssertLessThan(color.redComponent, 0.25)
    }

    @MainActor
    func testAstraCaptureOverlapDuringDrainAndFinalizeIsolatesRecordersAndPreservesSessionB() async throws {
        let backend = FakeAstraCaptureBackend()
        let capture = AstraCapture(backend: backend)

        try await capture.start()
        let recorderA = try XCTUnwrap(backend.recorders.first)
        let redFrameA = try makePixelBuffer(width: 640, height: 480, topLeftColor: (255, 0, 0), otherColor: (255, 0, 0))
        recorderA.sampleQueue.sync {
            recorderA.handleVideoPixelBuffer(redFrameA, timestamp: 0.0)
        }

        // Hold recorderA.sampleQueue so drainAndFinalize() suspends after stopCapture() completes.
        let releaseGate = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            recorderA.sampleQueue.async {
                continuation.resume()
                releaseGate.wait()
            }
        }

        let finishTaskA = Task {
            try await capture.finish()
        }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))

        // Cancel A while drainAndFinalize() is awaiting recorderA.sampleQueue, then start Session B.
        capture.cancel()
        try await capture.start()
        XCTAssertEqual(backend.recorders.count, 2)
        let recorderB = backend.recorders[1]
        XCTAssertFalse(recorderA === recorderB)

        let greenFrameB = try makePixelBuffer(width: 640, height: 480, topLeftColor: (0, 255, 0), otherColor: (0, 255, 0))
        recorderB.sampleQueue.sync {
            recorderB.handleVideoPixelBuffer(greenFrameB, timestamp: 0.0)
        }

        // Let A's drainAndFinalize() finish now.
        releaseGate.signal()

        do {
            _ = try await finishTaskA.value
            XCTFail("Expected CancellationError for cancelled finish A")
        } catch is CancellationError {}

        let resultB = try await capture.finish()
        XCTAssertEqual(resultB.frames.count, 1)
        let firstFrame = try XCTUnwrap(resultB.frames.first)
        let info = try decodeJPEGInfo(firstFrame)
        let color = try XCTUnwrap(info.rep.colorAt(x: 100, y: 100)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(color.greenComponent, 0.75)
        XCTAssertLessThan(color.redComponent, 0.25)
    }

    @MainActor
    func testAstraCaptureReleaseViaFinishDuringStartCaptureDoesNotStickOrBreakSessionB() async throws {
        let backend = FakeAstraCaptureBackend()
        backend.suspendStartCapture = true
        let capture = AstraCapture(backend: backend)

        let startTaskA = Task {
            try await capture.start()
        }
        await backend.waitUntilStartCaptureEntered()
        let streamA = try XCTUnwrap(backend.streams.first)

        // Release while still starting aborts A without leaving .starting.
        do {
            _ = try await capture.finish()
            XCTFail("Expected .notStarted when finish() interrupts startCapture()")
        } catch let error as AstraCaptureError {
            XCTAssertEqual(error, .notStarted)
        }

        // Immediately start B before A's stream.startCapture() resumes.
        backend.suspendStartCapture = false
        try await capture.start()
        let recorderB = try XCTUnwrap(backend.lastRecorder)
        let greenFrameB = try makePixelBuffer(width: 640, height: 480, topLeftColor: (0, 255, 0), otherColor: (0, 255, 0))
        recorderB.sampleQueue.sync {
            recorderB.handleVideoPixelBuffer(greenFrameB, timestamp: 0.0)
        }

        backend.resumeStartCapture()
        do {
            try await startTaskA.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(streamA.stopCallCount, 1)

        let resultB = try await capture.finish()
        XCTAssertEqual(resultB.frames.count, 1)
    }

    @MainActor
    func testAstraCaptureStartCancelledViaTaskCancelDoesNotLeaveStartingState() async throws {
        // 1. Cancelled while awaiting pendingStreamStopTask
        do {
            let backend = FakeAstraCaptureBackend()
            let capture = AstraCapture(backend: backend)
            try await capture.start()
            backend.suspendStopCapture = true
            capture.cancel()
            await backend.waitUntilStopCaptureEntered()

            let startTaskB = Task {
                try await capture.start()
            }
            await Task.yield()
            startTaskB.cancel()

            backend.suspendStopCapture = false
            backend.resumeStopCapture()

            do {
                try await startTaskB.value
                XCTFail("Expected CancellationError")
            } catch is CancellationError {}

            // Must not be stuck in .starting (.alreadyCapturing)
            try await capture.start()
            _ = try await capture.finish()
        }

        // 2. Cancelled while awaiting createStream (normal return and error throw)
        for shouldThrow in [false, true] {
            let backend = FakeAstraCaptureBackend()
            backend.suspendCreateStream = true
            if shouldThrow {
                backend.createStreamError = AstraCaptureError.noDisplayAvailable
            }
            let capture = AstraCapture(backend: backend)

            let startTask = Task {
                try await capture.start()
            }
            await backend.waitUntilCreateStreamEntered()
            startTask.cancel()
            backend.resumeCreateStream()

            do {
                try await startTask.value
                XCTFail("Expected CancellationError")
            } catch is CancellationError {}

            backend.suspendCreateStream = false
            backend.createStreamError = nil
            try await capture.start()
            _ = try await capture.finish()
        }

        // 3. Cancelled while awaiting stream.startCapture() (normal return and error throw)
        for shouldThrow in [false, true] {
            let backend = FakeAstraCaptureBackend()
            backend.suspendStartCapture = true
            if shouldThrow {
                backend.startCaptureError = AstraCaptureError.captureFailed("boom")
            }
            let capture = AstraCapture(backend: backend)

            let startTask = Task {
                try await capture.start()
            }
            await backend.waitUntilStartCaptureEntered()
            startTask.cancel()
            backend.resumeStartCapture()

            do {
                try await startTask.value
                XCTFail("Expected CancellationError")
            } catch is CancellationError {}

            if !shouldThrow {
                XCTAssertEqual(backend.lastStream?.stopCallCount, 1)
            }

            backend.suspendStartCapture = false
            backend.startCaptureError = nil
            try await capture.start()
            _ = try await capture.finish()
        }
    }

    @MainActor
    func testAstraCaptureAlreadyCancelledTaskOnEntryDoesNotStartOrFinish() async throws {
        let backend = FakeAstraCaptureBackend()
        let capture = AstraCapture(backend: backend)

        // Pre-cancelled start task (e.g. controller cancelled task before MainActor ran it)
        let cancelledStart = Task { @MainActor in
            try await capture.start()
        }
        cancelledStart.cancel()

        do {
            try await cancelledStart.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        XCTAssertEqual(backend.permissionCheckCount, 0)
        XCTAssertEqual(backend.createStreamCallCount, 0)
        XCTAssertTrue(backend.streams.isEmpty)

        // Capture remains idle and can start normally afterwards
        try await capture.start()
        let recorder = try XCTUnwrap(backend.lastRecorder)
        let frame = try makePixelBuffer(width: 640, height: 480)
        recorder.sampleQueue.sync {
            recorder.handleVideoPixelBuffer(frame, timestamp: 0.0)
        }

        // Pre-cancelled finish task
        let cancelledFinish = Task { @MainActor in
            try await capture.finish()
        }
        cancelledFinish.cancel()

        do {
            _ = try await cancelledFinish.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        XCTAssertEqual(backend.lastStream?.stopCallCount, 0, "pre-cancelled finish must not stop stream")

        // Real finish still succeeds and returns the captured frame
        let result = try await capture.finish()
        XCTAssertEqual(result.frames.count, 1)
        XCTAssertEqual(backend.lastStream?.stopCallCount, 1)
    }
}

// MARK: - Fake backend for deterministic unit tests

@MainActor
private func waitUntil(_ label: String, timeout: Duration = .seconds(20), condition: @escaping @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline {
            XCTFail("Timed out waiting for: \(label)")
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
private final class FakeAstraCaptureBackend: AstraCaptureBackend {
    var permissionGranted = true
    var suspendCreateStream = false
    var suspendStartCapture = false
    var suspendStopCapture = false
    var createStreamError: Error?
    var startCaptureError: Error?

    private(set) var permissionCheckCount = 0
    private(set) var createStreamCallCount = 0
    private(set) var recorders: [AstraCaptureRecorder] = []
    private(set) var streams: [FakeAstraCaptureStream] = []
    var lastRecorder: AstraCaptureRecorder? { recorders.last }
    var lastStream: FakeAstraCaptureStream? { streams.last }
    private var onErrorHandler: (@Sendable (Error) -> Void)?

    private var createEnteredContinuation: CheckedContinuation<Void, Never>?
    private var createEntered = false
    private var createResumeContinuation: CheckedContinuation<Void, Never>?

    private var startEnteredContinuation: CheckedContinuation<Void, Never>?
    private var startEntered = false
    private var startResumeContinuation: CheckedContinuation<Void, Never>?

    private var stopEnteredContinuation: CheckedContinuation<Void, Never>?
    private var stopEntered = false
    private var stopResumeContinuation: CheckedContinuation<Void, Never>?

    func hasScreenRecordingPermission() -> Bool {
        permissionCheckCount += 1
        return permissionGranted
    }

    func createStream(
        recorder: AstraCaptureRecorder,
        maxDimension: Int,
        frameInterval: TimeInterval,
        scope: PictureScope,
        capturesAudio: Bool,
        onUnexpectedError: @escaping @Sendable (Error) -> Void
    ) async throws -> any AstraCaptureStream {
        createStreamCallCount += 1
        recorders.append(recorder)
        onErrorHandler = onUnexpectedError

        if suspendCreateStream {
            createEntered = true
            createEnteredContinuation?.resume()
            createEnteredContinuation = nil
            await withCheckedContinuation { continuation in
                createResumeContinuation = continuation
            }
        }

        if let error = createStreamError {
            throw error
        }

        let stream = FakeAstraCaptureStream(backend: self)
        streams.append(stream)
        return stream
    }

    func waitUntilCreateStreamEntered() async {
        if createEntered { return }
        await withCheckedContinuation { continuation in
            createEnteredContinuation = continuation
        }
    }

    func resumeCreateStream() {
        createEntered = false
        createResumeContinuation?.resume()
        createResumeContinuation = nil
    }

    func waitUntilStartCaptureEntered() async {
        if startEntered { return }
        await withCheckedContinuation { continuation in
            startEnteredContinuation = continuation
        }
    }

    func resumeStartCapture() {
        startEntered = false
        startResumeContinuation?.resume()
        startResumeContinuation = nil
    }

    func handleStartCapture() async throws {
        if suspendStartCapture {
            startEntered = true
            startEnteredContinuation?.resume()
            startEnteredContinuation = nil
            await withCheckedContinuation { continuation in
                startResumeContinuation = continuation
            }
        }
        if let error = startCaptureError {
            throw error
        }
    }

    func waitUntilStopCaptureEntered() async {
        if stopEntered { return }
        await withCheckedContinuation { continuation in
            stopEnteredContinuation = continuation
        }
    }

    func resumeStopCapture() {
        stopEntered = false
        stopResumeContinuation?.resume()
        stopResumeContinuation = nil
    }

    func handleStopCapture() async {
        if suspendStopCapture {
            stopEntered = true
            stopEnteredContinuation?.resume()
            stopEnteredContinuation = nil
            await withCheckedContinuation { continuation in
                stopResumeContinuation = continuation
            }
        }
    }

    func triggerUnexpectedError(_ error: Error) {
        onErrorHandler?(error)
    }
}

private final class FakeAstraCaptureStream: AstraCaptureStream, @unchecked Sendable {
    private let lock = NSLock()
    private weak var backend: FakeAstraCaptureBackend?
    private(set) var startCallCount = 0
    private var stopCalls = 0
    var stopCallCount: Int { lock.withLock { stopCalls } }

    init(backend: FakeAstraCaptureBackend) {
        self.backend = backend
    }

    func startCapture() async throws {
        lock.withLock { startCallCount += 1 }
        try await backend?.handleStartCapture()
    }

    func stopCapture() async throws {
        lock.withLock { stopCalls += 1 }
        await backend?.handleStopCapture()
    }
}
