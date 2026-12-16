import Foundation

enum LanguageMatchKind { case audio, subtitle }

/// Parsed BCP-47/ISO-639 language tag split by shape without ICU script expansion (#590).
struct LanguageTag: Equatable {
    let canonical: String
    let script: String?
    let region: String?

    init?(_ raw: String?) {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let subtags = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        guard let primary = subtags.first, let canonical = Self.canonicalPrimary(primary) else { return nil }
        self.canonical = canonical
        var script: String?, region: String?
        for subtag in subtags.dropFirst() {
            if script == nil, subtag.count == 4, subtag.allSatisfy({ $0.isASCII && $0.isLetter }) {
                script = subtag
            } else if region == nil,
                      (subtag.count == 2 && subtag.allSatisfy { $0.isASCII && $0.isLetter })
                        || (subtag.count == 3 && subtag.allSatisfy { $0.isASCII && $0.isNumber }) {
                region = subtag
            }
        }
        self.region = region
        self.script = script ?? (canonical == "zho" ? Self.chineseScriptByRegion[region ?? ""] : nil)
    }

    private static let chineseScriptByRegion: [String: String] = [
        "cn": "hans", "sg": "hans", "tw": "hant", "hk": "hant", "mo": "hant",
    ]

    static func canonicalPrimary(_ primary: String) -> String? {
        AudioLanguageMap.iso639_2T(forSourceLanguage: primary) ?? synonymCanonical[primary]
    }

    private static let synonymCanonical: [String: String] = {
        var map: [String: String] = [:]
        for set in AetherEngine.languageSynonyms {
            guard let code = set.sorted().lazy
                .compactMap({ AudioLanguageMap.iso639_2T(forSourceLanguage: $0) }).first else { continue }
            for member in set { map[member] = code }
        }
        return map
    }()
}

extension AetherEngine {

    nonisolated static func languageMatchRank(_ trackLanguage: String?, _ preferred: String, kind: LanguageMatchKind) -> Int? {
        guard let track = LanguageTag(trackLanguage), let want = LanguageTag(preferred),
              track.canonical == want.canonical else { return nil }
        let scriptRank = axisRank(track.script, want.script)
        if kind == .subtitle, scriptRank == 2 { return nil }
        return scriptRank * 3 + axisRank(track.region, want.region)
    }

    nonisolated private static func axisRank(_ lhs: String?, _ rhs: String?) -> Int {
        switch (lhs, rhs) {
        case (nil, nil): 0
        case let (l?, r?): l == r ? 0 : 2
        default: 1
        }
    }

    nonisolated static func bestLanguageMatchIndex(
        languages: [String?], preferredLanguages: [String],
        kind: LanguageMatchKind, secondaryRank: ((Int) -> Int)? = nil
    ) -> Int? {
        for preferred in preferredLanguages {
            let ranked = languages.indices.compactMap { index -> (index: Int, rank: Int, tie: Int)? in
                guard let rank = languageMatchRank(languages[index], preferred, kind: kind) else { return nil }
                return (index, rank, secondaryRank?(index) ?? 0)
            }
            if let best = ranked.min(by: { ($0.rank, $0.tie) < ($1.rank, $1.tie) }) { return best.index }
        }
        return nil
    }
}
