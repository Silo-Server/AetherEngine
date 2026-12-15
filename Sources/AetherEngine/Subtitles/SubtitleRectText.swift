import CoreGraphics
import Foundation
import AetherLibavcodec

extension SubtitleTextRun {
    func withText(_ newText: String) -> SubtitleTextRun {
        SubtitleTextRun(text: newText, color: color, isBold: isBold, isItalic: isItalic,
                        isUnderlined: isUnderlined, isStruckThrough: isStruckThrough, fontName: fontName, fontSize: fontSize)
    }
}

/// Single-pass UTF-8 ASS parser shared by `SubtitleDecoder` and `EmbeddedSubtitleDecoder`.
enum SubtitleRectText {
    static let maxCueBytes = 64 * 1024, defaultASSPlayRes = CGSize(width: 384, height: 288)
    private static let dialoguePrefix: [UInt8] = Array("Dialogue: ".utf8)

    static func capped(_ text: String) -> String {
        guard text.utf8.count > maxCueBytes else { return text }
        var end = text.unicodeScalars.startIndex, used = 0
        for scalar in text.unicodeScalars {
            let next = used + UTF8.width(scalar); if next > maxCueBytes { break }
            used = next; end = text.unicodeScalars.index(after: end)
        }
        return String(text[..<end])
    }

