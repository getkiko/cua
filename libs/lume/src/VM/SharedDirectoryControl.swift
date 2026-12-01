import Darwin
import Foundation

// MARK: - Wire types

/// A directory shared with a running VM, as its guest sees it.
struct SharedDirectoryInfo: Codable, Equatable, Sendable {
  /// How the guest reaches a shared directory.
  enum Kind: String, Codable, Sendable {
    /// An entry of the macOS automount share (`/Volumes/My Shared Files/<guestName>`).
    case automount
    /// A device of its own that the guest mounts wherever it wants by `tag`.
    case tag
  }

  /// Where a macOS guest mounts the automount share.
  static let macOSGuestMountPoint = "/Volumes/My Shared Files"

  /// Host directory, with symlinks resolved.
  let hostPath: String
  let readOnly: Bool
  let kind: Kind
  /// `automount` only: name of the entry inside the guest's share. It is the
  /// last path component of `hostPath`, or that with " (2)", " (3)", … when
  /// the name was taken.
  let guestName: String?
  /// `tag` only: the VirtioFS tag of the share slot that holds the directory.
  let tag: String?

  init(hostPath: String, guestName: String, readOnly: Bool) {
    self.hostPath = hostPath
    self.readOnly = readOnly
    self.kind = .automount
    self.guestName = guestName
    self.tag = nil
  }

  init(hostPath: String, tag: String, readOnly: Bool) {
    self.hostPath = hostPath
    self.readOnly = readOnly
    self.kind = .tag
    self.guestName = nil
    self.tag = tag
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    hostPath = try container.decode(String.self, forKey: .hostPath)
    readOnly = try container.decode(Bool.self, forKey: .readOnly)
    guestName = try container.decodeIfPresent(String.self, forKey: .guestName)
    tag = try container.decodeIfPresent(String.self, forKey: .tag)
    kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? (tag == nil ? .automount : .tag)
  }

  /// `automount` only: path of the directory inside a macOS guest.
  var macOSGuestPath: String? {
    guestName.map { "\(Self.macOSGuestMountPoint)/\($0)" }
  }

  /// `tag` only: the command that mounts the directory in a macOS guest at
  /// the path it has on the host. The guest may choose any other mount point.
  var macOSGuestMountCommand: String? {
    tag.map { "mount_virtiofs \($0) '\(hostPath.replacingOccurrences(of: "'", with: "'\\''"))'" }
  }
}

/// The share slots (reserved tagged devices) of a running VM.
struct SharedDirectorySlots: Codable, Equatable, Sendable {
  /// Slots the VM was started with (`lume set --share-slots`).
  let total: Int
  /// Tags of the slots that hold no directory, lowest first.
  let free: [String]
}

enum SharedDirectoryAction: String, Codable, Sendable {
  case add
  case remove
  case list
  /// Not about directories: close the native viewer's window. It travels on
  /// this channel because it is the one that carries requests and answers.
  case hideDisplay = "hide-display"
  /// Not about directories: say whether the native viewer's window is open
  /// (`displayOpen`), whether it is full screen (`displayFullScreen`), and
  /// which process shows it (`displayOwnerPID`).
  case displayStatus = "display-status"
  /// Not about directories: show the native viewer's window full screen,
  /// covering the whole screen. The answer comes once it does, or with the
  /// reason it does not.
  case showDisplayFullScreen = "show-display-fullscreen"
}

/// One request to the process that owns a running VM.
struct SharedDirectoryControlRequest: Codable, Equatable, Sendable {
  let id: String
  let action: SharedDirectoryAction
  /// Absolute host path; required by `add` and `remove`.
  let hostPath: String?
  /// Used by `add`; defaults to read-write.
  let readOnly: Bool?
  /// Used by `add`. Nil shares through the macOS automount share; `auto`
  /// takes the first free share slot; a slot tag takes that slot.
  let tag: String?

  /// The `tag` value that asks for any free share slot.
  static let automaticTag = "auto"

  init(
    id: String = UUID().uuidString,
    action: SharedDirectoryAction,
    hostPath: String? = nil,
    readOnly: Bool? = nil,
    tag: String? = nil
  ) {
    self.id = id
    self.action = action
    self.hostPath = hostPath
    self.readOnly = readOnly
    self.tag = tag
  }

  static func add(
    hostPath: String, readOnly: Bool, tag: String? = nil
  ) -> SharedDirectoryControlRequest {
    SharedDirectoryControlRequest(action: .add, hostPath: hostPath, readOnly: readOnly, tag: tag)
  }

  static func remove(hostPath: String) -> SharedDirectoryControlRequest {
    SharedDirectoryControlRequest(action: .remove, hostPath: hostPath)
  }

