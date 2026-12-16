import Combine
import Foundation
import os

/// AE#1129: where a load reads Matroska container attachments (ASS fonts, cover art).
enum AttachmentReadPlan: Equatable, Sendable {
    case skip, atOpen(reason: String), afterFirstFrame
    var readsAtOpen: Bool { if case .atOpen = self { return true }; return false }
}

/// AE#1226: status of Matroska container attachment loading (`AetherEngine.attachmentReadState`).
public enum AttachmentReadState: Sendable, Equatable {
    case notApplicable, pending, finished(fonts: Int, bytes: Int), failed
}

extension AetherEngine {
    nonisolated static let deferredAttachmentBufferSeconds: Double = 15
    nonisolated static let deferredAttachmentFirstFrameTimeoutNanos: UInt64 = 30_000_000_000

    nonisolated static func finishedAttachmentRead(_ fonts: [FontAttachment]) -> AttachmentReadState {
        .finished(fonts: fonts.count, bytes: fonts.reduce(0) { $0 + $1.data.count })
    }

    func settleAttachmentReadState(afterLoad attachmentReadLoad: UUID) {
        guard attachmentReadLoadID == attachmentReadLoad else { return }
        attachmentReadLoadID = nil
        if attachmentReadState == .pending, deferredAttachmentTask == nil { attachmentReadState = .notApplicable }
    }

    nonisolated static func isMatroska(containerFormat: String?) -> Bool { containerFormat?.lowercased().contains("matroska") ?? false }

    nonisolated static func attachmentReadPlan(
        skips: Bool, readsAtOpen: Bool, isLive: Bool, sequentialOrigin: Bool,
        heldSourceConnection: Bool, originSerial: Bool, customReaderCanFork: Bool?
    ) -> AttachmentReadPlan {
        if skips { return .skip }; if readsAtOpen { return .atOpen(reason: "readsContainerAttachmentsAtOpen") }
        if isLive { return .atOpen(reason: "live source") }; if sequentialOrigin { return .atOpen(reason: "sequentialOrigin") }
        if heldSourceConnection { return .atOpen(reason: "heldSourceConnection") }
        if originSerial { return .atOpen(reason: "the origin is limited to one request at a time") }
        if customReaderCanFork == false { return .atOpen(reason: "the custom reader has no independent cursor") }
        return .afterFirstFrame
    }

    func resolveAttachmentReadPlan(options: LoadOptions, url: URL) -> AttachmentReadPlan {
        let plan = Self.attachmentReadPlan(
            skips: options.skipsContainerAttachments, readsAtOpen: options.readsContainerAttachmentsAtOpen,
            isLive: options.isLive, sequentialOrigin: options.sequentialOrigin, heldSourceConnection: options.heldSourceConnection,
            originSerial: !isCustomSource && OriginRequestBudget.shared.requiresSerialRequests(url),
            customReaderCanFork: options.skipsContainerAttachments || options.readsContainerAttachmentsAtOpen || !isCustomSource ? nil : Self.canForkCustomReader(customReader))
        if case .atOpen(let reason) = plan, !options.readsContainerAttachmentsAtOpen { EngineLog.emitLazy("[Attachments] read at open: \(reason)", category: .demux) }
        return plan
    }

    nonisolated static func deferredAttachmentReadApplies(plan: AttachmentReadPlan, containerFormat: String?) -> Bool {
        plan == .afterFirstFrame && isMatroska(containerFormat: containerFormat)
    }