    static func plainText(for rect: UnsafeMutablePointer<AVSubtitleRect>) -> String? {
        if let p = rect.pointee.text {
            let s = String(decoding: UnsafeRawBufferPointer(start: p, count: strnlen(p, maxCueBytes)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { return s }
        }
        guard let p = rect.pointee.ass else { return nil }
        return plainText(fromASSEventLine: String(decoding: UnsafeRawBufferPointer(start: p, count: strnlen(p, maxCueBytes)), as: UTF8.self))
    }

    static func rawASSLine(for rect: UnsafeMutablePointer<AVSubtitleRect>) -> String? {
        rect.pointee.ass.flatMap { let l = String(cString: $0); return l.isEmpty ? nil : l }
    }
    static func plainText(fromASSEventLine line: String) -> String? {
        var s = capped(line)
        return s.withUTF8 { cleanRange($0, bodyRange(in: $0)) }
    }
    static func cleanASSBody(_ raw: String) -> String? {
        var s = capped(raw)
        return s.withUTF8 { cleanRange($0, 0..<$0.count) }
    }
    static func strippingOverrideBlocks(_ text: String) -> String {
        guard text.utf8.contains(0x7B) else { return text }
        var s = text; return s.withUTF8 { scanPlain($0, range: 0..<$0.count, escapes: false) }
    }

    /// Drawing scale left in force by an override block (libass `ass_parse_tags` rules), or nil.
    static func drawingScale<Bytes: Collection>(inBlock block: Bytes) -> Int? where Bytes.Element == UInt8 {
        var scale: Int?, inTag = false, depth = 0, len = 0
        var b0: UInt8 = 0, b1: UInt8 = 0, b2: UInt8 = 0, argState = 0, negative = false, value = 0
        func finish() {
            defer { len = 0; b0 = 0; b1 = 0; b2 = 0; argState = 0; negative = false; value = 0 }
            guard inTag, len >= 1, b0 == 0x70 else { return }
            if len >= 3, (b1 == 0x6F && b2 == 0x73) || (b1 == 0x62 && b2 == 0x6F) { return }
            scale = negative ? 0 : value
        }
        for byte in block {
            if byte == 0x5C, depth == 0 { finish(); inTag = true; continue }
            if inTag, len == 0, byte == 0x20 || byte == 0x09 { continue }
            if byte == 0x28, !(inTag && len >= 1 && b0 == 0x74) { depth += 1 }
            if byte == 0x29 { depth = max(0, depth - 1) }
            guard inTag else { continue }
            if len == 0 { b0 = byte } else if len == 1 { b1 = byte } else if len == 2 { b2 = byte }
            if len >= 1, b0 == 0x70, argState < 2 {
                if argState == 0 {
                    if byte == 0x20 || byte == 0x09 { /* ws */ }
                    else if byte == 0x2B || byte == 0x2D { negative = (byte == 0x2D); argState = 1 }
                    else if (0x30...0x39).contains(byte) { value = Int(byte - 0x30); argState = 1 } else { argState = 2 }
                } else if (0x30...0x39).contains(byte) { value = min(value * 10 + Int(byte - 0x30), 1_000) } else { argState = 2 }
            }
            len += 1
        }
        finish(); return scale
    }

    static func playRes(fromASSHeader header: String) -> CGSize? {
        var rx: Double?, ry: Double?
        for line in header.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines); guard t.count > 9 else { continue }
            let p = t.prefix(9).lowercased()
            if rx == nil, p == "playresx:" { rx = Double(t.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines)) }
            else if ry == nil, p == "playresy:" { ry = Double(t.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines)) }
            if rx != nil && ry != nil { break }
        }
        guard let x = rx, let y = ry, x > 0, y > 0, x.isFinite, y.isFinite else { return nil }
        return CGSize(width: x, height: y)
    }

    private struct RunStyle: Equatable {
        var color: SubtitleColor?, isBold = false, isItalic = false, isUnderlined = false, isStruckThrough = false
        var fontName: String?, fontSize: Int?
        func run(_ text: String) -> SubtitleTextRun {
            .init(text: text, color: color, isBold: isBold, isItalic: isItalic, isUnderlined: isUnderlined,
                  isStruckThrough: isStruckThrough, fontName: fontName, fontSize: fontSize)
        }
    }

    static func styledRuns(fromASSEventLine line: String, playRes: CGSize = defaultASSPlayRes)
        -> (runs: [SubtitleTextRun], placement: SubtitleTextPlacement?, firstTextRow: Int)? {
        var s = capped(line), pieces: [(style: RunStyle, text: String)] = [], style = RunStyle(), alignment: Int?, position: CGPoint?
        s.withUTF8 { buf in
            let range = bodyRange(in: buf)
            var out: [UInt8] = [], drawing = false, i = range.lowerBound; out.reserveCapacity(min(range.count, 256))
            func flush() {
                guard !out.isEmpty else { return }
                let str = String(decoding: out, as: UTF8.self)
                if let last = pieces.indices.last, pieces[last].style == style { pieces[last].text += str } else { pieces.append((style, str)) }
                out.removeAll(keepingCapacity: true)
            }
            while i < range.upperBound {
                let b = buf[i]
                if b == 0x5C, i + 1 < range.upperBound {
                    let n = buf[i + 1]
                    if n == 0x4E || n == 0x6E { if !drawing { out.append(0x0A) }; i += 2; continue }
                    if n == 0x68 { if !drawing { out.append(0x20) }; i += 2; continue }
                }
                if b == 0x7B {
                    var j = i + 1; while j < range.upperBound, buf[j] != 0x7D { j += 1 }
                    var next = style
                    applyOverrides(buf, start: i + 1, end: j, to: &next, alignment: &alignment, position: &position, playRes: playRes)
                    if let scale = drawingScale(inBlock: buf[(i + 1)..<j]) { drawing = scale > 0 }
                    if next != style { flush(); style = next }
                    i = (j < range.upperBound) ? j + 1 : j; continue
                }
                if !drawing { out.append(b) }; i += 1
            }
            flush()
        }
        let rawRuns = pieces.map { $0.style.run($0.text) }
        let placement = (alignment == nil && position == nil) ? nil : SubtitleTextPlacement(alignment: alignment, position: position)
        return edgeTrimmed(rawRuns).map { ($0, placement, firstTextRow(in: rawRuns)) }
    }

    static func edgeTrimmed(_ runs: [SubtitleTextRun]) -> [SubtitleTextRun]? {
        var cleaned = runs.filter { !$0.text.isEmpty }
        cleaned.removeFirst(cleaned.firstIndex { !$0.text.allSatisfy(\.isWhitespace) } ?? cleaned.count)
        if let first = cleaned.first { cleaned[0] = first.withText(String(first.text.drop(while: \.isWhitespace))) }
        while let last = cleaned.last {
            var t = last.text; while let c = t.last, c.isWhitespace { t.removeLast() }
            if t.isEmpty { cleaned.removeLast(); continue }
            cleaned[cleaned.count - 1] = last.withText(t); break
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    static func styledBody(fromASSEventLine line: String, playRes: CGSize = defaultASSPlayRes) -> (body: SubtitleCue.Body, placement: SubtitleTextPlacement?)? {
        styledRuns(fromASSEventLine: line, playRes: playRes).flatMap { p in body(for: p.runs).map { ($0, p.placement) } }
    }

    static func teletextBody(fromASSEventLine line: String, playRes: CGSize = defaultASSPlayRes) -> (body: SubtitleCue.Body, placement: SubtitleTextPlacement?)? {
        guard let parsed = styledRuns(fromASSEventLine: line, playRes: playRes) else { return nil }
        let placement = parsed.placement ?? gridPlacement(firstTextRow: parsed.firstTextRow)
        return body(for: parsed.placement?.alignment != nil ? parsed.runs : cleanRawTeletextGrid(parsed.runs)).map { ($0, placement) }
    }

    static func gridPlacement(firstTextRow row: Int) -> SubtitleTextPlacement {
        SubtitleTextPlacement(alignment: 2 + (2 - min(max(row + 2, 0), 23) / 8) * 3, position: nil)
    }

    static func normalizedASSCues(_ cues: [SubtitleCue], playRes: CGSize, isExternal: Bool) -> [SubtitleCue] {
        cues.flatMap { cue -> [SubtitleCue] in
            guard case .text(let raw) = cue.body else { return [cue] }
            var lines: [String] = [], bodies: [SubtitleCue.Body] = [], placement = cue.placement
            for line in raw.split(separator: "\n") {
                if let parsed = styledBody(fromASSEventLine: String(line), playRes: playRes) {
                    placement = placement ?? parsed.placement
                    if case .text(let t) = parsed.body { lines.append(t) } else { bodies.append(parsed.body) }
                } else if let text = plainText(fromASSEventLine: String(line)) { lines.append(text) }
            }
            let plain = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !plain.isEmpty { if isExternal { bodies.insert(.text(plain), at: 0) } else { bodies.append(.text(plain)) } }
            return bodies.map { SubtitleCue(id: cue.id, startTime: cue.startTime, endTime: cue.endTime, body: $0, placement: placement) }
        }
    }

    private static func bodyRange(in buf: UnsafeBufferPointer<UInt8>) -> Range<Int> {
        let start = buf.starts(with: dialoguePrefix) ? dialoguePrefix.count : 0
        var commas = 0, firstComma = -1
        for i in start..<buf.count where buf[i] == 0x2C {
            if commas == 0 { firstComma = i }; commas += 1
            if commas == 8 { return parseASCIIInt(buf, start..<firstComma, signed: true) != nil ? (i + 1)..<buf.count : start..<buf.count }
        }
        return start..<buf.count
    }

    private static func cleanRange(_ buf: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> String? {
        let slice = buf[range]
        let hasBackslash = slice.contains(0x5C)
        let out: String
        if hasBackslash, slice.contains(where: { $0 >= 0x80 }) {
            let raw = String(decoding: slice, as: UTF8.self)
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
            out = strippingOverrideBlocks(raw)
        } else {
            out = scanPlain(buf, range: range, escapes: hasBackslash)
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    fileprivate static func scanPlain(_ buf: UnsafeBufferPointer<UInt8>, range: Range<Int>, escapes: Bool) -> String {
        guard buf[range].contains(where: { $0 == 0x7B || (escapes && $0 == 0x5C) }) else { return String(decoding: buf[range], as: UTF8.self) }
        var out: [UInt8] = [], i = range.lowerBound, drawing = false, hasMoreClose = true; out.reserveCapacity(range.count)
        while i < range.upperBound {
            let b = buf[i]
            if b == 0x7B, hasMoreClose {
                var close = i + 1; while close < range.upperBound, buf[close] != 0x7D { close += 1 }
                if close < range.upperBound {
                    if let scale = drawingScale(inBlock: buf[(i + 1)..<close]) { drawing = scale > 0 }
                    i = close + 1; continue
                }
                hasMoreClose = false; if drawing { break }
                if !escapes { out.append(contentsOf: buf[i..<range.upperBound]); break }
                out.append(b); i += 1; continue
            }
            if escapes, b == 0x5C, i + 1 < range.upperBound {
                let n = buf[i + 1]
                if n == 0x4E || n == 0x6E { if !drawing { out.append(0x0A) }; i += 2; continue }
                if n == 0x68 { if !drawing { out.append(0x20) }; i += 2; continue }
            }
            if !drawing { out.append(b) }; i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func applyOverrides(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int, to style: inout RunStyle,
                                       alignment: inout Int?, position: inout CGPoint?, playRes: CGSize) {
        var pos = start
        while pos < end {
            while pos < end, buf[pos] == 0x5C { pos += 1 }
            let t = pos; while pos < end, buf[pos] != 0x5C { pos += 1 }
            let n = pos - t; guard n > 0 else { continue }
            switch buf[t] {
            case 0x72: if !(n >= 3 && buf[t + 1] == 0x6E && buf[t + 2] == 0x64) { style = RunStyle() }
            case 0x63 where n == 1 || !isLetter(buf[t + 1]): style.color = parseBGRHex(buf, (t + 1)..<pos)
            case 0x31 where n >= 2 && buf[t + 1] == 0x63 && (n == 2 || !isLetter(buf[t + 2])): style.color = parseBGRHex(buf, (t + 2)..<pos)
            case 0x62: if let v = parseASCIIInt(buf, (t + 1)..<pos) { style.isBold = v != 0 }
            case 0x69: if let v = parseASCIIInt(buf, (t + 1)..<pos) { style.isItalic = v != 0 }
            case 0x75: if let v = parseASCIIInt(buf, (t + 1)..<pos) { style.isUnderlined = v != 0 }
            case 0x73: if let v = parseASCIIInt(buf, (t + 1)..<pos) { style.isStruckThrough = v != 0 }
            case 0x61 where n >= 3 && buf[t + 1] == 0x6E: if let v = parseASCIIInt(buf, (t + 2)..<pos), (1...9).contains(v) { alignment = v }
            case 0x66 where n >= 2 && buf[t + 1] == 0x6E: style.fontName = n > 2 ? String(decoding: buf[(t + 2)..<pos], as: UTF8.self) : nil
            case 0x66 where n >= 2 && buf[t + 1] == 0x73:
                if buf[(t + 2)..<pos].allSatisfy({ (0x30...0x39).contains($0) }) { style.fontSize = parseASCIIInt(buf, (t + 2)..<pos) }
            case 0x70 where n >= 5 && buf[t + 1] == 0x6F && buf[t + 2] == 0x73 && buf[t + 3] == 0x28 && buf[pos - 1] == 0x29:
                if let p = parsePosition(buf, (t + 4)..<(pos - 1), playRes: playRes) { position = p }
            default: break
            }
        }
    }

    private static func isLetter(_ b: UInt8) -> Bool { (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) }

    private static func parseBGRHex(_ buf: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> SubtitleColor? {
        var i = range.lowerBound
        while i + 3 < range.upperBound {
            if buf[i] == 0x26 && buf[i + 1] == 0x48 {
                var j = i + 2, bgr: UInt32 = 0, digits = 0
                while j < range.upperBound, digits < 6 {
                    let b = buf[j], nib: UInt32
                    if (0x30...0x39).contains(b) { nib = UInt32(b - 0x30) }
                    else if (0x41...0x46).contains(b) { nib = UInt32(b - 0x37) }
                    else if (0x61...0x66).contains(b) { nib = UInt32(b - 0x57) } else { break }
                    bgr = (bgr << 4) | nib; digits += 1; j += 1
                }
                if digits >= 1, j < range.upperBound, buf[j] == 0x26 {
                    return SubtitleColor(r: UInt8(bgr & 0xFF), g: UInt8((bgr >> 8) & 0xFF), b: UInt8((bgr >> 16) & 0xFF))
                }
            }
            i += 1
        }
        return nil
    }

    private static func parseASCIIInt(_ buf: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, signed: Bool = false) -> Int? {
        guard !range.isEmpty else { return nil }
        var start = range.lowerBound, neg = false, value = 0
        if signed, buf[start] == 0x2D || buf[start] == 0x2B { neg = (buf[start] == 0x2D); start += 1 }
        guard start < range.upperBound else { return nil }
        for i in start..<range.upperBound {
            guard (0x30...0x39).contains(buf[i]) else { return nil }
            let d = Int(buf[i] - 0x30), (m, ov1) = value.multipliedReportingOverflow(by: 10)
            let (a, ov2) = neg ? m.subtractingReportingOverflow(d) : m.addingReportingOverflow(d)
            if ov1 || ov2 { return nil }; value = a
        }
        return value
    }

    private static func parsePosition(_ buf: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, playRes: CGSize) -> CGPoint? {
        guard playRes.width > 0, playRes.height > 0 else { return nil }
        var comma = -1
        for i in range where buf[i] == 0x2C { if comma >= 0 { return nil }; comma = i }
        guard comma > range.lowerBound, comma + 1 < range.upperBound,
              let x = Double(String(decoding: buf[range.lowerBound..<comma], as: UTF8.self).trimmingCharacters(in: .whitespaces)),
              let y = Double(String(decoding: buf[(comma + 1)..<range.upperBound], as: UTF8.self).trimmingCharacters(in: .whitespaces)) else { return nil }
        let pt = CGPoint(x: x / playRes.width, y: y / playRes.height); return (pt.x.isFinite && pt.y.isFinite) ? pt : nil
    }

    private static func firstTextRow(in runs: [SubtitleTextRun]) -> Int {
        var row = 0
        for run in runs { for ch in run.text { if ch.isNewline { row += 1 } else if !ch.isWhitespace { return row } } }
        return row
    }

    private static func cleanRawTeletextGrid(_ runs: [SubtitleTextRun]) -> [SubtitleTextRun] {
        var chars: [Character] = [], owner: [Int] = []
        for (idx, run) in runs.enumerated() { for ch in run.text { chars.append(ch); owner.append(idx) } }
        var keep = [Bool](repeating: true, count: chars.count), i = 0, rowStart = 0
        while i < chars.count {
            guard chars[i].isNewline else { i += 1; continue }
            var probe = i + 1, lastNL = i
            while probe < chars.count { if chars[probe].isNewline { lastNL = probe } else if !chars[probe].isWhitespace { break }; probe += 1 }
            if lastNL > i { for k in (i + 1)...lastNL { keep[k] = false } }
            i = lastNL + 1
        }
        func trimRow(_ start: Int, _ end: Int) {
            var h = start, t = end - 1
            while h < end { if keep[h] { if !chars[h].isWhitespace { break }; keep[h] = false }; h += 1 }
            while t >= h { if keep[t] { if !chars[t].isWhitespace { break }; keep[t] = false }; t -= 1 }
        }
        for idx in 0..<chars.count where keep[idx] && chars[idx].isNewline { trimRow(rowStart, idx); rowStart = idx + 1 }
        trimRow(rowStart, chars.count)
        var texts = [String](repeating: "", count: runs.count)
        for (idx, ch) in chars.enumerated() where keep[idx] { texts[owner[idx]].append(ch) }
        return zip(runs, texts).map { $0.withText($1) }.filter { !$0.text.isEmpty }
    }

    private static func body(for runs: [SubtitleTextRun]) -> SubtitleCue.Body? {
        if runs.contains(where: \.isStyled) { return .richText(runs) }
        let plain = runs.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return plain.isEmpty ? nil : .text(plain)
    }
}

enum MovTextSampleBuilder {
    static func sanitize(_ assText: String) -> String {
        var s = assText
        return s.withUTF8 { SubtitleRectText.scanPlain($0, range: 0..<$0.count, escapes: true) }.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension AetherEngine {
    func softwarePiPSubtitleCues(primary: [SubtitleCue], secondary: [SubtitleCue]) -> [SubtitleCue] {
        guard pictureInPictureActive, loadedOptions.preserveASSMarkup,
              let track = subtitleTracks.first(where: { $0.id == activeSubtitleTrackIndex }),
              ["ass", "ssa"].contains(track.codec.lowercased()) else { return primary + secondary }
        let playRes = (track.isExternal ? sidecarASSHeader : track.assHeader).flatMap(SubtitleRectText.playRes(fromASSHeader:)) ?? SubtitleRectText.defaultASSPlayRes
        return SubtitleRectText.normalizedASSCues(primary, playRes: playRes, isExternal: track.isExternal) + secondary
    }
}
