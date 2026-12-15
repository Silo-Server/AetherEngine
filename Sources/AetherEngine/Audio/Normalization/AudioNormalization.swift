import Foundation
import Accelerate
import AVFoundation
import CoreAudio
import MediaToolbox
import os

// MARK: - NormalizationGainProcessor

/// Fixed loudness gain + 5 ms lookahead peak limiter on Float32 PCM (Sodalite#242).
/// Uses a `vDSP_maxmgv`/`vDSP_vsmul` fast path when the limiter is idle and peaks stay under ceiling.
final class NormalizationGainProcessor: @unchecked Sendable {
    static let gainRange: ClosedRange<Double> = -30 ... 18
    static let ceilingDBFS: Double = -1, lookaheadMilliseconds: Double = 5, releaseMilliseconds: Double = 50
    static let limitingThreshold: Float = 0.99885

    struct Statistics: Sendable, Equatable {
        var maxReductionDB: Double = 0, limitedFrames: Int = 0, frames: Int = 0
        var limitingShare: Double { frames > 0 ? Double(limitedFrames) / Double(frames) : 0 }
        func merged(with o: Statistics) -> Statistics {
            Statistics(maxReductionDB: max(maxReductionDB, o.maxReductionDB), limitedFrames: limitedFrames + o.limitedFrames, frames: frames + o.frames)
        }
    }

    static func clampedGainDB(_ db: Double) -> Double { db.isFinite ? min(max(db, gainRange.lowerBound), gainRange.upperBound) : 0 }

    let sampleRate: Double, channels: Int, lookaheadFrames: Int
    private let window: Int, ceiling: Float, releaseCoefficient: Float
    private let pendingGain: OSAllocatedUnfairLock<Float>, stats = OSAllocatedUnfairLock(initialState: Statistics())
    private var linearGain: Float, delay: [Float], delayScratch: [Float], delayIndex = 0
    private var minValues: [Float], minStamps: [Int], minHead = 0, minCount = 0
    private var boxValues: [Float], boxIndex = 0, boxSum: Double, boxNonUnityCount = 0, envelope: Float = 1, frameStamp = 0

    init(gainDB: Double, sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 48_000; self.channels = max(1, channels)
        lookaheadFrames = max(1, Int((self.sampleRate * Self.lookaheadMilliseconds / 1000).rounded()))
        window = lookaheadFrames + 1; ceiling = Float(pow(10, Self.ceilingDBFS / 20))
        releaseCoefficient = Float(1 - exp(-1 / (self.sampleRate * Self.releaseMilliseconds / 1000)))
        let gain = Float(pow(10, Self.clampedGainDB(gainDB) / 20))
        linearGain = gain; pendingGain = OSAllocatedUnfairLock(initialState: gain)
        delay = [Float](repeating: 0, count: lookaheadFrames * self.channels)
        delayScratch = [Float](repeating: 0, count: lookaheadFrames * self.channels)
        minValues = [Float](repeating: 1, count: window); minStamps = [Int](repeating: 0, count: window)
        boxValues = [Float](repeating: 1, count: window); boxSum = Double(window)
    }

    func setGainDB(_ db: Double) { let g = Float(pow(10, Self.clampedGainDB(db) / 20)); pendingGain.withLock { $0 = g } }
    var gainDB: Double { Double(20 * log10(pendingGain.withLock { $0 })) }
    var statistics: Statistics { stats.withLock { $0 } }
    private var limiterIdle: Bool { envelope == 1 && boxNonUnityCount == 0 && (minCount == 0 || minValues[minHead] >= 1) }

    func process(interleaved samples: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let target = pendingGain.withLockIfAvailable { $0 } ?? linearGain, start = linearGain, ch = channels
        if start == target, limiterIdle {
            let total = frames * ch; var peak: Float = 0
            vDSP_maxmgv(samples, 1, &peak, vDSP_Length(total))
            if peak * start <= ceiling {
                var g = start; vDSP_vsmul(samples, 1, &g, samples, 1, vDSP_Length(total))
                shiftDelayInterleaved(samples: samples, frames: frames)
                frameStamp += frames; minHead = 0; minCount = 0
                recordStats(frames: frames, limited: 0, maxReduction: 1); return
            }
        }
        let step = (target - start) / Float(frames), lookahead = lookaheadFrames
        var maxReduction: Float = 1, limited = 0
        for frame in 0..<frames {
            let gain = start + step * Float(frame + 1), row = samples.advanced(by: frame * ch)
            var peak: Float = 0
            for c in 0..<ch { let v = abs(row[c] * gain); if v > peak { peak = v } }
            let env = stepLimiter(peak: peak, maxReduction: &maxReduction, limited: &limited), base = delayIndex * ch
            for c in 0..<ch { let inc = row[c] * gain; row[c] = delay[base + c] * env; delay[base + c] = inc }
            delayIndex += 1; if delayIndex == lookahead { delayIndex = 0 }; frameStamp += 1
        }
        linearGain = target; recordStats(frames: frames, limited: limited, maxReduction: maxReduction)
    }

