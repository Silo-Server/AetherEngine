import Foundation
import os

/// Strips credentials at the `EngineLog` funnel (named keys, auth schemes, base64url JSON payloads,
/// URL userinfo, Xtream paths, percent-encoded layers, and host-registered secrets).
/// Scans contiguous UTF-8 storage directly and allocates only when a span matches.
enum LogRedaction {
    static let placeholder = "<redacted>"
    static let minimumSecretLength = 4
    private static let percent = UInt8(ascii: "%"), space = UInt8(ascii: " ")
    private static let maxDepth = 4, minEncoded = 12, maxEncoded = 16 * 1024
    private static let minSchemeCred = 16, minNamedSchemeCred = 6
    private static let placeholderBytes = Array(placeholder.utf8)
    private static let optionalPrefix = Array("Optional(".utf8), cookieBytes = Array("cookie".utf8)
    private static let setPrefixBytes = Array("set-".utf8), authorizationBytes = Array("authorization".utf8)
    private static let authSchemes: [[UInt8]] = ["bearer", "basic"].map { Array($0.utf8) }
    private static let keys: [[UInt8]] = [
        "x-mediabrowser-token", "x-emby-token", "access_token", "accesstoken", "refreshtoken",
        "sessiontoken", "auth_token", "authtoken", "connect.sid", "session_id", "sessionid",
        "signature", "password", "api_key", "api-key", "apikey", "passwd", "secret", "cookie", "token", "pwd",
    ].map { Array($0.utf8) }
    private static let flagPrefixes: [[UInt8]] = [
        "has", "have", "had", "is", "was", "are", "needs", "need", "can", "should", "will", "does", "did",
    ].map { Array($0.utf8) }
    private static let xtreamLayouts: [(prefix: [UInt8], minSeg: Int, maxSeg: Int)] = [
        ("/live/", 1, 1), ("/movie/", 1, 1), ("/series/", 1, 1), ("/timeshift/", 1, 1), ("/hls/", 0, 0), ("/hlsr/", 0, 2),
    ].map { (Array($0.0.utf8), $0.1, $0.2) }

    // Byte classification tables: flags bitmask + hex nibble + base64 sextet.
    private static let fAlphaNum: UInt8 = 1 << 0, fBase64URL: UInt8 = 1 << 1, fToken68: UInt8 = 1 << 2
    private static let fValTerm: UInt8 = 1 << 3, fSoftTerm: UInt8 = 1 << 4, fPathTerm: UInt8 = 1 << 5
    private static let fAuthTerm: UInt8 = 1 << 6, fKeyInit: UInt8 = 1 << 7

    private static let tables: (flags: [UInt8], hex: [UInt8], sextet: [UInt8]) = {
        var f = [UInt8](repeating: 0, count: 256), h = [UInt8](repeating: 0xFF, count: 256), s = [UInt8](repeating: 0xFF, count: 256)
        func mark(_ chars: String, _ bit: UInt8) { for b in chars.utf8 { f[Int(b)] |= bit } }
        for b in UInt8(ascii: "a")...UInt8(ascii: "z") { f[Int(b)] |= fAlphaNum | fBase64URL | fToken68; s[Int(b)] = b - 97 + 26 }
        for b in UInt8(ascii: "A")...UInt8(ascii: "Z") { f[Int(b)] |= fAlphaNum | fBase64URL | fToken68; s[Int(b)] = b - 65 }
        for b in UInt8(ascii: "0")...UInt8(ascii: "9") { f[Int(b)] |= fAlphaNum | fBase64URL | fToken68; h[Int(b)] = b - 48; s[Int(b)] = b - 48 + 52 }
        for b in UInt8(ascii: "a")...UInt8(ascii: "f") { h[Int(b)] = b - 97 + 10 }
        for b in UInt8(ascii: "A")...UInt8(ascii: "F") { h[Int(b)] = b - 65 + 10 }
        s[Int(UInt8(ascii: "-"))] = 62; s[Int(UInt8(ascii: "+"))] = 62; s[Int(UInt8(ascii: "_"))] = 63; s[Int(UInt8(ascii: "/"))] = 63
        mark("-_", fBase64URL | fToken68); mark(".~+/=", fToken68)
        mark("&;,)>:\"' \t\n\r", fValTerm); mark(":;,)>", fSoftTerm)
        mark("?#\"> \t\n\r", fPathTerm); mark("/?#\"',)> \t\n\r", fAuthTerm)
        for key in keys { f[Int(key[0])] |= fKeyInit }
        return (f, h, s)
    }()

