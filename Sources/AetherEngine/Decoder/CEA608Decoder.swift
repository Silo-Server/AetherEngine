import Foundation

/// Reorders A53 caption pair groups from decode order into presentation order using the DTS watermark (#131).
struct A53ReorderBuffer {
    struct Pair: Equatable { let d0: UInt8, d1: UInt8 }
    struct Group: Equatable { let pts: Double, pairs: [Pair] }

    static let capacity = 512
    private var pending: [Group] = [], maxDTS = -Double.infinity
    private(set) var overflowed = false

    mutating func insert(pts: Double, pairs: [Pair], dts: Double?) -> [Group] {
        if let dts, dts < maxDTS - 1.0 { pending.removeAll(keepingCapacity: true); maxDTS = -.infinity }
        var lo = 0, hi = pending.count
        while lo < hi { let m = (lo + hi) / 2; if pending[m].pts <= pts { lo = m + 1 } else { hi = m } }
        pending.insert(Group(pts: pts, pairs: pairs), at: lo)
        if let dts { maxDTS = max(maxDTS, dts) }
        var drainCount = 0
        while drainCount < pending.count, pending[drainCount].pts <= maxDTS { drainCount += 1 }
        let ready = drainCount > 0 ? Array(pending[..<drainCount]) : []
        if drainCount > 0 { pending.removeFirst(drainCount) }
        if pending.count > Self.capacity { pending.removeFirst(); overflowed = true }
        return ready
    }

    mutating func reset() { pending.removeAll(keepingCapacity: true); maxDTS = -.infinity }
}

/// Minimal CEA-608 (line-21) caption decoder for field 1 / channel CC1 (#77, validated against FFmpeg ccaption_dec.c).
final class CEA608Decoder {
    enum Action: Equatable { case display(String), clear }
    private enum Mode { case popOn, rollUp(Int), paintOn }

    private static let rowCount = 15, colCount = 32, cellCount = 15 * 32
    private var displayed = [Character](repeating: " ", count: cellCount)
    private var hidden = [Character](repeating: " ", count: cellCount)
    private var mode: Mode = .popOn, cursorRow = rowCount - 1, cursorCol = 0, rollBaseRow = rowCount - 1
    private var dataChannelIsCC1 = true, inTextService = false, lastControlPair: (UInt8, UInt8)?, lastRendered = ""
    private var isPopOn: Bool { if case .popOn = mode { return true } else { return false } }

    func reset() {
        for i in 0..<Self.cellCount { displayed[i] = " "; hidden[i] = " " }
        mode = .popOn; cursorRow = Self.rowCount - 1; cursorCol = 0; rollBaseRow = Self.rowCount - 1
        lastControlPair = nil; lastRendered = ""; dataChannelIsCC1 = true; inTextService = false
    }

    private static func hasOddParity(_ b: UInt8) -> Bool { (b.nonzeroBitCount & 1) == 1 }

    func feed(_ b0raw: UInt8, _ b1raw: UInt8) -> [Action] {
        guard Self.hasOddParity(b0raw) else { return [] }
        let b0 = b0raw & 0x7F, b1 = Self.hasOddParity(b1raw) ? (b1raw & 0x7F) : 0x7F
        if b0 == 0 && b1 == 0 { return [] }
        if b0 >= 0x01 && b0 <= 0x0F { dataChannelIsCC1 = false; lastControlPair = nil; return [] }
        if b0 >= 0x10 && b0 <= 0x1F {
            dataChannelIsCC1 = b0 <= 0x17
            // Doubled-control suppression (FFmpeg prev_cmd): cleared only by standard character pairs.
            if let last = lastControlPair, last == (b0, b1) { return [] }
            lastControlPair = (b0, b1)
            return handleControl(b0, b1)
        }
        lastControlPair = nil
        guard dataChannelIsCC1, !inTextService else { return [] }
        if b0 >= 0x20 { place(Self.basicChar(b0)); if b1 >= 0x20 { place(Self.basicChar(b1)) } }
        return []
    }

    func flush() -> [Action] { emitIfChanged() }

    private func handleControl(_ b0: UInt8, _ b1: UInt8) -> [Action] {
        guard b0 <= 0x17 else { return [] }
        if b0 == 0x14 {
            if [0x20, 0x25, 0x26, 0x27, 0x29].contains(b1) { inTextService = false }
            else if b1 == 0x2A || b1 == 0x2B { inTextService = true }
        }
        guard !inTextService else { return [] }
        if b0 == 0x14, b1 >= 0x20, b1 <= 0x2F { return handleMiscControl(b1) }
        if (b0 == 0x11 && b1 >= 0x20 && b1 <= 0x2F) || (b0 == 0x17 && b1 >= 0x2E && b1 <= 0x2F) { place(" "); return [] }
        if b0 == 0x11, b1 >= 0x30, b1 <= 0x3F { place(Self.specialChars[Int(b1 - 0x30)]); return [] }
        if (b0 == 0x12 || b0 == 0x13), b1 >= 0x20, b1 <= 0x3F {
            backspace(); place((b0 == 0x12 ? Self.extendedFrSp : Self.extendedPtDeDa)[Int(b1 - 0x20)]); return []
        }
        if b0 == 0x17, b1 >= 0x21, b1 <= 0x23 { cursorCol = min(Self.colCount - 1, cursorCol + Int(b1 - 0x20)); return [] }
        if b1 >= 0x40, b1 <= 0x7F {
            if b0 == 0x10 && b1 > 0x5F { return [] }
            if let (first, second) = Self.pacRows[b0] { cursorRow = b1 >= 0x60 ? second : first }
            cursorCol = 0; if case .rollUp = mode { rollBaseRow = cursorRow }
        }
        return []
    }

