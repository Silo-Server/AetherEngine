import Foundation

/// Aligns a fresh `AVIOContext` byte axis to a retained live custom reader's cursor on reopen (#460).
enum LiveReopenAlignment {
    enum Decision: Equatable {
        case readFromCurrentPosition
        case alignTo(Int64)
        case cannotAlignReaderSilentOnPosition
    }

    static func decision(
        isLive: Bool, isSeekable: Bool, sourceSurvivesReopen: Bool,
        currentSourceOffset: @autoclosure () -> Int64?
    ) -> Decision {
        guard isLive, isSeekable, sourceSurvivesReopen else { return .readFromCurrentPosition }
        switch currentSourceOffset() {
        case .some(let offset) where offset > 0: return .alignTo(offset)
        case .some: return .readFromCurrentPosition
        case .none: return .cannotAlignReaderSilentOnPosition
        }
    }

    enum Verification: Equatable {
        case aligned
        case seekRefused(landed: Int64)
        case readerMovedUnderAlignment(to: Int64)
    }

    static func verify(
        requestedOffset: Int64, avioLanded: Int64, readerReportsAfter: Int64?
    ) -> Verification {
        guard avioLanded == requestedOffset else { return .seekRefused(landed: avioLanded) }
        guard let after = readerReportsAfter, after != requestedOffset else { return .aligned }
        return .readerMovedUnderAlignment(to: after)
    }
}