    func process(planes: [UnsafeMutablePointer<Float>], frames: Int) { planes.withUnsafeBufferPointer { process(planes: $0, frames: frames) } }

    func process(planes: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frames: Int) {
        guard frames > 0, planes.count == channels else { return }
        let target = pendingGain.withLockIfAvailable { $0 } ?? linearGain, start = linearGain, ch = channels, lookahead = lookaheadFrames
        if start == target, limiterIdle {
            var peak: Float = 0
            for c in 0..<ch { var p: Float = 0; vDSP_maxmgv(planes[c], 1, &p, vDSP_Length(frames)); if p > peak { peak = p } }
            if peak * start <= ceiling {
                var g = start
                for c in 0..<ch { vDSP_vsmul(planes[c], 1, &g, planes[c], 1, vDSP_Length(frames)) }
                for frame in 0..<frames {
                    let base = delayIndex * ch
                    for c in 0..<ch { let inc = planes[c][frame]; planes[c][frame] = delay[base + c]; delay[base + c] = inc }
                    delayIndex += 1; if delayIndex == lookahead { delayIndex = 0 }
                }
                frameStamp += frames; minHead = 0; minCount = 0
                recordStats(frames: frames, limited: 0, maxReduction: 1); return
            }
        }
        let step = (target - start) / Float(frames)
        var maxReduction: Float = 1, limited = 0
        for frame in 0..<frames {
            let gain = start + step * Float(frame + 1); var peak: Float = 0
            for c in 0..<ch { let v = abs(planes[c][frame] * gain); if v > peak { peak = v } }
            let env = stepLimiter(peak: peak, maxReduction: &maxReduction, limited: &limited), base = delayIndex * ch
            for c in 0..<ch { let inc = planes[c][frame] * gain; planes[c][frame] = delay[base + c] * env; delay[base + c] = inc }
            delayIndex += 1; if delayIndex == lookahead { delayIndex = 0 }; frameStamp += 1
        }
        linearGain = target; recordStats(frames: frames, limited: limited, maxReduction: maxReduction)
    }

    private func shiftDelayInterleaved(samples: UnsafeMutablePointer<Float>, frames: Int) {
        let ch = channels, delayLen = lookaheadFrames * ch, total = frames * ch, pos = delayIndex * ch, fb = MemoryLayout<Float>.stride
        if total >= delayLen {
            let tail = total - delayLen
            delayScratch.withUnsafeMutableBufferPointer { _ = memcpy($0.baseAddress!, samples.advanced(by: tail), delayLen * fb) }
            if tail > 0 { memmove(samples.advanced(by: delayLen), samples, tail * fb) }
            delay.withUnsafeBufferPointer { old in
                let first = delayLen - pos
                memcpy(samples, old.baseAddress!.advanced(by: pos), first * fb)
                if pos > 0 { memcpy(samples.advanced(by: first), old.baseAddress!, pos * fb) }
            }
            swap(&delay, &delayScratch); delayIndex = 0
        } else {
            let first = min(total, delayLen - pos), second = total - first
            delayScratch.withUnsafeMutableBufferPointer { sc in
                delay.withUnsafeMutableBufferPointer { ring in
                    memcpy(sc.baseAddress!, ring.baseAddress!.advanced(by: pos), first * fb)
                    if second > 0 { memcpy(sc.baseAddress!.advanced(by: first), ring.baseAddress!, second * fb) }
                    memcpy(ring.baseAddress!.advanced(by: pos), samples, first * fb)
                    if second > 0 { memcpy(ring.baseAddress!, samples.advanced(by: first), second * fb) }
                }
                memcpy(samples, sc.baseAddress!, total * fb)
            }
            delayIndex += frames; if delayIndex >= lookaheadFrames { delayIndex -= lookaheadFrames }
        }
    }

    @inline(__always)
    private func stepLimiter(peak: Float, maxReduction: inout Float, limited: inout Int) -> Float {
        let required: Float = peak > ceiling ? ceiling / peak : 1, n = window, cutoff = frameStamp - n
        while minCount > 0, minStamps[minHead] <= cutoff { minHead += 1; if minHead == n { minHead = 0 }; minCount -= 1 }
        while minCount > 0 {
            var back = minHead + minCount - 1; if back >= n { back -= n }
            guard minValues[back] >= required else { break }; minCount -= 1
        }
        var slot = minHead + minCount; if slot >= n { slot -= n }
        minValues[slot] = required; minStamps[slot] = frameStamp; minCount += 1
        let held = minValues[minHead], old = boxValues[boxIndex]
        if old < 1 { boxNonUnityCount -= 1 }; if held < 1 { boxNonUnityCount += 1 }
        boxSum = boxNonUnityCount == 0 ? Double(n) : (boxSum + Double(held) - Double(old))
        boxValues[boxIndex] = held; boxIndex += 1; if boxIndex == n { boxIndex = 0 }
        let smoothed = min(1, Float(boxSum / Double(n)))
        if smoothed < envelope { envelope = smoothed } else {
            envelope += (smoothed - envelope) * releaseCoefficient
            if boxNonUnityCount == 0 && envelope > 0.999999 { envelope = 1 }
        }
        if envelope < maxReduction { maxReduction = envelope }
        if envelope < Self.limitingThreshold { limited += 1 }
        return envelope
    }

