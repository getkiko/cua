import Foundation
import Yams

/// Health check configuration for verifying unattended setup success
struct HealthCheck: Codable, Sendable {
    /// Type of health check: "ssh", "http", etc.
    let type: String

    /// Username for SSH health check
    let user: String?

    /// Password for SSH health check
    let password: String?

    /// Timeout in seconds for the health check (default: 30)
    let timeout: Int?

    /// Number of retries before failing (default: 3)
    let retries: Int?

    /// Delay between retries in seconds (default: 5)
    let retryDelay: Int?

    enum CodingKeys: String, CodingKey {
        case type
        case user
        case password
        case timeout
        case retries
        case retryDelay = "retry_delay"
    }

    init(type: String, user: String? = nil, password: String? = nil, timeout: Int? = nil, retries: Int? = nil, retryDelay: Int? = nil) {
        self.type = type
        self.user = user
        self.password = password
        self.timeout = timeout
        self.retries = retries
        self.retryDelay = retryDelay
    }
}

/// The administrator account the offline setup writes onto the disk.
/// Without one, the setup makes the `lume` account with password `lume`.
struct UnattendedAccount: Codable, Sendable, Equatable {
    /// Short user name, e.g. `kiko`
    let name: String

    /// Full name shown at login; defaults to the short name
    let fullName: String

    /// Login password
    let password: String

    enum CodingKeys: String, CodingKey {
        case name
        case fullName = "full_name"
        case password
    }

    init(name: String, fullName: String? = nil, password: String) {
        self.name = name
        self.fullName = fullName ?? name
        self.password = password
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .name)
        let fullName = try container.decodeIfPresent(String.self, forKey: .fullName)
        let password = try container.decode(String.self, forKey: .password)
        self.init(name: name, fullName: (fullName?.isEmpty ?? true) ? nil : fullName, password: password)
    }

    /// The account the setup makes when none is given.
    static let lume = UnattendedAccount(name: "lume", password: "lume")

    /// Short names macOS itself has, as users or groups (from `dscl . -list /Users`
    /// and `/Groups`, without the `_` ones, which are refused by their prefix),
    /// and `guest`. A new account with one of these would clash with the system's.
    static let reservedNames: Swift.Set<String> = [
        "accessibility", "admin", "authedusers", "bin", "certusers", "consoleusers",
        "daemon", "dialer", "everyone", "group", "guest", "interactusers", "kmem",
        "localaccounts", "mail", "netaccounts", "netusers", "network", "nobody",
        "nogroup", "operator", "owner", "procmod", "procview", "root", "staff",
        "sys", "tty", "utmp", "wheel",
    ]

    /// Refuses names macOS would not accept as a short name, empty or multi-line
    /// passwords, and full names with control characters. Errors never contain
    /// the password.
    func validate() throws {
        // \z, not $: ICU's $ also matches before a final line break
        if name.range(of: #"^[a-z_][a-z0-9_-]{0,30}\z"#, options: .regularExpression) == nil {
            throw UnattendedConfigError.invalidAccount(
                "name '\(name)' must start with a lowercase letter or underscore and use only lowercase letters, digits, '_' and '-' (at most 31)"
            )
        }
        if name.hasPrefix("_") {
            throw UnattendedConfigError.invalidAccount(
                "name '\(name)' starts with '_', which macOS keeps for its own service accounts"
            )
        }
        if Self.reservedNames.contains(name) {
            throw UnattendedConfigError.invalidAccount(
                "name '\(name)' is a user or group name macOS already uses; choose another"
            )
        }
        if password.isEmpty {
            throw UnattendedConfigError.invalidAccount("password is empty")
        }
        if password.contains(where: { $0.isNewline }) {
            throw UnattendedConfigError.invalidAccount("password contains a line break")
        }
        // kcpassword ends the password at the first NUL
        if password.unicodeScalars.contains("\0") {
            throw UnattendedConfigError.invalidAccount("password contains a NUL character")
        }
        if fullName.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            throw UnattendedConfigError.invalidAccount("full name contains control characters")
        }
    }
}

/// Configuration for unattended macOS installation
struct UnattendedConfig: Codable, Sendable {
    /// Seconds to wait before starting automation after VM boots
    let bootWait: Int

    /// Compatibility boot commands. Offline setup ignores these.
    let bootCommands: [String]

    /// Optional health check to verify setup success
    let healthCheck: HealthCheck?

    /// Optional commands to run via SSH after health check passes
    /// These are more reliable than typing in Terminal via VNC
    let postSshCommands: [String]?

    /// Optional account to make instead of `lume`
    let account: UnattendedAccount?

    enum CodingKeys: String, CodingKey {
        case bootWait = "boot_wait"
        case bootCommands = "boot_commands"
        case healthCheck = "health_check"
        case postSshCommands = "post_ssh_commands"
        case account
    }

