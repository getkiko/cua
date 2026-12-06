import CryptoKit
import Darwin
import Foundation

/// The SSH key Lume itself uses to log in to the macOS accounts it made.
///
/// One ed25519 key per Lume install, made on first need and kept in
/// `<config dir>/guest-ssh` (directory 0700, key 0600). The offline setup puts
/// its public half into the new account's `authorized_keys`, so Lume never has
/// to know the account's password afterwards. Anyone who can read the private
/// key can log in to every VM this install made, so the file stays private.
struct GuestKey: Sendable {
    let directory: URL

    static var shared: GuestKey {
        GuestKey(directory: LumeLayout.current.configDir.appendingPathComponent("guest-ssh", isDirectory: true))
    }

    var privateKeyURL: URL { directory.appendingPathComponent("id_ed25519") }
    var publicKeyURL: URL { directory.appendingPathComponent("id_ed25519.pub") }

    static let comment = "lume-guest-access"

    enum KeyError: LocalizedError {
        case unreadable(String)
        var errorDescription: String? {
            switch self {
            case .unreadable(let path):
                return "The Lume guest SSH key at \(path) cannot be read; move it away so Lume can make a new one"
            }
        }
    }

    /// The private key file, when one exists.
    func existingPrivateKeyPath() -> String? {
        FileManager.default.fileExists(atPath: privateKeyURL.path) ? privateKeyURL.path : nil
    }

    /// The key's private file and its public `authorized_keys` line, made first if missing.
    func ensure() throws -> (privateKeyPath: String, publicLine: String) {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard chmod(directory.path, 0o700) == 0 else { throw KeyError.unreadable(directory.path) }

        if !fm.fileExists(atPath: privateKeyURL.path) {
            let key = Curve25519.Signing.PrivateKey()
            let text = Self.openSSHPrivateKey(key, comment: Self.comment)
            let temp = directory.appendingPathComponent(".new-\(UUID().uuidString)")
            guard fm.createFile(atPath: temp.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
            else { throw KeyError.unreadable(temp.path) }
            defer { try? fm.removeItem(at: temp) }
            // link() fails when another process made the key first; that key wins.
            if link(temp.path, privateKeyURL.path) != 0, errno != EEXIST {
                throw KeyError.unreadable(privateKeyURL.path)
            }
        }
        _ = chmod(privateKeyURL.path, 0o600)

        guard let text = try? String(contentsOf: privateKeyURL, encoding: .utf8),
              let parsed = Self.parse(text)
        else { throw KeyError.unreadable(privateKeyURL.path) }
        let line = Self.publicLine(publicKey: parsed.publicKey)
        // The .pub is for people; always rewritten so it matches the private key.
        try? Data((line + "\n").utf8).write(to: publicKeyURL)
        return (privateKeyURL.path, line)
    }

    // MARK: - OpenSSH format

    private static func string(_ data: Data) -> Data {
        var out = Data()
        var n = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &n) { out.append(contentsOf: $0) }
        out.append(data)
        return out
    }

    private static func publicBlob(_ publicKey: Data) -> Data {
        string(Data("ssh-ed25519".utf8)) + string(publicKey)
    }

    static func publicLine(publicKey: Data) -> String {
        "ssh-ed25519 \(publicBlob(publicKey).base64EncodedString()) \(comment)"
    }

