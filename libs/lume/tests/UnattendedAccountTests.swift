import Foundation
import Testing

@testable import lume

private let accountJSON = #"{"boot_wait":0,"boot_commands":[],"account":{"name":"kiko","full_name":"Kiko \"K\" Space","password":"pa ss'#\"word"}}"#

@Test("unattended config decodes an account from JSON")
func unattendedAccountFromJSON() throws {
    let config = try UnattendedConfig.parse(yaml: accountJSON)
    #expect(config.account == UnattendedAccount(name: "kiko", fullName: "Kiko \"K\" Space", password: "pa ss'#\"word"))
    #expect(config.guestAccount.name == "kiko")
    #expect(config.sshLogin.user == "kiko")
    #expect(config.sshLogin.password == "pa ss'#\"word")
}

@Test("unattended config decodes an account from YAML, full name defaulting to the name")
func unattendedAccountFromYAML() throws {
    let config = try UnattendedConfig.parse(yaml: """
        boot_wait: 0
        boot_commands: []
        health_check:
          type: ssh
          user: lume
          password: lume
        account:
          name: dev
          password: secret
        """)
    #expect(config.account == UnattendedAccount(name: "dev", fullName: "dev", password: "secret"))
    // The account is the only one on the disk, so it wins over the health check.
    #expect(config.sshLogin.user == "dev")
    #expect(config.sshLogin.password == "secret")
}

@Test("unattended config without an account makes lume")
func unattendedConfigWithoutAccount() throws {
    let config = try UnattendedConfig.parse(yaml: "boot_wait: 0\nboot_commands: []\n")
    #expect(config.account == nil)
    #expect(config.guestAccount == .lume)
    #expect(config.sshLogin.user == "lume")
    #expect(config.sshLogin.password == "lume")
}

@Test("'-' reads the unattended config from the stdin reader")
func unattendedConfigFromStdin() throws {
    var reads = 0
    let config = try UnattendedConfig.load(from: "-", stdin: {
        reads += 1
        return Data(accountJSON.utf8)
    })
    #expect(reads == 1)
    #expect(config.account?.name == "kiko")
}

@Test("'-' is refused without stdin, and empty stdin is refused")
func unattendedConfigStdinRefusals() {
    #expect(throws: UnattendedConfigError.self) {
        _ = try UnattendedConfig.load(from: "-")
    }
    #expect(throws: UnattendedConfigError.self) {
        _ = try UnattendedConfig.load(from: "-", stdin: { Data("  \n".utf8) })
    }
    // a malformed config's error does not quote it
    let secret = "s3cret-Pa55"
    for text in [
        #"{"boot_wait":0,"boot_commands":[],"account":{"name":"kiko","password":"\#(secret)"}"#,
        #"{"boot_wait":0,"boot_commands":[],"account":{"name":"kiko","password":["\#(secret)"]}}"#,
    ] {
        do {
            _ = try UnattendedConfig.load(from: "-", stdin: { Data(text.utf8) })
            Issue.record("accepted \(text)")
        } catch {
            #expect(error is UnattendedConfigError)
            #expect(!error.localizedDescription.contains(secret))
            #expect(!String(describing: error).contains(secret))
        }
    }
}

@Test("invalid accounts are refused without echoing the password")
func unattendedAccountValidation() {
    let bad: [(String, String, String)] = [
        ("Kiko", "Kiko", "pw"),          // uppercase
        ("1kiko", "kiko", "pw"),         // leading digit
        ("ki ko", "ki ko", "pw"),        // space
        ("", "x", "pw"),                 // empty
        (String(repeating: "a", count: 32), "a", "pw"),  // too long
        ("kiko", "kiko", ""),            // empty password
        ("kiko", "kiko", "two\nlines"),  // line break
        ("kiko", "Ki\u{7}ko", "pw"),     // control character
        ("kiko\n", "kiko", "pw"),        // a final line break ($ would let it through)
        ("kiko", "kiko", "p\u{0}w"),     // NUL ends kcpassword early
    ]
    for (name, fullName, password) in bad {
        let account = UnattendedAccount(name: name, fullName: fullName, password: password)
        do {
            try account.validate()
            Issue.record("accepted \(name)")
        } catch {
            if !password.isEmpty {
                #expect(!error.localizedDescription.contains(password))
            }
        }
    }
    #expect(throws: Never.self) {
        try UnattendedAccount(name: "_kiko-2", fullName: "Kiko Space \u{1F468}\u{200D}\u{1F4BB}", password: "x y").validate()
    }
    #expect(throws: UnattendedConfigError.self) {
        _ = try UnattendedConfig.parse(yaml: #"{"boot_wait":0,"boot_commands":[],"account":{"name":"Root","password":"x"}}"#)
    }
}