  static var list: SharedDirectoryControlRequest { SharedDirectoryControlRequest(action: .list) }

  static var hideDisplay: SharedDirectoryControlRequest {
    SharedDirectoryControlRequest(action: .hideDisplay)
  }

  static var displayStatus: SharedDirectoryControlRequest {
    SharedDirectoryControlRequest(action: .displayStatus)
  }

  static var showDisplayFullScreen: SharedDirectoryControlRequest {
    SharedDirectoryControlRequest(action: .showDisplayFullScreen)
  }
}

/// The owner's answer to a `SharedDirectoryControlRequest` with the same `id`.
struct SharedDirectoryControlResponse: Codable, Equatable, Sendable {
  let id: String
  /// Set when the request failed; the other fields then describe the unchanged state.
  let error: String?
  /// The directory an `add` shared or a `remove` stopped sharing.
  let directory: SharedDirectoryInfo?
  /// Every directory shared after the request: the automount entries in
  /// guest naming order, then the share slots in tag order.
  let directories: [SharedDirectoryInfo]
  /// The VM's share slots after the request.
  let slots: SharedDirectorySlots?
  /// `display-status` only: the native viewer's window is open (shown or
  /// minimised), not closed with its close button or `--close`.
  let displayOpen: Bool?
  /// `display-status` only: the open window is full screen, covering the
  /// whole screen.
  let displayFullScreen: Bool?
  /// `display-status` only: the process that owns the VM and shows its
  /// window, so a caller can hand it the activation first.
  let displayOwnerPID: Int32?

  init(
    id: String,
    error: String? = nil,
    directory: SharedDirectoryInfo? = nil,
    directories: [SharedDirectoryInfo] = [],
    slots: SharedDirectorySlots? = nil,
    displayOpen: Bool? = nil,
    displayFullScreen: Bool? = nil,
    displayOwnerPID: Int32? = nil
  ) {
    self.id = id
    self.error = error
    self.directory = directory
    self.directories = directories
    self.slots = slots
    self.displayOpen = displayOpen
    self.displayFullScreen = displayFullScreen
    self.displayOwnerPID = displayOwnerPID
  }
}

enum SharedDirectoryControlError: LocalizedError, Equatable {
  case unavailable
  case requestFailed(String)
  case timedOut
  case rejected(String)

  var errorDescription: String? {
    switch self {
    case .unavailable:
      return
        "The process running this VM does not accept live shared directory requests: "
        + "it is still starting the VM, or it is an older lume. "
        + "In the latter case restart the VM with this version of lume."
    case .requestFailed(let reason):
      return "Failed to send the shared directory request to the running VM process: \(reason)"
    case .timedOut:
      return "The running VM process did not answer the shared directory request in time."
    case .rejected(let message):
      return message
    }
  }
}

extension SharedDirectory {
  /// The form host paths are compared and reported in: absolute, symlinks resolved.
  static func canonicalHostPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
  }
}

// MARK: - Control channel

/// A request/response channel into the process that owns a running VM, used to
/// change its shared directories while it runs.
///
/// It extends the idea behind `NativeDisplayAttachService` to requests that
/// carry data and return a result. The owner creates a private (0700)
/// `.shared-directories` directory inside the VM directory, records itself
/// there (`owner.json`: PID and process start time) and listens for SIGUSR2.
/// A caller verifies that record against the holder of the VM's run lock,
/// writes `<id>.request.json`, signals the owner and waits for
/// `<id>.response.json`. The owner answers on the main actor through the same
/// code path as the native viewer's "Share a Folder" menu.
///
/// SIGUSR2 means only "look for requests", so signals may coalesce or arrive
/// late without losing one. SIGUSR1 keeps its meaning for `lume attach`. A
/// caller never signals a process that did not write the owner record: an older
/// lume has no SIGUSR2 handler and would be terminated by it.
///
/// One process can own several VMs (`lume serve`), so the service keeps one
/// signal source and a handler per VM directory.
@MainActor
enum SharedDirectoryControlService {
  typealias Handler = @MainActor @Sendable (SharedDirectoryControlRequest) async -> SharedDirectoryControlResponse

  nonisolated static let directoryName = ".shared-directories"
  nonisolated static let ownerFileName = "owner.json"
  nonisolated static let requestSuffix = ".request.json"
  nonisolated static let responseSuffix = ".response.json"
  nonisolated static let controlSignal = SIGUSR2
  /// How long a caller waits for its answer.
  nonisolated static let defaultTimeout: TimeInterval = 15
  /// Requests and responses older than this were abandoned by their caller.
  nonisolated static let staleFileAge: TimeInterval = 60
  private nonisolated static let maximumRequestSize = 64 * 1024