    /// An unencrypted `-----BEGIN OPENSSH PRIVATE KEY-----` file.
    static func openSSHPrivateKey(_ key: Curve25519.Signing.PrivateKey, comment: String) -> String {
        let pub = key.publicKey.rawRepresentation
        var check = UInt32.random(in: 0...UInt32.max).bigEndian
        var inner = Data()
        withUnsafeBytes(of: &check) { inner.append(contentsOf: $0); inner.append(contentsOf: $0) }
        inner += string(Data("ssh-ed25519".utf8)) + string(pub)
        inner += string(key.rawRepresentation + pub) + string(Data(comment.utf8))
        var pad: UInt8 = 1
        while inner.count % 8 != 0 { inner.append(pad); pad += 1 }

        var blob = Data("openssh-key-v1\0".utf8)
        blob += string(Data("none".utf8)) + string(Data("none".utf8)) + string(Data())
        var one = UInt32(1).bigEndian
        withUnsafeBytes(of: &one) { blob.append(contentsOf: $0) }
        blob += string(publicBlob(pub)) + string(inner)

        let b64 = blob.base64EncodedString()
        var lines = ["-----BEGIN OPENSSH PRIVATE KEY-----"]
        var i = b64.startIndex
        while i < b64.endIndex {
            let j = b64.index(i, offsetBy: 70, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[i..<j]))
            i = j
        }
        lines.append("-----END OPENSSH PRIVATE KEY-----")
        return lines.joined(separator: "\n") + "\n"
    }

    /// The public key inside an unencrypted OpenSSH ed25519 private key file.
    static func parse(_ text: String) -> (publicKey: Data, seed: Data)? {
        let body = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let blob = Data(base64Encoded: body) else { return nil }
        var offset = 0
        func take(_ n: Int) -> Data? {
            guard n >= 0, offset + n <= blob.count else { return nil }
            defer { offset += n }
            return blob.subdata(in: offset..<offset + n)
        }
        func u32() -> Int? { take(4).map { $0.reduce(0) { $0 << 8 | Int($1) } } }
        func bytes() -> Data? { u32().flatMap { take($0) } }
        guard take(15) == Data("openssh-key-v1\0".utf8),
              bytes() == Data("none".utf8), bytes() == Data("none".utf8), bytes() != nil,
              u32() == 1, bytes() != nil, let priv = bytes()
        else { return nil }
        let innerData = priv
        var o2 = 0
        func take2(_ n: Int) -> Data? {
            guard n >= 0, o2 + n <= innerData.count else { return nil }
            defer { o2 += n }
            return innerData.subdata(in: o2..<o2 + n)
        }
        func u32b() -> Int? { take2(4).map { $0.reduce(0) { $0 << 8 | Int($1) } } }
        func bytes2() -> Data? { u32b().flatMap { take2($0) } }
        guard let c1 = u32b(), let c2 = u32b(), c1 == c2,
              bytes2() == Data("ssh-ed25519".utf8), let pub = bytes2(), pub.count == 32,
              let secret = bytes2(), secret.count == 64
        else { return nil }
        return (pub, secret.prefix(32))
    }
}

/// How Lume logs in to a guest it made: the account the VM's config remembers,
/// the Lume guest key, and a password only where one is actually known.
struct GuestLogin: Equatable, Sendable {
    let user: String
    let password: String?
    let keyPath: String?

    /// - Parameters:
    ///   - storedUser: `guestUser` of the VM's config; nil for VMs made before it was kept.
    ///   - user, password: what the caller gave, if anything.
    ///   - keyPath: the Lume guest key file, if there is one.
    /// The key is offered only for the stored account, the one it was installed for.
    /// The password defaults to `lume` for the `lume` account only (the old default).
    static func resolve(storedUser: String?, user: String?, password: String?, keyPath: String?) -> GuestLogin {
        let name = (user?.isEmpty == false ? user : nil) ?? storedUser ?? "lume"
        let key = (storedUser != nil && name == storedUser) ? keyPath : nil
        let pw = (password?.isEmpty == false ? password : nil) ?? (name == "lume" ? "lume" : nil)
        return GuestLogin(user: name, password: pw, keyPath: key)
    }

    static func resolve(config: VMConfig?, user: String? = nil, password: String? = nil) -> GuestLogin {
        resolve(
            storedUser: config?.guestUser, user: user, password: password,
            keyPath: GuestKey.shared.existingPrivateKeyPath())
    }

    func systemClient(host: String, port: UInt16 = 22) -> SystemSSHClient {
        SystemSSHClient(host: host, port: port, user: user, password: password, identityFile: keyPath)
    }

    func nioClient(host: String, port: UInt16 = 22, connectTimeout: TimeInterval = 30) -> SSHClient {
        let key = keyPath.flatMap { try? GuestSSH.loadPrivateKey(atPath: $0) }
        return SSHClient(
            host: host, port: port, user: user, password: password, privateKey: key,
            connectTimeout: connectTimeout)
    }
}
