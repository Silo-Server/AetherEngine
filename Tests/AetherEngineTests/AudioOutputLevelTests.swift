import AVFoundation
import CoreMedia
import Testing
@testable import AetherEngine

struct AudioOutputLevelTests {
    private func buffer(_ samples: [Float]) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &format)
        let size = samples.count * 4
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let data = try #require(block)
        _ = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: data, offsetIntoDestination: 0, dataLength: size) }
        var out: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: data, formatDescription: try #require(format),
                                                             sampleCount: samples.count, presentationTimeStamp: .zero,
                                                             packetDescriptions: nil, sampleBufferOut: &out)
        return try #require(out)
    }

    @Test("The level is the loudest sample since it was last read, and silence is not the same as nothing")
    func loudestSinceLastRead() throws {
        let output = AudioOutput(outputLatency: { 0 })
        #expect(output.takePeak() == nil)
        output.enqueue(sampleBuffer: try buffer([0.1, -0.5, 0.2]))
        output.enqueue(sampleBuffer: try buffer([0.25]))
        #expect(output.takePeak() == 0.5)
        #expect(output.takePeak() == nil)
        output.enqueue(sampleBuffer: try buffer([0, 0]))
        #expect(output.takePeak() == 0)
        output.stop()
    }
}