  private static var handlers: [String: Handler] = [:]
  private static var signalSource: DispatchSourceSignal?
  private static var isProcessing = false
  private static var needsAnotherPass = false

  // MARK: Owner side

  /// Starts answering requests for the VM in `vmDirectory` with `handler`.
  static func register(vmDirectory: VMDirectory, handler: @escaping Handler) throws {
    let directory = controlDirectory(for: vmDirectory)
    guard let owner = RunOwner.current() else {
      throw SharedDirectoryControlError.requestFailed("cannot identify the current process")
    }

    // Start from an empty directory this user owns: nothing left by an earlier
    // run (or planted by someone else) is ever read as a request.
    try? FileManager.default.removeItem(at: directory)
    guard mkdir(directory.path, S_IRWXU) == 0 else {
      throw SharedDirectoryControlError.requestFailed(
        "cannot create \(directory.path): \(String(cString: strerror(errno)))")
    }
    chmod(directory.path, S_IRWXU)

    handlers[directory.path] = handler
    installSignalSourceIfNeeded()
    // Written last: its presence tells callers that SIGUSR2 is handled.
    do {
      try owner.save(directory.appendingPathComponent(ownerFileName))
    } catch {
      handlers[directory.path] = nil
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  /// Stops answering requests for the VM in `vmDirectory` and removes its files.
  static func unregister(vmDirectory: VMDirectory) {
    let directory = controlDirectory(for: vmDirectory)
    guard handlers.removeValue(forKey: directory.path) != nil else { return }
    try? FileManager.default.removeItem(at: directory)
    // The signal stays ignored after the last VM: a late request must not
    // terminate a process that is shutting down.
    if handlers.isEmpty {
      signalSource?.cancel()
      signalSource = nil
    }
  }

  private static func installSignalSourceIfNeeded() {
    guard signalSource == nil else { return }
    signal(controlSignal, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: controlSignal, queue: .main)
    source.setEventHandler {
      Task { @MainActor in
        await processPendingRequests()
      }
    }
    signalSource = source
    source.resume()
  }

  /// Answers every pending request of every registered VM, oldest first.
  /// Requests are handled one at a time; a signal that arrives meanwhile
  /// triggers another pass.
  static func processPendingRequests() async {
    guard !isProcessing else {
      needsAnotherPass = true
      return
    }
    isProcessing = true
    defer { isProcessing = false }

    repeat {
      needsAnotherPass = false
      for path in handlers.keys.sorted() {
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        for requestURL in pendingRequestURLs(in: directory) {
          // The VM may have stopped while an earlier request was handled.
          guard let handler = handlers[path] else { break }
          await answer(requestURL, in: directory, with: handler)
        }
      }
    } while needsAnotherPass
  }

  private static func answer(_ requestURL: URL, in directory: URL, with handler: Handler) async {
    defer { try? FileManager.default.removeItem(at: requestURL) }
    let id = String(requestURL.lastPathComponent.dropLast(requestSuffix.count))
    guard UUID(uuidString: id) != nil, let data = readOwnFile(requestURL) else { return }

    let response: SharedDirectoryControlResponse
    do {
      let request = try JSONDecoder().decode(SharedDirectoryControlRequest.self, from: data)
      guard request.id == id else { return }
      response = await handler(request)
    } catch {
      response = SharedDirectoryControlResponse(id: id, error: undecodableRequestMessage(data))
    }

    // The directory disappears when the VM stops; then nobody is told.
    guard let encoded = try? JSONEncoder().encode(response) else { return }
    try? encoded.write(
      to: directory.appendingPathComponent(id + responseSuffix), options: .atomic)
  }

  /// The answer to a request that cannot be read. An action this process
  /// does not know comes from a newer lume than the one that runs the VM:
  /// that is said, with what to do. (A lume run older than this answer
  /// says "Malformed shared directory request" for it.)
  nonisolated static func undecodableRequestMessage(_ data: Data) -> String {
    struct ActionOnly: Decodable { let action: String? }
    if let probe = try? JSONDecoder().decode(ActionOnly.self, from: data),
      let action = probe.action, SharedDirectoryAction(rawValue: action) == nil
    {
      return "The lume run that owns this VM is older than this lume and does not know "
        + "the request '\(action)'. Start the VM again with this lume."
    }
    return "Malformed shared directory request"
  }

  /// Request files in arrival order. Abandoned requests and responses are
  /// deleted on the way, so a crashed caller leaves nothing behind.
  private static func pendingRequestURLs(in directory: URL) -> [URL] {
    let keys: [URLResourceKey] = [.contentModificationDateKey]
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: keys)
    else { return [] }

    let now = Date()
    var pending: [(url: URL, date: Date)] = []
    for url in entries {
      let name = url.lastPathComponent
      guard name.hasSuffix(requestSuffix) || name.hasSuffix(responseSuffix) else { continue }
      let date =
        (try? url.resourceValues(forKeys: Swift.Set(keys)))?.contentModificationDate
        ?? .distantPast
      if now.timeIntervalSince(date) > staleFileAge {
        try? FileManager.default.removeItem(at: url)
      } else if name.hasSuffix(requestSuffix) {
        pending.append((url, date))
      }
    }
    return pending.sorted { ($0.date, $0.url.path) < ($1.date, $1.url.path) }.map(\.url)
  }

  /// Reads a small regular file owned by the current user; nil for anything else.
  private nonisolated static func readOwnFile(_ url: URL) -> Data? {
    var info = stat()
    guard lstat(url.path, &info) == 0,
      info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == getuid(),
      info.st_size <= maximumRequestSize
    else { return nil }
    return try? Data(contentsOf: url)
  }

  // MARK: Caller side

  /// Whether the process running the VM in `vmDirectory` answers requests.
  nonisolated static func isAvailable(
    vmDirectory: VMDirectory,
    probe: any RunLockProbe = LsofRunLockProbe(timeout: 10)
  ) -> Bool {
    validatedOwner(for: vmDirectory, probe: probe) != nil
  }

  /// Sends `request` to the process running the VM in `vmDirectory` and
  /// returns its answer.
  ///
  /// Throws `unavailable` when no verified owner answers requests,
  /// `timedOut` when it does not answer within `timeout` (the request is
  /// withdrawn), and `rejected` with the owner's message when it refused.
  static func send(
    _ request: SharedDirectoryControlRequest,
    to vmDirectory: VMDirectory,
    timeout: TimeInterval = defaultTimeout,
    probe: any RunLockProbe = LsofRunLockProbe(timeout: 10)
  ) async throws -> SharedDirectoryControlResponse {
    let directory = controlDirectory(for: vmDirectory)

    // A VM owned by this process (`lume serve`) is answered directly.
    if let handler = handlers[directory.path] {
      return try checked(await handler(request))
    }

    guard let owner = validatedOwner(for: vmDirectory, probe: probe) else {
      throw SharedDirectoryControlError.unavailable
    }

    let requestURL = directory.appendingPathComponent(request.id + requestSuffix)
    let responseURL = directory.appendingPathComponent(request.id + responseSuffix)
    do {
      try JSONEncoder().encode(request).write(to: requestURL, options: .atomic)
    } catch {
      throw SharedDirectoryControlError.requestFailed(error.localizedDescription)
    }
    defer {
      try? FileManager.default.removeItem(at: requestURL)
      try? FileManager.default.removeItem(at: responseURL)
    }
    guard kill(owner.pid, controlSignal) == 0 else {
      throw SharedDirectoryControlError.requestFailed(String(cString: strerror(errno)))
    }

    let deadline = Date().addingTimeInterval(timeout)
    while true {
      if let data = readOwnFile(responseURL),
        let response = try? JSONDecoder().decode(SharedDirectoryControlResponse.self, from: data),
        response.id == request.id
      {
        return try checked(response)
      }
      guard owner.matches else {
        throw SharedDirectoryControlError.requestFailed("the VM process exited")
      }
      guard Date() < deadline else { throw SharedDirectoryControlError.timedOut }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
  }

  private nonisolated static func checked(
    _ response: SharedDirectoryControlResponse
  ) throws -> SharedDirectoryControlResponse {
    if let message = response.error {
      throw SharedDirectoryControlError.rejected(message)
    }
    return response
  }

  /// The recorded owner, only when it is a live process other than this one
  /// that holds the VM's run lock. The start time stored with the PID keeps a
  /// recycled PID, or a record left by a crashed owner, from being signalled.
  private nonisolated static func validatedOwner(
    for vmDirectory: VMDirectory,
    probe: any RunLockProbe
  ) -> RunOwner? {
    let record = controlDirectory(for: vmDirectory).appendingPathComponent(ownerFileName)
    var info = stat()
    guard lstat(record.path, &info) == 0,
      info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == getuid(),
      let owner = RunOwner.load(record),
      owner.verified(record: record, config: vmDirectory.configPath.url, probe: probe)
    else { return nil }
    return owner
  }

  nonisolated static func controlDirectory(for vmDirectory: VMDirectory) -> URL {
    vmDirectory.dir.url.appendingPathComponent(directoryName, isDirectory: true)
  }
}
