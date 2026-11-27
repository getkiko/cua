import CryptoKit
import Foundation
@preconcurrency import NIOSSH

/// How the clipboard bridge logs in to a macOS guest, when the caller knows
/// better than the defaults (`lume` / `lume`, the guest's DHCP address, port
/// 22): the account, and for a VM on a protected network the host and port
/// the host forwards to the guest's SSH, which its own address cannot be
/// reached at. Authentication is by key when there is one, then by password;
/// the password comes from the environment (`passwordVariable`), never from
/// the command line.
struct GuestSSH: Equatable, Sendable {
    /// The environment variable that holds the account's password.
    static let passwordVariable = "LUME_CLIPBOARD_SSH_PASSWORD"

    let user: String
    /// An unencrypted OpenSSH ed25519 private key file; tried first.
    let keyPath: String?
    /// The account's password, tried when there is no key or the key is refused.
    /// Defaults to `lume` for the `lume` account only.
    let password: String?
    /// Where the guest's SSH is; nil: the guest's address, port 22.
    let endpoint: (host: String, port: UInt16)?

    static func == (a: GuestSSH, b: GuestSSH) -> Bool {
        a.user == b.user && a.keyPath == b.keyPath && a.password == b.password
            && a.endpoint?.host == b.endpoint?.host && a.endpoint?.port == b.endpoint?.port
    }

    /// Parses `<host>:<port>`.
    static func parseEndpoint(_ value: String) -> (host: String, port: UInt16)? {
        guard let colon = value.lastIndex(of: ":"),
              let port = UInt16(value[value.index(after: colon)...]), port > 0
        else { return nil }
        let host = String(value[..<colon])
        return host.isEmpty ? nil : (host, port)
    }

    /// The password to offer: the one given, else `lume` for the lume account.
    static func effectivePassword(user: String, password: String?) -> String? {
        if let password, !password.isEmpty { return password }
        return user == "lume" ? "lume" : nil
    }

    func client(host: String, port: UInt16, connectTimeout: TimeInterval) throws -> SSHClient {
        // An unreadable key is not fatal when a password can still log in.
        let key = keyPath.flatMap { try? Self.loadPrivateKey(atPath: $0) }
        let pw = Self.effectivePassword(user: user, password: password)
        if key == nil, pw == nil { throw SSHError.authenticationFailed }
        return SSHClient(
            host: host, port: port, user: user,
            password: pw, privateKey: key,
            connectTimeout: connectTimeout)
    }

    /// Reads an unencrypted OpenSSH ed25519 private key (the file Kiko Space
    /// makes: `-----BEGIN OPENSSH PRIVATE KEY-----`).
    static func loadPrivateKey(atPath path: String) throws -> NIOSSHPrivateKey {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let body = text.split(separator: "\n")
            .filter { !$0.hasPrefix("-----") }.joined()
        guard let blob = Data(base64Encoded: body) else { throw SSHError.authenticationFailed }
        var reader = Reader(blob)
        guard reader.take(15) == Data("openssh-key-v1\0".utf8),
              reader.string() == "none",  // cipher
              reader.string() == "none",  // kdf
              reader.bytes() != nil,  // kdf options
              reader.uint32() == 1,  // one key
              reader.bytes() != nil,  // public key
              let privateBlock = reader.bytes()
        else { throw SSHError.authenticationFailed }
        var inner = Reader(privateBlock)
        guard let check1 = inner.uint32(), let check2 = inner.uint32(), check1 == check2,
              inner.string() == "ssh-ed25519",
              inner.bytes() != nil,  // public key
              let secret = inner.bytes(), secret.count == 64
        else { throw SSHError.authenticationFailed }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret.prefix(32))
        return NIOSSHPrivateKey(ed25519Key: key)
    }

    private struct Reader {
        private let data: Data
        private var offset: Int

        init(_ data: Data) {
            self.data = Data(data)
            self.offset = 0
        }

        mutating func take(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= data.count else { return nil }
            defer { offset += count }
            return data.subdata(in: offset..<offset + count)
        }

        mutating func uint32() -> UInt32? {
            guard let b = take(4) else { return nil }
            return b.reduce(0) { $0 << 8 | UInt32($1) }
        }

        mutating func bytes() -> Data? {
            guard let n = uint32() else { return nil }
            return take(Int(n))
        }

        mutating func string() -> String? {
            bytes().flatMap { String(data: $0, encoding: .utf8) }
        }
    }
}
