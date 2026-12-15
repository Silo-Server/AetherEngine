import Foundation
import SMBClient

/// A read-only SMB2/3 byte source over one share + file path backed by pure-Swift `SMBClient` (`NWConnection`).
public final class SMBConnection: ByteRangeSource, @unchecked Sendable {
    public struct SMBError: Error, CustomStringConvertible, LocalizedError {
        public let message: String
        public var description: String { "SMB: \(message)" }
        public var errorDescription: String? { description }
    }

    private let client: SMBClient
    private let reader: FileReader
    public let byteSize: Int64

    private init(client: SMBClient, reader: FileReader, byteSize: Int64) {
        self.client = client; self.reader = reader; self.byteSize = byteSize
    }

    /// Connect, authenticate (NTLMv2 / guest / anonymous), tree-connect to `share`, open `path` read-only,
    /// and stat it for its size. `server` is e.g. `smb://host` or `smb://host:445`.
    public static func connect(
        server: URL, share: String, path: String,
        user: String, password: String, domain: String = ""
    ) async throws -> SMBConnection {
        guard let host = server.host, !host.isEmpty else {
            throw SMBError(message: "no host in \(server.absoluteString)")
        }
        let client = server.port.map { SMBClient(host: host, port: $0) } ?? SMBClient(host: host)
        let account = user.isEmpty ? nil : user
        let secret = password.isEmpty ? nil : password
        let realm = domain.isEmpty ? nil : domain
        do {
            do { try await client.login(username: account ?? "guest", password: secret, domain: realm) }
            catch where account == nil { try await client.login(username: nil, password: nil) }
            try await client.connectShare(share)
            let reader = client.fileReader(path: path)
            let size = try await reader.fileSize
            guard size > 0 else {
                throw SMBError(message: "SMB file has zero size or could not be stat'd: \(path)")
            }
            return SMBConnection(client: client, reader: reader, byteSize: Int64(size))
        } catch {
            client.session.disconnect()
            throw error
        }
    }

    public func read(at offset: Int64, length: Int) async throws -> Data {
        guard length > 0, offset >= 0, offset < byteSize else { return Data() }
        let upper = min(offset &+ Int64(length), byteSize)
        return try await reader.read(offset: UInt64(offset), length: UInt32(truncatingIfNeeded: upper - offset))
    }

    public func close() {
        let reader = self.reader, client = self.client
        Task {
            try? await reader.close()
            _ = try? await client.logoff()
            client.session.disconnect()
        }
    }
}
