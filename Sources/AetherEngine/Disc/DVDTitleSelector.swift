import Foundation

/// Groups DVD-Video content VOBs (`VTS_NN_1..9.VOB`) by title set, ordered largest-first.
enum DVDTitleSelector {
    static let vtsRange = 1...99 // audit NET-103

    static func enumerateTitleVOBGroups(_ files: [DiscFile]) -> [(vtsn: Int, vobs: [DiscFile])] {
        let parts = files.compactMap { f -> (title: Int, part: Int, file: DiscFile)? in
            guard let (t, p) = parseVOBName(f.name), p >= 1, vtsRange.contains(t) else { return nil }
            return (t, p, f)
        }
        return Dictionary(grouping: parts, by: \.title)
            .map { vtsn, ps in (vtsn: vtsn, vobs: ps.sorted { $0.part < $1.part }.map(\.file)) }
            .sorted { a, b in
                let sa = a.vobs.reduce(0) { $0 + $1.length }, sb = b.vobs.reduce(0) { $0 + $1.length }
                return sa != sb ? sa > sb : a.vtsn < b.vtsn
            }
    }

    static func selectMainTitleVOBs(_ files: [DiscFile]) -> [DiscFile] { enumerateTitleVOBGroups(files).first?.vobs ?? [] }

    static func parseVOBName(_ name: String) -> (title: Int, part: Int)? {
        let upper = name.uppercased()
        guard upper.hasPrefix("VTS_"), upper.hasSuffix(".VOB") else { return nil }
        let comps = upper.dropFirst(4).dropLast(4).split(separator: "_")
        guard comps.count == 2, let t = Int(comps[0]), let p = Int(comps[1]) else { return nil }
        return (t, p)
    }
}
