import Foundation
import Testing

@testable import lume

private func tempDir() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("lume-guest-\(UUID().uuidString)", isDirectory: true)
}

private func mode(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

// MARK: - Reserved names

@Test("account names macOS already uses are refused, and so are names starting with an underscore")
func reservedAccountNames() {
    for name in ["root", "daemon", "nobody", "admin", "staff", "wheel", "everyone", "operator",
                 "tty", "kmem", "sys", "nogroup", "mail", "certusers", "guest", "_www", "_kiko"] {
        #expect(throws: UnattendedConfigError.self, "\(name)") {
            try UnattendedAccount(name: name, password: "x").validate()
        }
    }
    for name in ["lume", "zi", "kiko", "admin2", "my-user"] {
        #expect(throws: Never.self, "\(name)") {
            try UnattendedAccount(name: name, password: "x").validate()
        }
    }
    do {
        try UnattendedAccount(name: "root", password: "x").validate()
    } catch {
        #expect(error.localizedDescription.contains("root"))
    }
}

// MARK: - Stored account

@Test("the VM config keeps the account name, and stays unchanged without one")
func guestUserInConfig() throws {
    var config = try VMConfig(os: "macOS", display: "1024x768")
    let plain = try JSONEncoder().encode(config)
    #expect(!String(decoding: plain, as: UTF8.self).contains("guestUser"))
    #expect(try JSONDecoder().decode(VMConfig.self, from: plain).guestUser == nil)

    config.guestUser = "zi"
    let data = try JSONEncoder().encode(config)
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"guestUser\""))
    #expect(!text.lowercased().contains("password"))
    #expect(try JSONDecoder().decode(VMConfig.self, from: data).guestUser == "zi")
}

// MARK: - Login resolution

@Test("the login is the VM's own account with the Lume key; lume/lume only for old VMs")
func guestLoginResolution() {
    let key = "/k/id_ed25519"
    // new VM, custom account: key, no password
    #expect(GuestLogin.resolve(storedUser: "zi", user: nil, password: nil, keyPath: key)
        == GuestLogin(user: "zi", password: nil, keyPath: key))
    // a password the caller knows is kept as a fallback
    #expect(GuestLogin.resolve(storedUser: "zi", user: nil, password: "pw", keyPath: key)
        == GuestLogin(user: "zi", password: "pw", keyPath: key))
    // old VM: lume/lume, no key
    #expect(GuestLogin.resolve(storedUser: nil, user: nil, password: nil, keyPath: key)
        == GuestLogin(user: "lume", password: "lume", keyPath: nil))
    // another account named by the caller: the key is not for it
    #expect(GuestLogin.resolve(storedUser: "zi", user: "bob", password: "x", keyPath: key)
        == GuestLogin(user: "bob", password: "x", keyPath: nil))
    // no key file: a custom account has no credential and does not become lume
    #expect(GuestLogin.resolve(storedUser: "zi", user: nil, password: nil, keyPath: nil)
        == GuestLogin(user: "zi", password: nil, keyPath: nil))
}

// MARK: - Key

@Test("the guest key is made once, private, readable by Lume and by ssh-keygen")
func guestKeyLifecycle() throws {
    let dir = tempDir().appendingPathComponent("guest-ssh")
    defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
    let store = GuestKey(directory: dir)
    #expect(store.existingPrivateKeyPath() == nil)

    let first = try store.ensure()
    #expect(first.publicLine.hasPrefix("ssh-ed25519 "))
    #expect(mode(dir) == 0o700)
    #expect(mode(store.privateKeyURL) == 0o600)
    _ = try GuestSSH.loadPrivateKey(atPath: first.privateKeyPath)

    // same key the second time
    #expect(try store.ensure().publicLine == first.publicLine)
    #expect(store.existingPrivateKeyPath() == first.privateKeyPath)

    // the system OpenSSH reads the file and derives the same public key
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    process.arguments = ["-y", "-f", first.privateKeyPath]
    let out = Pipe()
    process.standardOutput = out
    try process.run()
    process.waitUntilExit()
    let derived = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(process.terminationStatus == 0)
    #expect(derived.split(separator: " ").prefix(2) == first.publicLine.split(separator: " ").prefix(2))

    // a damaged key is reported, not replaced
    try Data("junk".utf8).write(to: store.privateKeyURL)
    #expect(throws: GuestKey.KeyError.self) { _ = try store.ensure() }
    #expect(try String(contentsOf: store.privateKeyURL, encoding: .utf8) == "junk")
}