    @inline(__always) private static func has(_ b: UInt8, _ flag: UInt8) -> Bool { (tables.flags[Int(b)] & flag) != 0 }
    @inline(__always) private static func lower(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? b | 0x20 : b }
    @inline(__always) private static func isBlank(_ b: UInt8) -> Bool { b == space || b == 0x09 }

    // Registered secrets (pre-sorted longest-first on mutation under unfair lock).
    private struct SecretEntry: Sendable { var bytes: [UInt8]; var registrations: Int }
    private struct SecretsState: Sendable { var entries: [String: SecretEntry] = [:]; var sorted: [[UInt8]] = [] }
    private static let secretsLock = OSAllocatedUnfairLock(initialState: SecretsState())

    @discardableResult
    static func register(_ secret: String) -> Bool {
        let forms = literalForms(of: secret)
        guard !forms.isEmpty else { return false }
        secretsLock.withLock { s in
            for f in forms { s.entries[f] = SecretEntry(bytes: Array(f.utf8), registrations: (s.entries[f]?.registrations ?? 0) + 1) }
            s.sorted = s.entries.values.map(\.bytes).sorted { $0.count > $1.count }
        }
        return true
    }

    static func unregister(_ secret: String) {
        let forms = literalForms(of: secret)
        guard !forms.isEmpty else { return }
        secretsLock.withLock { s in
            var changed = false
            for f in forms {
                guard let e = s.entries[f] else { continue }
                s.entries[f] = e.registrations > 1 ? SecretEntry(bytes: e.bytes, registrations: e.registrations - 1) : nil
                changed = true
            }
            if changed { s.sorted = s.entries.isEmpty ? [] : s.entries.values.map(\.bytes).sorted { $0.count > $1.count } }
        }
    }

    static func isRegistered(_ secret: String) -> Bool { secretsLock.withLock { $0.entries[secret] != nil } }