    private func recordStats(frames: Int, limited: Int, maxReduction: Float) {
        let reductionDB = maxReduction < 1 ? Double(-20 * log10(maxReduction)) : 0
        stats.withLockIfAvailable { s in s.frames += frames; s.limitedFrames += limited; if reductionDB > s.maxReductionDB { s.maxReductionDB = reductionDB } }
    }
}

// MARK: - NormalizationTap

final class NormalizationTap: @unchecked Sendable {
    enum Preparation: Equatable, Sendable { case pending, running(sampleRate: Double, channels: Int), unsupported(String) }

    final class Context: @unchecked Sendable {
        struct State {
            var gainDB: Double, processor: NormalizationGainProcessor?, preparation: Preparation = .pending
            var interleaved = false, carried = NormalizationGainProcessor.Statistics()
            init(gainDB: Double = 0) { self.gainDB = gainDB }
        }

        private let lock = OSAllocatedUnfairLock(initialState: State())
        init(gainDB: Double) { lock.withLock { $0.gainDB = gainDB } }
        var preparation: Preparation { lock.withLock { $0.preparation } }
        var gainDB: Double { lock.withLock { $0.gainDB } }
        var statistics: NormalizationGainProcessor.Statistics? {
            lock.withLock { s in s.processor.map { s.carried.merged(with: $0.statistics) } ?? (s.carried.frames > 0 ? s.carried : nil) }
        }
        func setGainDB(_ db: Double) { lock.withLock { s -> NormalizationGainProcessor? in s.gainDB = db; return s.processor }?.setGainDB(db) }

        fileprivate func prepare(format: AudioStreamBasicDescription) {
            let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0, ch = Int(format.mChannelsPerFrame)
            lock.withLockUnchecked { s in
                if let prev = s.processor?.statistics { s.carried = s.carried.merged(with: prev) }
                guard format.mFormatID == kAudioFormatLinearPCM, isFloat, format.mBitsPerChannel == 32, ch > 0 else {
                    s.processor = nil; s.preparation = .unsupported("format=\(format.mFormatID) flags=\(format.mFormatFlags) bits=\(format.mBitsPerChannel) ch=\(ch)"); return
                }
                s.processor = NormalizationGainProcessor(gainDB: s.gainDB, sampleRate: format.mSampleRate, channels: ch)
                s.interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
                s.preparation = .running(sampleRate: format.mSampleRate, channels: ch)
            }
        }

        fileprivate func renderState() -> (NormalizationGainProcessor, Bool)? {
            lock.withLockIfAvailable { s in s.processor.map { ($0, s.interleaved) } } ?? nil
        }
    }

    let context: Context, tap: MTAudioProcessingTap

    init?(gainDB: Double) {
        let context = Context(gainDB: gainDB)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, info, out in out.pointee = info },
            finalize: { Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage($0)).release() },
            prepare: { tap, _, fmt in Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format: fmt.pointee) },
            unprepare: { _ in },
            process: { tap, count, _, list, countOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, count, list, flagsOut, nil, countOut) == noErr else { return }
                let ctx = Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                guard let (p, interleaved) = ctx.renderState() else { return }
                NormalizationTap.render(processor: p, interleaved: interleaved, bufferList: list, frames: Int(countOut.pointee))
            })
        var tapOut: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tapOut) == noErr,
              let tapOut else { Unmanaged<Context>.passUnretained(context).release(); return nil }
        self.context = context; self.tap = tapOut
    }

    func audioMix(for track: AVAssetTrack) -> AVAudioMix {
        let params = AVMutableAudioMixInputParameters(track: track); params.audioTapProcessor = tap
        let mix = AVMutableAudioMix(); mix.inputParameters = [params]; return mix
    }

    private static func render(processor: NormalizationGainProcessor, interleaved: Bool,
                               bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard frames > 0 else { return }
        let bufs = UnsafeMutableAudioBufferListPointer(bufferList)
        if interleaved {
            guard bufs.count == 1, let data = bufs[0].mData else { return }
            processor.process(interleaved: data.assumingMemoryBound(to: Float.self), frames: min(frames, Int(bufs[0].mDataByteSize) / (4 * processor.channels)))
        } else {
            guard bufs.count == processor.channels else { return }
            withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: bufs.count) { planes in
                var avail = frames
                for (i, b) in bufs.enumerated() {
                    guard let data = b.mData else { return }
                    avail = min(avail, Int(b.mDataByteSize) / 4); planes.initializeElement(at: i, to: data.assumingMemoryBound(to: Float.self))
                }
                processor.process(planes: UnsafeBufferPointer(planes), frames: avail)
            }
        }
    }
}