// MARK: - SystemSSHClient arguments

@Test("system ssh offers the key only when there is one, and never asks for a missing password")
func systemSSHKeyArguments() {
    let keyOnly = SystemSSHClient(host: "h", user: "zi", password: nil, identityFile: "/k")
    #expect(keyOnly.authenticationOptions.contains("/k"))
    #expect(keyOnly.authenticationOptions.contains("BatchMode=yes"))
    let both = SystemSSHClient(host: "h", user: "zi", password: "p", identityFile: "/k")
    #expect(both.authenticationOptions == ["-i", "/k", "-o", "IdentitiesOnly=yes"])
    #expect(SystemSSHClient(host: "h").authenticationOptions.isEmpty)
    #expect(keyOnly.scpArguments(sourcePaths: ["a"], destinationDirectory: "d").contains("IdentitiesOnly=yes"))
}

// MARK: - Patcher

@MainActor
@Test("the patcher installs the key with the modes and owner sshd wants, appending to an existing file")
func patcherInstallsAuthorizedKey() throws {
    let root = tempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let nodes = root.appendingPathComponent("private/var/db/dslocal/nodes/Default")
    for sub in ["users", "groups"] {
        try fm.createDirectory(at: nodes.appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    for group in ["admin", "staff"] {
        let plist: [String: Any] = ["name": [group], "users": ["root"], "groupmembers": ["X"]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            .write(to: nodes.appendingPathComponent("groups/\(group).plist"))
    }
    let sshDir = root.appendingPathComponent("Users/zi/.ssh")
    let file = sshDir.appendingPathComponent("authorized_keys")
    try fm.createDirectory(at: sshDir, withIntermediateDirectories: true)
    try Data("ssh-ed25519 AAAAOTHER other-key".utf8).write(to: file)  // no final newline

    let key = "ssh-ed25519 AAAAKEY lume-guest-access"
    let user = MacOSOfflineSetupPatcher.GuestUser(account: UnattendedAccount(name: "zi", password: "pw-pw-pw"))
    do {
        try MacOSOfflineSetupPatcher().patchMountedDataVolume(at: root, user: user, authorizedKey: key)
        try MacOSOfflineSetupPatcher().patchMountedDataVolume(at: root, user: user, authorizedKey: key)
    } catch let error as UnattendedError {
        // Not uid 501 gid 20 and not root: the patcher refuses rather than leave a wrong owner.
        #expect(error.localizedDescription.contains("owned by"))
        return
    }

    #expect(mode(sshDir) == 0o700)
    #expect(mode(file) == 0o600)
    #expect(mode(root.appendingPathComponent("Users/zi")) == 0o755)
    let attrs = try fm.attributesOfItem(atPath: file.path)
    #expect((attrs[.ownerAccountID] as? NSNumber)?.intValue == 501)
    #expect((attrs[.groupOwnerAccountID] as? NSNumber)?.intValue == 20)
    let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
    #expect(lines == ["ssh-ed25519 AAAAOTHER other-key", key])
}

@MainActor
@Test("the patcher refuses a symbolic-link .ssh and a malformed key")
func patcherRefusesBadAuthorizedKeyTargets() throws {
    let root = tempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let nodes = root.appendingPathComponent("private/var/db/dslocal/nodes/Default")
    for sub in ["users", "groups"] {
        try fm.createDirectory(at: nodes.appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    let user = MacOSOfflineSetupPatcher.GuestUser(account: UnattendedAccount(name: "zi", password: "pw-pw-pw"))
    #expect(throws: UnattendedError.self) {
        try MacOSOfflineSetupPatcher().patchMountedDataVolume(at: root, user: user, authorizedKey: "not a key")
    }
    let home = root.appendingPathComponent("Users/zi")
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: home.appendingPathComponent(".ssh"), withDestinationURL: URL(fileURLWithPath: "/tmp"))
    #expect(throws: UnattendedError.self) {
        try MacOSOfflineSetupPatcher().patchMountedDataVolume(
            at: root, user: user, authorizedKey: "ssh-ed25519 AAAAKEY c")
    }
}