    private static func literalForms(of secret: String) -> Set<String> {
        guard secret.utf8.count >= minimumSecretLength else { return [] }
        var forms: Set<String> = [secret]
        if let e = secret.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) { forms.insert(e) }
        if let e = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics) { forms.insert(e) }
        return forms
    }

    static func redact(_ line: String) -> String {
        let secrets = secretsLock.withLock(\.sorted)
        return line.utf8.withContiguousStorageIfAvailable { redactBuffer(line, $0, secrets) }
            ?? Array(line.utf8).withUnsafeBufferPointer { redactBuffer(line, $0, secrets) }
    }

    private static func redactBuffer(_ line: String, _ bytes: UnsafeBufferPointer<UInt8>, _ secrets: [[UInt8]]) -> String {
        guard !bytes.isEmpty else { return line }
        guard let view = decodeIfEscaped(bytes) else {
            var out: [UInt8]?, copied = 0, i = 0
            while i < bytes.count {
                guard let span = match(in: bytes, at: i, secrets: secrets, keys: true) else { i += 1; continue }
                if out == nil { out = []; out?.reserveCapacity(bytes.count) }
                out?.append(contentsOf: bytes[copied ..< span.lowerBound]); out?.append(contentsOf: placeholderBytes)
                copied = span.upperBound; i = span.upperBound
            }
            guard var out else { return line }
            out.append(contentsOf: bytes[copied...])
            return String(decoding: out, as: UTF8.self)
        }
        // Audit SUB-104: percent-encoded nested URLs hide nameless shapes; scan raw + decoded once.
        var spans: [Range<Int>] = [], i = 0
        while i < bytes.count {
            if let s = match(in: bytes, at: i, secrets: secrets, keys: true) { spans.append(s); i = s.upperBound } else { i += 1 }
        }
        view.decoded.withUnsafeBufferPointer { dec in
            var j = 0
            while j < dec.count {
                if let s = match(in: dec, at: j, secrets: secrets, keys: false) {
                    spans.append(view.rawStart[s.lowerBound] ..< view.rawStart[s.upperBound]); j = s.upperBound
                } else { j += 1 }
            }
        }
        guard !spans.isEmpty else { return line }
        spans.sort { $0.lowerBound < $1.lowerBound }
        var out: [UInt8] = []; out.reserveCapacity(bytes.count)
        var copied = 0, cur = spans[0]
        for s in spans.dropFirst() {
            if s.lowerBound <= cur.upperBound { cur = cur.lowerBound ..< max(cur.upperBound, s.upperBound); continue }
            out.append(contentsOf: bytes[copied ..< cur.lowerBound]); out.append(contentsOf: placeholderBytes)
            copied = cur.upperBound; cur = s
        }
        out.append(contentsOf: bytes[copied ..< cur.lowerBound]); out.append(contentsOf: placeholderBytes)
        out.append(contentsOf: bytes[cur.upperBound...])
        return String(decoding: out, as: UTF8.self)
    }

    private static func decodeIfEscaped(_ bytes: UnsafeBufferPointer<UInt8>) -> (decoded: [UInt8], rawStart: [Int])? {
        guard bytes.count >= 3, let base = bytes.baseAddress, memchr(base, Int32(percent), bytes.count) != nil else { return nil }
        var found = false, k = 0
        while k + 2 < bytes.count {
            if bytes[k] == percent, tables.hex[Int(bytes[k + 1])] != 0xFF, tables.hex[Int(bytes[k + 2])] != 0xFF { found = true; break }
            k += 1
        }
        guard found else { return nil }
        var decoded: [UInt8] = [], rawStart: [Int] = [], i = 0
        decoded.reserveCapacity(bytes.count); rawStart.reserveCapacity(bytes.count + 1)
        while i < bytes.count { let c = logicalByte(in: bytes, at: i); decoded.append(c.byte); rawStart.append(i); i += c.width }
        rawStart.append(bytes.count)
        return (decoded, rawStart)
    }

    @inline(__always)
    private static func match(in bytes: UnsafeBufferPointer<UInt8>, at index: Int, secrets: [[UInt8]], keys: Bool) -> Range<Int>? {
        let keyed = keys ? matchedKeyLength(in: bytes, at: index).flatMap { valueRange(in: bytes, keyStart: index, keyEnd: index + $0) } : nil
        guard var span = keyed ?? authorizationSchemeRange(in: bytes, at: index) ?? encodedPayloadRange(in: bytes, at: index)
            ?? userInfoSecretRange(in: bytes, at: index) ?? xtreamPathSecretRange(in: bytes, at: index) else {
            return secrets.isEmpty ? nil : registeredSecretRange(in: bytes, at: index, secrets: secrets)
        }
        if !secrets.isEmpty {
            var k = index
            while k < span.upperBound {
                if let s = registeredSecretRange(in: bytes, at: k, secrets: secrets) {
                    span = min(span.lowerBound, k) ..< max(span.upperBound, s.upperBound)
                }
                k += 1
            }
        }
        return span
    }

    private static func matchedKeyLength(in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Int? {
        guard has(lower(logicalByte(in: bytes, at: index).byte), fKeyInit) else { return nil }
        if precededByWordCharacter(bytes, at: index), !startsCamelCaseWord(bytes, at: index) { return nil }
        for key in keys {
            var j = index, ok = true
            for kb in key {
                guard j < bytes.count else { ok = false; break }
                let c = logicalByte(in: bytes, at: j)
                guard lower(c.byte) == kb else { ok = false; break }
                j += c.width
            }
            if ok { return j - index }
        }
        return nil
    }

    private static func startsCamelCaseWord(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Bool {
        guard index > 0, bytes[index] >= 65, bytes[index] <= 90, bytes[index - 1] >= 97, bytes[index - 1] <= 122 else { return false }
        var start = index
        while start > 0, bytes[start - 1] >= 97, bytes[start - 1] <= 122 { start -= 1 }
        let len = index - start
        for p in flagPrefixes where p.count == len && hasPrefix(p, in: bytes, at: start) { return false }
        return true
    }

    private static func valueRange(in bytes: UnsafeBufferPointer<UInt8>, keyStart: Int, keyEnd: Int) -> Range<Int>? {
        var i = keyEnd
        if keyStart > 0, bytes[keyStart - 1] == UInt8(ascii: "\"") || bytes[keyStart - 1] == UInt8(ascii: "'"),
           i < bytes.count, bytes[i] == bytes[keyStart - 1] { i += 1 }
        while i < bytes.count, case let c = logicalByte(in: bytes, at: i), c.byte == space { i += c.width }
        guard i < bytes.count else { return nil }
        let sep = logicalByte(in: bytes, at: i)
        guard sep.byte == UInt8(ascii: "=") || sep.byte == UInt8(ascii: ":") else { return nil }
        let isHeader = sep.byte == UInt8(ascii: ":"), depth = sep.depth
        i += sep.width
        var afterSpaces = i
        while afterSpaces < bytes.count, case let c = logicalByte(in: bytes, at: afterSpaces), c.byte == space { afterSpaces += c.width }
        if afterSpaces + optionalPrefix.count < bytes.count, hasPrefix(optionalPrefix, in: bytes, at: afterSpaces) { afterSpaces += optionalPrefix.count }
        var quote: UInt8?
        if afterSpaces < bytes.count, case let c = logicalByte(in: bytes, at: afterSpaces),
           c.depth <= depth, c.byte == UInt8(ascii: "\"") || c.byte == UInt8(ascii: "'") { quote = c.byte; i = afterSpaces + c.width }
        else if isHeader { i = afterSpaces }
        let start = i
        let isCookie = isHeader && quote == nil && keyEnd - keyStart == cookieBytes.count
            && hasCI(cookieBytes, in: bytes, at: keyStart)
            && !(keyStart >= setPrefixBytes.count && hasCI(setPrefixBytes, in: bytes, at: keyStart - setPrefixBytes.count))
        while i < bytes.count {
            let c = logicalByte(in: bytes, at: i)
            if c.depth <= depth {
                if quote != nil, c.byte == UInt8(ascii: "\\") {
                    let next = i + c.width; i = next < bytes.count ? next + logicalByte(in: bytes, at: next).width : next; continue
                }
                if let quote, c.byte == quote { break }
                if isCookie { if c.byte == 0x0A || c.byte == 0x0D { break } }
                else if quote == nil, has(c.byte, fValTerm),
                        isHeader || !has(c.byte, fSoftTerm) || i + c.width >= bytes.count || has(logicalByte(in: bytes, at: i + c.width).byte, fValTerm) { break }
            }
            i += c.width
        }
        return start < i ? start ..< i : nil
    }

    @inline(__always)
    private static func logicalByte(in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> (byte: UInt8, width: Int, depth: Int) {
        let raw = bytes[index]
        guard raw == percent, index + 2 < bytes.count else { return (raw, 1, 0) }
        let hi = tables.hex[Int(bytes[index + 1])], lo = tables.hex[Int(bytes[index + 2])]
        guard hi != 0xFF, lo != 0xFF else { return (raw, 1, 0) }
        var value = (hi << 4) | lo, width = 3, depth = 1
        while value == percent, depth < maxDepth, index + width + 1 < bytes.count {
            let nHi = tables.hex[Int(bytes[index + width])], nLo = tables.hex[Int(bytes[index + width + 1])]
            guard nHi != 0xFF, nLo != 0xFF else { break }
            value = (nHi << 4) | nLo; width += 2; depth += 1
        }
        return (value, width, depth)
    }

    private static func precededByWordCharacter(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Bool {
        guard index > 0, has(bytes[index - 1], fAlphaNum) else { return false }
        guard index >= 3 else { return true }
        let hi = tables.hex[Int(bytes[index - 2])], lo = tables.hex[Int(bytes[index - 1])]
        guard hi != 0xFF, lo != 0xFF else { return true }
        var k = index - 3, layers = 1
        while bytes[k] != percent {
            guard layers < maxDepth, k >= 2, bytes[k - 1] == UInt8(ascii: "2"), bytes[k] == UInt8(ascii: "5") else { return true }
            k -= 2; layers += 1
        }
        return has((hi << 4) | lo, fAlphaNum)
    }

    private static func userInfoSecretRange(in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Range<Int>? {
        guard index + 3 <= bytes.count, bytes[index] == UInt8(ascii: ":"),
              bytes[index + 1] == UInt8(ascii: "/"), bytes[index + 2] == UInt8(ascii: "/") else { return nil }
        let start = index + 3; var i = start, colon: Int?, lastAt: Int?
        while i < bytes.count, !has(bytes[i], fAuthTerm) {
            if bytes[i] == UInt8(ascii: "@") { lastAt = i }
            if bytes[i] == UInt8(ascii: ":"), colon == nil, lastAt == nil { colon = i }
            i += 1
        }
        guard let at = lastAt else { return nil }
        let secretStart = colon.map { $0 + 1 } ?? start
        return secretStart < at ? secretStart ..< at : nil
    }

    private static func registeredSecretRange(in bytes: UnsafeBufferPointer<UInt8>, at index: Int, secrets: [[UInt8]]) -> Range<Int>? {
        let first = bytes[index]
        for s in secrets where first == s[0] && hasPrefix(s, in: bytes, at: index) { return index ..< index + s.count }
        return nil
    }

    private static func xtreamPathSecretRange(in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Range<Int>? {
        guard bytes[index] == UInt8(ascii: "/") else { return nil }
        for layout in xtreamLayouts where hasPrefix(layout.prefix, in: bytes, at: index) {
            var segs: [Range<Int>] = [], i = index + layout.prefix.count; let needed = layout.maxSeg + 2
            while segs.count < needed {
                let start = i
                while i < bytes.count, bytes[i] != UInt8(ascii: "/"), !has(bytes[i], fPathTerm) { i += 1 }
                guard i > start else { break }
                segs.append(start ..< i)
                guard i < bytes.count, bytes[i] == UInt8(ascii: "/") else { break }
                i += 1
            }
            if segs.count >= needed { return segs[layout.minSeg].lowerBound ..< segs[layout.maxSeg].upperBound }
        }
        return nil
    }

    private static func encodedPayloadRange(in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Range<Int>? {
        guard bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "W") else { return nil }
        if index > 0, has(bytes[index - 1], fAlphaNum) { return nil }
        guard startsLikeJSON(bytes, at: index) else { return nil }
        var end = index; let limit = min(bytes.count, index + maxEncoded + 1)
        while end < limit, has(bytes[end], fBase64URL) { end += 1 }
        guard end - index >= minEncoded, end - index <= maxEncoded, decodesToJSON(bytes, range: index ..< end) else { return nil }
        var ext = end
        while ext < bytes.count, bytes[ext] == UInt8(ascii: ".") {
            var run = ext + 1; while run < bytes.count, has(bytes[run], fBase64URL) { run += 1 }
            guard run > ext + 1 else { break }; ext = run
        }
        return index ..< ext
    }

    static func startsLikeJSON(_ bytes: [UInt8], at index: Int) -> Bool { bytes.withUnsafeBufferPointer { startsLikeJSON($0, at: index) } }

    private static func startsLikeJSON(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Bool {
        guard index + 2 < bytes.count else { return false }
        let a = tables.sextet[Int(bytes[index])], b = tables.sextet[Int(bytes[index + 1])], c = tables.sextet[Int(bytes[index + 2])]
        guard a != 0xFF, b != 0xFF, c != 0xFF else { return false }
        let first = (a << 2) | (b >> 4), second = ((b & 0x0F) << 4) | (c >> 2)
        let ws = second == 0x20 || second == 0x09 || second == 0x0A || second == 0x0D
        if first == UInt8(ascii: "{") { return ws || second == UInt8(ascii: "\"") || second == UInt8(ascii: "}") }
        if first == UInt8(ascii: "[") {
            return ws || second == UInt8(ascii: "\"") || second == UInt8(ascii: "[") || second == UInt8(ascii: "{")
                || second == UInt8(ascii: "]") || second == UInt8(ascii: "-") || (second >= 48 && second <= 57)
                || second == UInt8(ascii: "t") || second == UInt8(ascii: "f") || second == UInt8(ascii: "n")
        }
        return false
    }

    private static func decodesToJSON(_ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> Bool {
        let pad = (4 - range.count % 4) % 4
        var std = Data(capacity: range.count + pad)
        for i in range { let b = bytes[i]; std.append(b == UInt8(ascii: "-") ? UInt8(ascii: "+") : (b == UInt8(ascii: "_") ? UInt8(ascii: "/") : b)) }
        for _ in 0..<pad { std.append(UInt8(ascii: "=")) }
        guard let decoded = Data(base64Encoded: std) else { return false }
        return (try? JSONSerialization.jsonObject(with: decoded)) != nil
    }

    private static func authorizationSchemeRange(in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Range<Int>? {
        guard lower(bytes[index]) == UInt8(ascii: "b") else { return nil }
        if index > 0, has(bytes[index - 1], fAlphaNum) { return nil }
        for scheme in authSchemes where index + scheme.count < bytes.count && hasCI(scheme, in: bytes, at: index) {
            var i = index + scheme.count; guard isBlank(bytes[i]) else { continue }
            while i < bytes.count, isBlank(bytes[i]) { i += 1 }
            let start = i; while i < bytes.count, has(bytes[i], fToken68) { i += 1 }
            if i - start >= minSchemeCred { return start ..< i }
            if i - start >= minNamedSchemeCred {
                var k = index
                while k > 0, isBlank(bytes[k - 1]) || bytes[k - 1] == UInt8(ascii: ":") || bytes[k - 1] == UInt8(ascii: "=")
                        || bytes[k - 1] == UInt8(ascii: "\"") || bytes[k - 1] == UInt8(ascii: "'") { k -= 1 }
                if k >= authorizationBytes.count && hasCI(authorizationBytes, in: bytes, at: k - authorizationBytes.count) { return start ..< i }
            }
        }
        return nil
    }

    @inline(__always) private static func hasPrefix(_ p: [UInt8], in b: UnsafeBufferPointer<UInt8>, at i: Int) -> Bool {
        guard i + p.count <= b.count else { return false }
        for o in 0..<p.count where b[i + o] != p[o] { return false }
        return true
    }

    @inline(__always) private static func hasCI(_ p: [UInt8], in b: UnsafeBufferPointer<UInt8>, at i: Int) -> Bool {
        guard i + p.count <= b.count else { return false }
        for o in 0..<p.count where lower(b[i + o]) != p[o] { return false }
        return true
    }
}