    private func handleMiscControl(_ b1: UInt8) -> [Action] {
        switch b1 {
        case 0x20: mode = .popOn; return []
        case 0x21: backspace(); return emitIfChanged()
        case 0x24: clearRow(cursorRow, from: cursorCol); return emitIfChanged()
        case 0x25, 0x26, 0x27: mode = .rollUp(Int(b1 - 0x23)); rollBaseRow = cursorRow; return []
        case 0x29: mode = .paintOn; return []
        case 0x2C: for i in 0..<Self.cellCount { displayed[i] = " " }; return emitIfChanged()
        case 0x2D: if case .rollUp(let rows) = mode { rollUp(rows: rows) }; return emitIfChanged()
        case 0x2E: for i in 0..<Self.cellCount { hidden[i] = " " }; return []
        case 0x2F: swap(&displayed, &hidden); return emitIfChanged()
        default: return []
        }
    }

    private func place(_ c: Character) {
        guard cursorRow >= 0, cursorRow < Self.rowCount, cursorCol >= 0, cursorCol < Self.colCount else { return }
        let idx = cursorRow * Self.colCount + cursorCol
        if isPopOn { hidden[idx] = c } else { displayed[idx] = c }
        if cursorCol < Self.colCount - 1 { cursorCol += 1 }
    }

    private func backspace() {
        if cursorCol > 0 { cursorCol -= 1 }
        let idx = cursorRow * Self.colCount + cursorCol
        if isPopOn { hidden[idx] = " " } else { displayed[idx] = " " }
    }

    private func clearRow(_ row: Int, from col: Int) {
        guard row >= 0, row < Self.rowCount else { return }
        let start = row * Self.colCount + max(0, col), end = (row + 1) * Self.colCount
        if isPopOn { for i in start..<end { hidden[i] = " " } } else { for i in start..<end { displayed[i] = " " } }
    }

    private func rollUp(rows: Int) {
        let bottom = rollBaseRow, top = max(0, bottom - rows + 1)
        if top < bottom {
            for r in top..<bottom {
                let dst = r * Self.colCount, src = (r + 1) * Self.colCount
                for c in 0..<Self.colCount { displayed[dst + c] = displayed[src + c] }
            }
        }
        let base = bottom * Self.colCount
        for c in 0..<Self.colCount { displayed[base + c] = " " }
        cursorRow = bottom; cursorCol = 0
    }

    private func emitIfChanged() -> [Action] {
        var rendered = ""
        for r in 0..<Self.rowCount {
            let base = r * Self.colCount
            var lo = base, hi = base + Self.colCount - 1
            while lo <= hi && (displayed[lo] == " " || displayed[lo] == "\u{00A0}") { lo += 1 }
            guard lo <= hi else { continue }
            while hi >= lo && (displayed[hi] == " " || displayed[hi] == "\u{00A0}") { hi -= 1 }
            if !rendered.isEmpty { rendered.append("\n") }
            for i in lo...hi { rendered.append(displayed[i] == "\u{00A0}" ? " " : displayed[i]) }
        }
        guard rendered != lastRendered else { return [] }
        lastRendered = rendered
        return [rendered.isEmpty ? .clear : .display(rendered)]
    }

    private static let basicOverrides: [UInt8: Character] = [
        0x27: "\u{2019}", 0x2A: "á", 0x5C: "é", 0x5E: "í", 0x5F: "ó", 0x60: "ú",
        0x7B: "ç", 0x7C: "÷", 0x7D: "Ñ", 0x7E: "ñ", 0x7F: "█",
    ]
    static func basicChar(_ b: UInt8) -> Character {
        basicOverrides[b] ?? ((b >= 0x20 && b < 0x7F) ? Character(Unicode.Scalar(b)) : " ")
    }
    static let specialChars: [Character] = [
        "®", "°", "½", "¿", "™", "¢", "£", "♪", "à", "\u{00A0}", "è", "â", "ê", "î", "ô", "û",
    ]
    static let extendedFrSp: [Character] = [
        "Á", "É", "Ó", "Ú", "Ü", "ü", "´", "¡", "*", "‘", "-", "©", "℠", "·", "“", "”",
        "À", "Â", "Ç", "È", "Ê", "Ë", "ë", "Î", "Ï", "ï", "Ô", "Ù", "ù", "Û", "«", "»",
    ]
    static let extendedPtDeDa: [Character] = [
        "Ã", "ã", "Í", "Ì", "ì", "Ò", "ò", "Õ", "õ", "{", "}", "\\", "^", "_", "¦", "~",
        "Ä", "ä", "Ö", "ö", "ß", "¥", "¤", "│", "Å", "å", "Ø", "ø", "┌", "┐", "└", "┘",
    ]
    static let pacRows: [UInt8: (Int, Int)] = [
        0x11: (0, 1), 0x12: (2, 3), 0x15: (4, 5), 0x16: (6, 7),
        0x17: (8, 9), 0x10: (10, 10), 0x13: (11, 12), 0x14: (13, 14),
    ]
}