    func startDeferredAttachmentRead() {
        cancelDeferredAttachmentRead()
        switch attachmentReadPlan {
        case .skip: attachmentReadState = .notApplicable; return
        case .atOpen:
            attachmentReadState = Self.isMatroska(containerFormat: sourceContainerFormat) ? Self.finishedAttachmentRead(fontAttachments) : .notApplicable
            return
        case .afterFirstFrame: break
        }
        guard Self.isMatroska(containerFormat: sourceContainerFormat), let url = loadedURL else { attachmentReadState = .notApplicable; return }
        let reader: IOReader? = isCustomSource ? customReader?.makeIndependentReader() : nil
        if isCustomSource, reader == nil {
            EngineLog.emitLazy("[Attachments] skipped: the custom reader gave no independent cursor", category: .demux)
            attachmentReadState = .failed; return
        }
        let token = UUID(); deferredAttachmentToken = token
        let profile = DemuxerOpenProfile.attachmentSideReader
            .withSourceOpenPolicy(loadedOptions.sourceOpenPolicy).withDetourBlockCap(loadedOptions.detourBlockBudgetSeconds)
            .withDiagnosticContext(loadedOptions.sourceDiagnosticsContext).withRequestHeaders(sessionRequestHeaders)
        let headers = loadedOptions.httpHeaders, formatHint = customFormatHint
        let hasPicture = sessionPublishesVideoDisplaySignal && !loadedOptions.audioOnly, budgetURL = isCustomSource ? nil : url
        let testDelay = deferredAttachmentReadDelayNanosForTesting, atFirstFrame = loadedOptions.readsContainerAttachmentsAtFirstFrame
        deferredAttachmentTask = Task { @MainActor [weak self] in
            let ffDeadline = DispatchTime.now().uptimeNanoseconds &+ Self.deferredAttachmentFirstFrameTimeoutNanos
            while !Task.isCancelled, let rem = Self.remainingAttachmentNanos(until: ffDeadline), let armed = self?.armAttachmentFirstFrameWakeup(hasPicture: hasPicture, timeoutNanos: rem) {
                let timedOut = await armed.wait(); if let g = armed.deallocGuard { self?.nativeCancellables.remove(g) }; if timedOut { break }
            }
            if let cushionWait = self?.resolveAttachmentCushionWait(atFirstFrame: atFirstFrame), cushionWait > 0 {
                let cDeadline = DispatchTime.now().uptimeNanoseconds &+ cushionWait
                while !Task.isCancelled, let rem = Self.remainingAttachmentNanos(until: cDeadline), let armed = self?.armAttachmentCushionWakeup(hasPicture: hasPicture, timeoutNanos: rem) {
                    let timedOut = await armed.wait(); if let g = armed.deallocGuard { self?.nativeCancellables.remove(g) }; if timedOut { break }
                }
            }
            guard let demuxer = self?.prepareDeferredAttachmentDemuxer(token: token, budgetURL: budgetURL) else { reader?.close(); return }
            if testDelay > 0 { try? await Task.sleep(nanoseconds: testDelay) }
            let started = DispatchTime.now().uptimeNanoseconds
            let result = await BlockingWork.detached(priority: .utility) { Self.readAttachments(demuxer: demuxer, url: url, reader: reader, formatHint: formatHint, headers: headers, profile: profile) }.value
            self?.finishDeferredAttachmentRead(demuxer: demuxer, token: token, result: result, started: started)
        }
    }

    private func prepareDeferredAttachmentDemuxer(token: UUID, budgetURL: URL?) -> Demuxer? {
        guard !Task.isCancelled, deferredAttachmentToken == token else { return nil }
        if let budgetURL, OriginRequestBudget.shared.requiresSerialRequests(budgetURL) {
            EngineLog.emitLazy("[Attachments] skipped: the origin dropped to one request at a time; fontAttachments stays empty", category: .demux)
            attachmentReadState = .failed; return nil
        }
        let demuxer = Demuxer(); deferredAttachmentDemuxer = demuxer; return demuxer
    }

    private func finishDeferredAttachmentRead(demuxer: Demuxer, token: UUID, result: (fonts: [FontAttachment], artwork: Data?)?, started: UInt64) {
        if deferredAttachmentDemuxer === demuxer { deferredAttachmentDemuxer = nil }
        guard !Task.isCancelled, deferredAttachmentToken == token else { return }
        let ms = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        guard let result else { EngineLog.emitLazy("[Attachments] side read failed after \(ms) ms; fontAttachments stays empty", category: .demux); attachmentReadState = .failed; return }
        publishDeferredAttachments(fonts: result.fonts, artwork: result.artwork)
        let finished = Self.finishedAttachmentRead(result.fonts); attachmentReadState = finished
        if case .finished(_, let bytes) = finished { EngineLog.emitLazy("[Attachments] side read: \(result.fonts.count) font(s), \(bytes) B, cover=\(result.artwork == nil ? "no" : "yes"), \(ms) ms", category: .demux) }
    }

    func cancelDeferredAttachmentRead() {
        deferredAttachmentToken = nil; deferredAttachmentTask?.cancel(); deferredAttachmentTask = nil
        deferredAttachmentDemuxer?.markClosed(); deferredAttachmentDemuxer = nil
    }

    nonisolated static func attachmentReadMayStart(hasPicture: Bool, firstFrame: Bool, currentTime: Double, bufferedPosition: Double, duration: Double) -> Bool {
        if hasPicture, !firstFrame { return false }
        return bufferedPosition - currentTime >= deferredAttachmentBufferSeconds || (duration > 0 && bufferedPosition >= duration - 0.5)
    }

