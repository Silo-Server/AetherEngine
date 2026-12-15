import Foundation

/// Packet store abstraction (`SoftwarePacketDiskFIFO` or `SoftwarePacketMemoryFIFO`).
protocol SoftwarePacketStore: AnyObject, Sendable {
    var snapshot: SoftwarePacketDiskFIFO.Snapshot { get }
    var retainsConsumedPackets: Bool { get }
    @discardableResult func append(_ data: Data) throws -> SoftwarePacketDiskFIFO.Cursor
    func pop() throws -> Data?
    @discardableResult func append(encoding packet: SoftwareStoredPacket) throws -> SoftwarePacketDiskFIFO.Cursor
    func popRecord<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T?
    func popPacket() throws -> SoftwareStoredPacket?
    func restore(to cursor: SoftwarePacketDiskFIFO.Cursor) throws
    func readHistory(from cursor: SoftwarePacketDiskFIFO.Cursor, visit: (Data) throws -> Bool) throws
    func trimConsumed(toByteBudget budget: Int) throws
    func reset() throws
    func close() throws
    func evictPurgedHistory() -> Bool
}

extension SoftwarePacketStore {
    func evictPurgedHistory() -> Bool { false }
    @discardableResult func append(encoding packet: SoftwareStoredPacket) throws -> SoftwarePacketDiskFIFO.Cursor { try append(packet.encoded()) }
    func popRecord<T>(_ body: (UnsafeRawBufferPointer) throws -> T) throws -> T? { guard let data = try pop() else { return nil }; return try data.withUnsafeBytes(body) }
    func popPacket() throws -> SoftwareStoredPacket? {
        try popRecord {
            #if canImport(AetherLibavcodec)
            try SoftwareStoredPacket.decodeForDecoder($0)
            #else
            try SoftwareStoredPacket.decode($0)
            #endif
        }
    }
}

extension SoftwarePacketDiskFIFO: SoftwarePacketStore {
    @discardableResult func append(encoding packet: SoftwareStoredPacket) throws -> Cursor { try packet.writeEncoded { try appendParts($0, $1, $2, $3) } }
    #if canImport(AetherLibavcodec)
    func popPacket() throws -> SoftwareStoredPacket? { try popReader { try SoftwareStoredPacket.decodeForDecoder(recordLength: $0, readAt: $1) } }
    #endif
}