// MARK: - Offline patcher on a directory tree

private func makeFakeDataVolume() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("lume-unattended-\(UUID().uuidString)", isDirectory: true)
    let fm = FileManager.default
    let nodes = root.appendingPathComponent("private/var/db/dslocal/nodes/Default")
    try fm.createDirectory(at: nodes.appendingPathComponent("users"), withIntermediateDirectories: true)
    try fm.createDirectory(at: nodes.appendingPathComponent("groups"), withIntermediateDirectories: true)
    for group in ["admin", "staff"] {
        let plist: [String: Any] = ["name": [group], "users": ["root"], "groupmembers": ["FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000"]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: nodes.appendingPathComponent("groups/\(group).plist"))
    }
    let rootRecord: [String: Any] = ["name": ["root"], "uid": ["0"], "home": ["/var/root"]]
    let data = try PropertyListSerialization.data(fromPropertyList: rootRecord, format: .binary, options: 0)
    try data.write(to: nodes.appendingPathComponent("users/root.plist"))
    return root
}

private func readPlist(_ url: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: url)
    return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
}

private func decodeKCPassword(_ data: Data) -> String {
    let key: [UInt8] = [0x7d, 0x89, 0x52, 0x23, 0xd2, 0xbc, 0xdd, 0xea, 0xa3, 0xb9, 0x1f]
    let plain = data.enumerated().map { $0.element ^ key[$0.offset % key.count] }
    return String(decoding: plain.prefix(while: { $0 != 0 }), as: UTF8.self)
}

@MainActor
@Test("the patcher writes the configured account and no lume account")
func patcherWritesConfiguredAccount() throws {
    let root = try makeFakeDataVolume()
    defer { try? FileManager.default.removeItem(at: root) }
    let byHostUUID = "12345678-ABCD-ABCD-ABCD-1234567890AB"
    let byHost = root.appendingPathComponent("Users/kiko/Library/Preferences/ByHost")
    try FileManager.default.createDirectory(at: byHost, withIntermediateDirectories: true)
    try Data().write(to: byHost.appendingPathComponent("com.apple.Bluetooth.\(byHostUUID).plist"))

    let account = UnattendedAccount(name: "kiko", fullName: "Kiko Space", password: "secret-pass1")
    try MacOSOfflineSetupPatcher().patchMountedDataVolume(
        at: root,
        user: MacOSOfflineSetupPatcher.GuestUser(account: account)
    )

    let users = root.appendingPathComponent("private/var/db/dslocal/nodes/Default/users")
    #expect(!FileManager.default.fileExists(atPath: users.appendingPathComponent("lume.plist").path))
    let record = try readPlist(users.appendingPathComponent("kiko.plist"))
    #expect(record["name"] as? [String] == ["kiko"])
    #expect(record["realname"] as? [String] == ["Kiko Space"])
    #expect(record["uid"] as? [String] == ["501"])
    #expect(record["home"] as? [String] == ["/Users/kiko"])
    let uuid = try #require((record["generateduid"] as? [String])?.first)

    for group in ["admin", "staff"] {
        let plist = try readPlist(root.appendingPathComponent("private/var/db/dslocal/nodes/Default/groups/\(group).plist"))
        #expect((plist["users"] as? [String])?.contains("kiko") == true)
        #expect((plist["groupmembers"] as? [String])?.contains(uuid) == true)
    }

    let loginwindow = try readPlist(root.appendingPathComponent("Library/Preferences/com.apple.loginwindow.plist"))
    #expect(loginwindow["autoLoginUser"] as? String == "kiko")
    #expect(loginwindow["lastUserName"] as? String == "kiko")

    let kcpassword = try Data(contentsOf: root.appendingPathComponent("private/etc/kcpassword"))
    #expect(kcpassword.count == 24)
    #expect(decodeKCPassword(kcpassword) == "secret-pass1")

    #expect(FileManager.default.fileExists(atPath: byHost.appendingPathComponent("com.apple.screensaver.\(byHostUUID).plist").path))
    #expect(FileManager.default.fileExists(
        atPath: root.appendingPathComponent("Library/Preferences/com.apple.PowerManagement.\(byHostUUID).plist").path))
    #expect(FileManager.default.fileExists(
        atPath: root.appendingPathComponent("Users/kiko/Library/Preferences/com.apple.SetupAssistant.plist").path))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Users/lume").path))
}

