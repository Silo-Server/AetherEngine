import Foundation
import AetherLibavcodec

/// `av_parser_init` across libavcodec 62 (`Int32`) and 63+ (`AVCodecID`). Kept standalone for `Scripts/test-h264-partial-composition-runtime.sh`.
func parserInit(_ codecID: AVCodecID) -> UnsafeMutablePointer<AVCodecParserContext>? {
    callParserInit(av_parser_init, codecID)
}

private func callParserInit(
    _ initialise: (Int32) -> UnsafeMutablePointer<AVCodecParserContext>?, _ codecID: AVCodecID
) -> UnsafeMutablePointer<AVCodecParserContext>? { initialise(Int32(codecID.rawValue)) }

private func callParserInit(
    _ initialise: (AVCodecID) -> UnsafeMutablePointer<AVCodecParserContext>?, _ codecID: AVCodecID
) -> UnsafeMutablePointer<AVCodecParserContext>? { initialise(codecID) }