    private nonisolated static func remainingAttachmentNanos(until deadline: UInt64) -> UInt64? {
        let now = DispatchTime.now().uptimeNanoseconds; return now < deadline ? deadline - now : nil
    }
    private func resolveAttachmentCushionWait(atFirstFrame: Bool) -> UInt64 {
        let w = Self.attachmentCushionWaitNanos(atFirstFrame: atFirstFrame, configured: deferredAttachmentCushionWaitNanos); lastDeferredAttachmentCushionWaitNanos = w; return w
    }
    private func armAttachmentFirstFrameWakeup(hasPicture: Bool, timeoutNanos: UInt64) -> ArmedAttachmentWakeup? {
        guard hasPicture, !hasFirstFrameReadyForDisplay, !Task.isCancelled else { return nil }
        return armAttachmentWakeup(timeoutNanos: timeoutNanos, subscribe: { g in $hasFirstFrameReadyForDisplay.sink { if $0 { g.fire() } } }, ready: { hasFirstFrameReadyForDisplay })
    }
    private func armAttachmentCushionWakeup(hasPicture: Bool, timeoutNanos: UInt64) -> ArmedAttachmentWakeup? {
        guard !Task.isCancelled, !Self.attachmentReadMayStart(hasPicture: hasPicture, firstFrame: hasFirstFrameReadyForDisplay, currentTime: currentTime, bufferedPosition: bufferedPosition, duration: duration) else { return nil }
        return armAttachmentWakeup(timeoutNanos: timeoutNanos, subscribe: { g in
            Publishers.CombineLatest4($hasFirstFrameReadyForDisplay, clock.$currentTime, clock.$bufferedPosition, $duration).sink { f, t, b, d in
                if Self.attachmentReadMayStart(hasPicture: hasPicture, firstFrame: f, currentTime: t, bufferedPosition: b, duration: d) { g.fire() }
            }
        }, ready: { Self.attachmentReadMayStart(hasPicture: hasPicture, firstFrame: hasFirstFrameReadyForDisplay, currentTime: currentTime, bufferedPosition: bufferedPosition, duration: duration) })
    }
    private func armAttachmentWakeup(timeoutNanos: UInt64, subscribe: (SubtitleWakeupGate) -> AnyCancellable, ready: () -> Bool) -> ArmedAttachmentWakeup {
        let gate = SubtitleWakeupGate(), cancellable = subscribe(gate), deallocGuard = AnyCancellable { gate.fire() }
        nativeCancellables.insert(deallocGuard); if ready() { gate.fire() }
        return ArmedAttachmentWakeup(gate: gate, timeoutNanos: timeoutNanos, cancellable: cancellable, deallocGuard: deallocGuard)
    }

    nonisolated static func attachmentCushionWaitNanos(atFirstFrame: Bool, configured: UInt64) -> UInt64 { atFirstFrame ? 0 : configured }

    nonisolated static func readAttachments(
        demuxer: Demuxer, url: URL, reader: IOReader?, formatHint: String?, headers: [String: String],
        profile: DemuxerOpenProfile = .attachmentSideReader
    ) -> (fonts: [FontAttachment], artwork: Data?)? {
        defer { demuxer.close(); reader?.close() }
        do {
            if let reader { try demuxer.open(reader: reader, formatHint: formatHint, profile: profile) }
            else { try demuxer.open(url: url, extraHeaders: headers, profile: profile) }
        } catch { return nil }
        return (demuxer.fontAttachmentInfos(), demuxer.mediaMetadata().artworkData)
    }
}

@MainActor
private struct ArmedAttachmentWakeup {
    let gate: SubtitleWakeupGate, timeoutNanos: UInt64, cancellable: AnyCancellable
    weak var deallocGuard: AnyCancellable?
    func wait() async -> Bool {
        let gate = self.gate, ns = self.timeoutNanos, timedOut = OSAllocatedUnfairLock(initialState: false)
        let timeout = Task { try? await Task.sleep(nanoseconds: ns); if !Task.isCancelled { timedOut.withLock { $0 = true }; gate.fire() } }
        defer { cancellable.cancel(); timeout.cancel() }
        await withTaskCancellationHandler { await gate.wait() } onCancel: { gate.fire() }
        return timedOut.withLock { $0 }
    }
}