@MainActor
@Test("the patcher refuses to overwrite a system account")
func patcherRefusesSystemAccount() throws {
    let root = try makeFakeDataVolume()
    defer { try? FileManager.default.removeItem(at: root) }

    let account = UnattendedAccount(name: "root", password: "pw")
    #expect(throws: UnattendedError.self) {
        try MacOSOfflineSetupPatcher().patchMountedDataVolume(
            at: root,
            user: MacOSOfflineSetupPatcher.GuestUser(account: account)
        )
    }
    let record = try readPlist(root.appendingPathComponent("private/var/db/dslocal/nodes/Default/users/root.plist"))
    #expect(record["uid"] as? [String] == ["0"])
    #expect(record["ShadowHashData"] == nil)
}

@MainActor
@Test("kcpassword is padded to a multiple of 12 with a terminator")
func kcpasswordLengths() {
    let patcher = MacOSOfflineSetupPatcher()
    #expect(patcher.kcpasswordData(for: "lume").count == 12)
    #expect(patcher.kcpasswordData(for: "abcdefghijkl").count == 24)
    #expect(decodeKCPassword(patcher.kcpasswordData(for: "abcdefghijkl")) == "abcdefghijkl")
}

// MARK: - Finalization over SSH

@MainActor
@Test("the finalization script is for the account and finishes its home")
func finalizationScriptUsesAccount() {
    let script = UnattendedInstaller.guestFinalizationScript(user: "kiko")
    #expect(script.contains("autoLoginUser -string 'kiko'"))
    #expect(script.contains("lastUserName -string 'kiko'"))
    #expect(script.contains("/bin/cp -Rn \"/System/Library/User Template/Non_localized/.\" '/Users/kiko'/"))
    #expect(script.contains("/usr/sbin/chown 'kiko':staff '/Users/kiko'\n"))
    // what is not the account's yet, without following links, and never
    // fatal: the home may hold folders root may not list over SSH
    #expect(script.contains(
        "/usr/bin/find '/Users/kiko' -xdev ! -user 'kiko' -exec /usr/sbin/chown -h 'kiko':staff {} + 2>/dev/null || true"))
    #expect(!script.contains("chown -R"))
    #expect(!script.contains("lume"))
}

@MainActor
@Test("the home ownership step gives the account what is not its own and survives what it cannot enter")
func finalizationOwnershipStepOnATree() throws {
    // The script's find line, run as this user on a temp tree: a file owned
    // by the user is left alone, and an unreadable folder does not fail it.
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("lume-home-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root.appendingPathComponent("Library/Locked/inner"), withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("Desktop.txt"))
    try fm.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "/etc/hosts")
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.appendingPathComponent("Library/Locked").path)
    defer {
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("Library/Locked").path)
        try? fm.removeItem(at: root)
    }
    let me = NSUserName()
    let script = UnattendedInstaller.guestFinalizationScript(user: me)
    let line = try #require(script.split(separator: "\n").first(where: { $0.hasPrefix("/usr/bin/find ") }))
    let command = "set -e\n" + String(line).replacingOccurrences(
        of: UnattendedInstaller.shellQuote("/Users/\(me)"), with: UnattendedInstaller.shellQuote(root.path)) + "\necho survived"
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    process.waitUntilExit()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(process.terminationStatus == 0)
    #expect(out.contains("survived"))
    // the link still points where it did; /etc/hosts was not touched
    #expect(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("link").path) == "/etc/hosts")
}

@MainActor
@Test("the finalization command carries no password")
func finalizationCommandHasNoPassword() throws {
    let command = UnattendedInstaller.guestFinalizationCommand(user: "kiko")
    #expect(command.hasPrefix("/usr/bin/sudo -S -p '' /bin/sh -c "))
    #expect(!command.contains("printf"))
    let encoded = try #require(command.split(separator: " ").first(where: { $0.count > 100 }))
    let decoded = try #require(Data(base64Encoded: String(encoded)))
    #expect(String(decoding: decoded, as: UTF8.self) == UnattendedInstaller.guestFinalizationScript(user: "kiko"))
}