    init(
        bootWait: Int = 60,
        bootCommands: [String],
        healthCheck: HealthCheck? = nil,
        postSshCommands: [String]? = nil,
        account: UnattendedAccount? = nil
    ) {
        self.bootWait = bootWait
        self.bootCommands = bootCommands
        self.healthCheck = healthCheck
        self.postSshCommands = postSshCommands
        self.account = account
    }

    /// The account the offline setup makes: the configured one, else `lume`.
    var guestAccount: UnattendedAccount { account ?? .lume }

    /// The SSH login used after the setup. A configured account is the only
    /// account on the disk, so it wins over the health check's credentials.
    var sshLogin: (user: String, password: String) {
        if let account {
            return (account.name, account.password)
        }
        return (healthCheck?.user ?? "lume", healthCheck?.password ?? "lume")
    }

    /// The argument that makes the commands read the configuration from stdin.
    static let stdinArgument = "-"

    /// Load configuration from a YAML file path or preset name, or from stdin
    /// when the argument is `-`.
    /// If the path matches a known preset name (e.g., "tahoe", "enable-ssh"), loads the built-in preset
    /// Otherwise, treats it as a file path.
    /// `stdin` is nil where there is no stdin to read (the HTTP and MCP servers),
    /// and `-` is refused there.
    static func load(from pathOrPreset: String, stdin: (() throws -> Data)? = nil) throws -> UnattendedConfig {
        if pathOrPreset == stdinArgument {
            guard let stdin else {
                throw UnattendedConfigError.stdinUnavailable
            }
            let data = try stdin()
            guard let text = String(data: data, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw UnattendedConfigError.invalidYaml("nothing was read from stdin")
            }
            do {
                return try parse(yaml: text)
            } catch let error as UnattendedConfigError {
                throw error
            } catch {
                // a YAML or decoding error may quote the input, password and all
                throw UnattendedConfigError.invalidYaml("stdin does not hold a valid unattended config")
            }
        }

        // Check if it's a preset name first
        if let presetConfig = try? loadPreset(name: pathOrPreset) {
            return presetConfig
        }

        // Otherwise treat it as a file path
        let expandedPath = (pathOrPreset as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expandedPath)
        let yamlString = try String(contentsOf: url, encoding: .utf8)
        return try parse(yaml: yamlString)
    }

    /// Load a built-in preset by name
    static func loadPreset(name: String) throws -> UnattendedConfig {
        guard let url = Bundle.lumeResources.url(
            forResource: name,
            withExtension: "yml",
            subdirectory: "unattended-presets"
        ) else {
            throw UnattendedConfigError.presetNotFound(name)
        }

        let yamlString = try String(contentsOf: url, encoding: .utf8)
        return try parse(yaml: yamlString)
    }

    /// Check if a name is a known preset
    static func isPreset(name: String) -> Bool {
        return Bundle.lumeResources.url(
            forResource: name,
            withExtension: "yml",
            subdirectory: "unattended-presets"
        ) != nil
    }

    /// List all available preset names
    static func availablePresets() -> [String] {
        guard let resourceURL = Bundle.lumeResources.url(forResource: "unattended-presets", withExtension: nil),
              let contents = try? FileManager.default.contentsOfDirectory(at: resourceURL, includingPropertiesForKeys: nil)
        else {
            return []
        }

        return contents
            .filter { $0.pathExtension == "yml" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    /// Parse configuration from a YAML string
    /// JSON is accepted too: it is YAML.
    static func parse(yaml: String) throws -> UnattendedConfig {
        let decoder = YAMLDecoder()
        let config = try decoder.decode(UnattendedConfig.self, from: yaml)
        try config.account?.validate()
        return config
    }
}

/// Errors related to unattended configuration
enum UnattendedConfigError: Error, LocalizedError {
    case fileNotFound(String)
    case invalidYaml(String)
    case missingRequiredField(String)
    case presetNotFound(String)
    case invalidAccount(String)
    case stdinUnavailable

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Unattended config file not found: \(path)"
        case .invalidYaml(let message):
            return "Invalid YAML in unattended config: \(message)"
        case .missingRequiredField(let field):
            return "Missing required field in unattended config: \(field)"
        case .invalidAccount(let reason):
            return "Invalid account in unattended config: \(reason)"
        case .stdinUnavailable:
            return "'-' reads the unattended config from stdin, which only the lume command line has"
        case .presetNotFound(let name):
            let available = UnattendedConfig.availablePresets()
            if available.isEmpty {
                return "Unattended preset '\(name)' not found"
            }
            return "Unattended preset '\(name)' not found. Available presets: \(available.joined(separator: ", "))"
        }
    }
}
