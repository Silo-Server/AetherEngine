import Foundation

/// AE#860: detects extensionless disc images from `Content-Type` or sector-16 volume signatures, and caches confirmed URLs.
enum DiscImageMediaType {
    static let mediaTypes: Set<String> = [
        "application/x-iso9660-image", "application/x-cd-image",
        "application/vnd.efi.iso", "application/x-udf-image", "application/x-raw-disk-image",
    ]
    static let volumeSignatureOffset = 16 * 2048 + 1
    static let volumeSignatureEnd = volumeSignatureOffset + 5
    private static let volumeSignatures: Set<[UInt8]> = Set(["CD001", "BEA01", "NSR02", "NSR03"].map { Array($0.utf8) })

    static func isDiscImage(contentType: String?) -> Bool { essence(of: contentType).map(mediaTypes.contains) ?? false }
    static func isGeneric(contentType: String?) -> Bool { essence(of: contentType) == "application/octet-stream" }

    private static func essence(of contentType: String?) -> String? {
        contentType?.split(separator: ";", omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    static func bodyCarriesVolumeSignature(_ prefix: [UInt8]) -> Bool {
        prefix.count >= volumeSignatureEnd && volumeSignatures.contains(Array(prefix[volumeSignatureOffset..<volumeSignatureEnd]))
    }

    static func suggestsDiscImage(contentType: String?, prefix: [UInt8]) -> Bool {
        isDiscImage(contentType: contentType) || (isGeneric(contentType: contentType) && bodyCarriesVolumeSignature(prefix))
    }

    private static let knownLock = NSLock()
    nonisolated(unsafe) private static var known: [URL] = []

    static func isKnownDiscImage(_ url: URL) -> Bool { knownLock.withLock { known.contains(url) } }

    static func noteDiscImage(_ url: URL) {
        knownLock.withLock {
            known.removeAll { $0 == url }; known.append(url)
            if known.count > 32 { known.removeFirst() }
        }
    }

    static func forgetDiscImage(_ url: URL) { knownLock.withLock { known.removeAll { $0 == url } } }
}
