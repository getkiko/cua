import CryptoKit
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
  /// Not about directories: show the native viewer's window full screen, in
  /// a Space of its own, on the screen `screen` names. The answer comes once
  /// it is, or with the reason it is not. (An owner that knows only
  /// `show-display-fullscreen`, which covered the screen its window was on,
  /// refuses this one and says that the VM is to be started again.)
  case showDisplayFullScreen = "show-display-space"
  /// Not about directories: take the native viewer's window out of full
  /// screen, as its View menu's Exit Full Screen does; the window stays
  /// open. A window that is not full screen, or none, is nothing to do.
  case exitDisplayFullScreen = "exit-display-fullscreen"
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
  /// Used by `show-display-space`: the screen (its `CGDirectDisplayID`); nil
  /// for the one the window is on.
  let screen: UInt32?

  /// The `tag` value that asks for any free share slot.
  static let automaticTag = "auto"

  init(
    id: String = UUID().uuidString,
    action: SharedDirectoryAction,
    hostPath: String? = nil,
    readOnly: Bool? = nil,
    tag: String? = nil,
    screen: UInt32? = nil
  ) {
    self.id = id
    self.action = action
    self.hostPath = hostPath
    self.readOnly = readOnly
    self.tag = tag
    self.screen = screen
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

  static func showDisplayFullScreen(on screen: UInt32? = nil) -> SharedDirectoryControlRequest {
    SharedDirectoryControlRequest(action: .showDisplayFullScreen, screen: screen)
  }

  static var exitDisplayFullScreen: SharedDirectoryControlRequest {
    SharedDirectoryControlRequest(action: .exitDisplayFullScreen)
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
  /// `display-status` only: the open window is full screen, in a Space of
  /// its own.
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
/// control directory on the local volume of the user (see `controlDirectory`;
/// never inside the VM directory, which may be on a volume that mounts with
/// `noowners`, where every file looks owned by someone else), records itself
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
///
/// Requests that change nothing (`list`, `display-status`) are answered at
/// once. Shares (`add`, `remove`) and the window (`hide-display`,
/// `show-display-space`, `exit-display-fullscreen`) each have a lane per VM where requests are
/// answered one at a time: a step that never finishes holds up its own lane
/// only, whose later requests are then refused with a message saying so
/// (`stuckAfter`). A watchdog logs such a step, and a request nobody took.
@MainActor
enum SharedDirectoryControlService {
  typealias Handler = @MainActor @Sendable (SharedDirectoryControlRequest) async -> SharedDirectoryControlResponse

  /// Where the control directories live: `~/Library/Application Support/lume/control`.
  nonisolated static var controlRoot: URL {
    // From the user database, not $HOME: the owner (maybe started by launchd)
    // and every caller must agree.
    let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } }
      ?? NSHomeDirectory()
    return URL(fileURLWithPath: home, isDirectory: true)
      .appendingPathComponent("Library/Application Support/lume/control", isDirectory: true)
  }
  nonisolated static let ownerFileName = "owner.json"
  nonisolated static let requestSuffix = ".request.json"
  nonisolated static let responseSuffix = ".response.json"
  nonisolated static let controlSignal = SIGUSR2
  /// How long a caller waits for its answer.
  nonisolated static let defaultTimeout: TimeInterval = 15
  /// The same for the window's requests: full screen on another screen takes
  /// several animations of macOS (`NativeVMDisplayPresenter.fullScreenTimeout`).
  nonisolated static let displayTimeout: TimeInterval = 22
  /// `stuckAfter` for the window's requests: above the longest that works,
  /// below `displayTimeout`.
  nonisolated static let displayStuckAfter: TimeInterval = 19

  nonisolated static func timeout(of action: SharedDirectoryAction) -> TimeInterval {
    lane(of: action) == .display ? displayTimeout : defaultTimeout
  }
  /// Requests and responses older than this were abandoned by their caller.
  nonisolated static let staleFileAge: TimeInterval = 60
  private nonisolated static let maximumRequestSize = 64 * 1024

  private static var handlers: [String: Handler] = [:]
  private static var signalSource: DispatchSourceSignal?
  private static var watchdog: DispatchSourceTimer?

  /// How a request is answered. `read` requests change nothing: each is
  /// answered at once. `share` and `display` requests are answered one at a
  /// time, in arrival order, in a lane of their own per VM: a share that does
  /// not finish holds up neither a listing nor the window, and the other way
  /// round.
  enum Lane: String, Sendable {
    case read, share, display
  }

  nonisolated static func lane(of action: SharedDirectoryAction) -> Lane {
    switch action {
    case .list, .displayStatus: return .read
    case .add, .remove: return .share
    case .hideDisplay, .showDisplayFullScreen, .exitDisplayFullScreen: return .display
    }
  }

  private struct LaneKey: Hashable {
    let directory: String
    let lane: Lane
  }

  private struct Queued {
    let url: URL
    let data: Data
    let request: SharedDirectoryControlRequest
  }

  private struct Running {
    let id: String
    let action: SharedDirectoryAction
    let started: Date
  }

  private static var queues: [LaneKey: [Queued]] = [:]
  private static var running: [LaneKey: Running] = [:]
  /// Read-lane requests being answered, by id: they never hold a lane, but the
  /// watchdog must still see one that does not finish.
  private static var answering: [String: (directory: String, run: Running)] = [:]
  /// Requests taken (queued or being answered), by id: a later pass leaves
  /// them alone while their file is still there.
  private static var taken: Swift.Set<String> = []
  /// Counts the registrations of each VM directory: a request answered for
  /// an earlier one is not answered into a later one.
  private static var registration: [String: Int] = [:]

  /// A share still running after this long makes the changes of its lane
  /// fail at once, saying so, instead of timing out one after another. Below
  /// a caller's `defaultTimeout`, so a caller sees it. The window's requests
  /// have `displayStuckAfter`.
  static var stuckAfter: TimeInterval = 12
  /// The watchdog logs a change still running this long.
  static var watchdogAge: TimeInterval = 15
  /// The watchdog logs a request file that has waited this long without
  /// being taken: well below a caller's `defaultTimeout`, after which the
  /// caller removes its file and nothing would be left to see.
  static var untakenAge: TimeInterval = 3
  /// How often the watchdog looks.
  static var watchdogInterval: TimeInterval = 5

  private static func stuckAfter(_ lane: Lane) -> TimeInterval {
    lane == .display ? displayStuckAfter : stuckAfter
  }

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
    do {
      try FileManager.default.createDirectory(
        at: directory.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    } catch {
      throw SharedDirectoryControlError.requestFailed(
        "cannot create \(directory.deletingLastPathComponent().path): \(error.localizedDescription)")
    }
    // The two directories above must be ours and real directories: a link or
    // another user's directory there would let that user read the requests.
    for url in [controlRoot.deletingLastPathComponent(), controlRoot] {
      var info = stat()
      guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == getuid()
      else {
        throw SharedDirectoryControlError.requestFailed(
          "\(url.path) is not a directory of this user")
      }
      chmod(url.path, S_IRWXU)
    }
    guard mkdir(directory.path, S_IRWXU) == 0 else {
      throw SharedDirectoryControlError.requestFailed(
        "cannot create \(directory.path): \(String(cString: strerror(errno)))")
    }
    chmod(directory.path, S_IRWXU)

    // what an earlier registration left (it was not unregistered) goes
    dropLanes(of: directory.path)
    handlers[directory.path] = handler
    registration[directory.path, default: 0] += 1
    installSignalSourceIfNeeded()
    publishState()
    // Written last: its presence tells callers that SIGUSR2 is handled.
    do {
      try owner.save(directory.appendingPathComponent(ownerFileName))
    } catch {
      unregister(vmDirectory: vmDirectory)
      throw error
    }
  }

  /// Stops answering requests for the VM in `vmDirectory` and removes its files.
  /// Requests still queued for it are dropped unanswered (their directory is
  /// gone); one being answered ends on its own and is not answered either.
  static func unregister(vmDirectory: VMDirectory) {
    let directory = controlDirectory(for: vmDirectory)
    guard handlers.removeValue(forKey: directory.path) != nil else { return }
    dropLanes(of: directory.path)
    try? FileManager.default.removeItem(at: directory)
    // The signal stays ignored after the last VM: a late request must not
    // terminate a process that is shutting down.
    if handlers.isEmpty {
      signalSource?.cancel()
      signalSource = nil
      watchdog?.cancel()
      watchdog = nil
    }
    publishState()
  }

  /// Forgets the queued and running requests of the VM directory at path.
  private static func dropLanes(of path: String) {
    for key in queues.keys where key.directory == path {
      for item in queues.removeValue(forKey: key) ?? [] {
        taken.remove(item.request.id)
      }
    }
    for key in running.keys where key.directory == path {
      running[key] = nil
    }
    for (id, item) in answering where item.directory == path {
      answering[id] = nil
    }
  }

  private static func installSignalSourceIfNeeded() {
    if signalSource == nil {
      signal(controlSignal, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: controlSignal, queue: .main)
      source.setEventHandler {
        Task { @MainActor in
          processPendingRequests()
        }
      }
      signalSource = source
      source.resume()
    }
    if watchdog == nil {
      watchdog = makeWatchdog(interval: watchdogInterval, age: watchdogAge, untaken: untakenAge)
    }
  }

  /// The watchdog's timer. Made outside the main actor: its handler runs on
  /// a background queue, and a closure made on the main actor would be
  /// checked to run there.
  nonisolated static func makeWatchdog(
    interval: TimeInterval, age: TimeInterval, untaken: TimeInterval
  ) -> DispatchSourceTimer {
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    timer.schedule(deadline: .now() + interval, repeating: interval)
    timer.setEventHandler { watch(olderThan: age, untaken: untaken) }
    timer.resume()
    return timer
  }

  /// Takes every pending request of every registered VM, oldest first:
  /// answers the ones that change nothing at once, and queues the others in
  /// their lane.
  static func processPendingRequests() {
    for path in handlers.keys.sorted() {
      let directory = URL(fileURLWithPath: path, isDirectory: true)
      for requestURL in pendingRequestURLs(in: directory) {
        let id = String(requestURL.lastPathComponent.dropLast(requestSuffix.count))
        guard !taken.contains(id) else { continue }
        // The VM may have stopped while an earlier request was handled.
        guard handlers[path] != nil else { break }
        take(requestURL, id: id, in: directory)
      }
    }
    publishState()
  }

  private static func take(_ requestURL: URL, id: String, in directory: URL) {
    guard UUID(uuidString: id) != nil else {
      drop(requestURL, id: nil, reason: "its name is not a request id", in: directory)
      return
    }
    let data: Data
    switch readOwnFileResult(requestURL) {
    case .success(let read):
      data = read
    case .failure(let failure):
      drop(requestURL, id: id, reason: failure.reason, in: directory)
      return
    }
    let request: SharedDirectoryControlRequest
    do {
      request = try JSONDecoder().decode(SharedDirectoryControlRequest.self, from: data)
    } catch {
      Logger.warning(
        "Refused a shared directory request that cannot be read",
        metadata: ["id": id, "directory": directory.path])
      respond(
        SharedDirectoryControlResponse(id: id, error: undecodableRequestMessage(data)),
        in: directory)
      try? FileManager.default.removeItem(at: requestURL)
      return
    }
    guard request.id == id else {
      drop(requestURL, id: id, reason: "the id inside differs from its file name", in: directory)
      return
    }

    let key = LaneKey(directory: directory.path, lane: lane(of: request.action))
    let item = Queued(url: requestURL, data: data, request: request)
    if key.lane == .read {
      taken.insert(id)
      answering[id] = (directory.path, Running(id: id, action: request.action, started: Date()))
      Task { await answer(item, key: key) }
      return
    }
    taken.insert(id)
    queues[key, default: []].append(item)
    if let current = running[key], Date().timeIntervalSince(current.started) > stuckAfter(key.lane) {
      refuseQueued(key, behind: current, in: directory)
      return
    }
    drain(key)
  }

  /// Removes a request that cannot be taken, saying why in the log and, when its
  /// id is known, to its caller: nothing is dropped silently.
  private static func drop(_ url: URL, id: String?, reason: String, in directory: URL) {
    var metadata: Logger.Metadata = ["file": url.lastPathComponent, "reason": reason]
    if let id { metadata["id"] = id }
    Logger.warning("Dropped a shared directory request", metadata: metadata)
    if let id {
      respond(
        SharedDirectoryControlResponse(
          id: id, error: "The process running this VM dropped the request: \(reason)"),
        in: directory)
    }
    try? FileManager.default.removeItem(at: url)
  }

  /// Answers every request queued in the lane at once with why it is not
  /// made: the one running has run too long.
  private static func refuseQueued(_ key: LaneKey, behind current: Running, in directory: URL) {
    let seconds = Int(Date().timeIntervalSince(current.started))
    for item in queues.removeValue(forKey: key) ?? [] {
      defer { taken.remove(item.request.id) }
      // a caller that gave up is told nothing
      guard readOwnFile(item.url) == item.data else {
        Logger.info(
          "Dropped a withdrawn shared directory request",
          metadata: ["action": item.request.action.rawValue, "id": item.request.id])
        try? FileManager.default.removeItem(at: item.url)
        continue
      }
      Logger.warning(
        "Refused a shared directory request: an earlier one has not finished",
        metadata: [
          "action": item.request.action.rawValue, "id": item.request.id,
          "running": current.action.rawValue, "seconds": "\(seconds)",
        ])
      respond(
        SharedDirectoryControlResponse(
          id: item.request.id, error: stuckMessage(current.action, seconds: seconds)),
        in: directory)
      try? FileManager.default.removeItem(at: item.url)
    }
    publishState()
  }

  /// What a change is refused with while an earlier one of its lane runs on.
  nonisolated static func stuckMessage(_ action: SharedDirectoryAction, seconds: Int) -> String {
    "The process running this VM has been handling an earlier '\(action.rawValue)' request "
      + "for \(seconds) seconds and takes no other until it finishes. "
      + "If this lasts, stop the VM and start it again."
  }

  /// Starts the next queued request of the lane, unless one runs.
  private static func drain(_ key: LaneKey) {
    guard running[key] == nil, var queue = queues[key], !queue.isEmpty else { return }
    let next = queue.removeFirst()
    queues[key] = queue.isEmpty ? nil : queue
    let mark = Running(id: next.request.id, action: next.request.action, started: Date())
    running[key] = mark
    publishState()
    // the requests queued behind it are refused once it turns out stuck,
    // also when no other request comes
    let directory = URL(fileURLWithPath: key.directory, isDirectory: true)
    Task {
      try? await Task.sleep(nanoseconds: UInt64(stuckAfter(key.lane) * 1_000_000_000) + 1_000_000)
      if let still = running[key], still.id == mark.id, queues[key] != nil {
        refuseQueued(key, behind: still, in: directory)
      }
    }
    Task {
      await answer(next, key: key)
      // unregistered meanwhile, maybe registered again: not ours to clear
      if running[key]?.id == mark.id {
        running[key] = nil
      }
      publishState()
      drain(key)
    }
  }

  private static func answer(_ item: Queued, key: LaneKey) async {
    let request = item.request
    defer {
      taken.remove(request.id)
      answering[request.id] = nil
      try? FileManager.default.removeItem(at: item.url)
      publishState()
    }
    let directory = URL(fileURLWithPath: key.directory, isDirectory: true)
    let logged = key.lane != .read
    // A caller that stopped waiting withdrew its request (or it grew stale):
    // a change it was told failed must not be made now.
    if logged, readOwnFile(item.url) != item.data {
      Logger.info(
        "Dropped a withdrawn shared directory request",
        metadata: ["action": request.action.rawValue, "id": request.id])
      return
    }
    guard let handler = handlers[key.directory] else { return }
    let generation = registration[key.directory]
    if logged {
      Logger.info(
        "Handling a shared directory request",
        metadata: ["action": request.action.rawValue, "id": request.id])
    }
    let started = Date()
    let response = await handler(request)
    let ms = Int(Date().timeIntervalSince(started) * 1000)
    if logged || ms > 1000 || response.error != nil {
      var metadata: Logger.Metadata = [
        "action": request.action.rawValue, "id": request.id, "ms": "\(ms)",
      ]
      if let error = response.error {
        metadata["error"] = error
      }
      Logger.info("Answered a shared directory request", metadata: metadata)
    }
    // The directory disappears when the VM stops; then nobody is told, also
    // when the VM was started again meanwhile.
    guard handlers[key.directory] != nil, registration[key.directory] == generation else { return }
    respond(response, in: directory)
  }

  private static func respond(_ response: SharedDirectoryControlResponse, in directory: URL) {
    guard let encoded = try? JSONEncoder().encode(response) else { return }
    try? encoded.write(
      to: directory.appendingPathComponent(response.id + responseSuffix), options: .atomic)
  }

  // MARK: Watchdog

  /// What the watchdog, off the main actor, knows of the owner's state.
  private final class WatchState: @unchecked Sendable {
    let lock = NSLock()
    var directories: [String] = []
    var taken: Swift.Set<String> = []
    var running: [(id: String, action: String, started: Date)] = []
    /// Request ids and running changes already logged.
    var logged: Swift.Set<String> = []
  }

  private nonisolated static let watchState = WatchState()

  private static func publishState() {
    let directories = handlers.keys.sorted()
    let ids = taken
    let now = (Array(running.values) + answering.values.map(\.run))
      .map { (id: $0.id, action: $0.action.rawValue, started: $0.started) }
    watchState.lock.lock()
    watchState.directories = directories
    watchState.taken = ids
    watchState.running = now
    watchState.lock.unlock()
  }

  /// Logs, once each, a request file that waited `untaken` seconds without
  /// being taken (the main actor or the signal does not reach the owner) and
  /// a change that has run `age` seconds (an awaited step does not finish).
  nonisolated static func watch(olderThan age: TimeInterval, untaken: TimeInterval) {
    watchState.lock.lock()
    let directories = watchState.directories
    let ids = watchState.taken
    let running = watchState.running
    let logged = watchState.logged
    watchState.lock.unlock()

    let now = Date()
    var newlyLogged: [String] = []
    // what is still there to be logged: the rest is forgotten
    var present = Swift.Set(running.map(\.id))
    for item in running where !logged.contains(item.id) {
      let seconds = now.timeIntervalSince(item.started)
      guard seconds >= age else { continue }
      Logger.warning(
        "Still handling a shared directory request",
        metadata: ["action": item.action, "id": item.id, "seconds": "\(Int(seconds))"])
      newlyLogged.append(item.id)
    }
    let keys: [URLResourceKey] = [.contentModificationDateKey]
    for path in directories {
      let entries: [URL]
      do {
        entries = try FileManager.default.contentsOfDirectory(
          at: URL(fileURLWithPath: path, isDirectory: true), includingPropertiesForKeys: keys)
      } catch {
        let mark = "listing:" + path
        present.insert(mark)
        if !logged.contains(mark) {
          Logger.warning(
            "Cannot list the shared directory control directory",
            metadata: ["directory": path, "error": error.localizedDescription])
          newlyLogged.append(mark)
        }
        continue
      }
      for url in entries where url.lastPathComponent.hasSuffix(requestSuffix) {
        let id = String(url.lastPathComponent.dropLast(requestSuffix.count))
        present.insert(id)
        guard !ids.contains(id), !logged.contains(id),
          let date = (try? url.resourceValues(forKeys: Swift.Set(keys)))?.contentModificationDate,
          now.timeIntervalSince(date) >= untaken
        else { continue }
        Logger.warning(
          "A shared directory request waits without being taken",
          metadata: ["id": id, "seconds": "\(Int(now.timeIntervalSince(date)))"])
        newlyLogged.append(id)
      }
    }
    watchState.lock.lock()
    watchState.logged.formIntersection(present)
    watchState.logged.formUnion(newlyLogged)
    watchState.lock.unlock()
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
    let entries: [URL]
    do {
      entries = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: keys)
    } catch {
      Logger.warning(
        "Cannot list the shared directory control directory",
        metadata: ["directory": directory.path, "error": error.localizedDescription])
      return []
    }

    let now = Date()
    var pending: [(url: URL, date: Date)] = []
    for url in entries {
      let name = url.lastPathComponent
      guard name.hasSuffix(requestSuffix) || name.hasSuffix(responseSuffix) else { continue }
      let date =
        (try? url.resourceValues(forKeys: Swift.Set(keys)))?.contentModificationDate
        ?? .distantPast
      if now.timeIntervalSince(date) > staleFileAge {
        Logger.warning(
          "Dropped a stale shared directory file",
          metadata: [
            "file": name, "seconds": "\(Int(now.timeIntervalSince(date)))",
            "reason": "older than \(Int(staleFileAge)) seconds",
          ])
        try? FileManager.default.removeItem(at: url)
      } else if name.hasSuffix(requestSuffix) {
        pending.append((url, date))
      }
    }
    return pending.sorted { ($0.date, $0.url.path) < ($1.date, $1.url.path) }.map(\.url)
  }

  /// Reads a small regular file owned by the current user; nil for anything else.
  private nonisolated static func readOwnFile(_ url: URL) -> Data? {
    try? readOwnFileResult(url).get()
  }

  struct ReadFailure: Error, Equatable {
    let reason: String
  }

  /// Like `readOwnFile`, saying why a file is refused.
  nonisolated static func readOwnFileResult(_ url: URL) -> Result<Data, ReadFailure> {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      return .failure(ReadFailure(reason: "cannot stat it: \(String(cString: strerror(errno)))"))
    }
    guard info.st_mode & S_IFMT == S_IFREG else {
      return .failure(ReadFailure(reason: "it is not a regular file"))
    }
    guard info.st_uid == getuid() else {
      return .failure(
        ReadFailure(reason: "it is owned by user \(info.st_uid), not by user \(getuid())"))
    }
    guard info.st_size <= maximumRequestSize else {
      return .failure(ReadFailure(reason: "it is larger than \(maximumRequestSize) bytes"))
    }
    do {
      return .success(try Data(contentsOf: url))
    } catch {
      return .failure(ReadFailure(reason: "cannot read it: \(error.localizedDescription)"))
    }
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
    timeout: TimeInterval? = nil,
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

    let deadline = Date().addingTimeInterval(timeout ?? Self.timeout(of: request.action))
    // signalled again now and then: a request the owner did not see a signal
    // for (none should be lost, but it costs nothing) is still taken
    var nextSignal = Date().addingTimeInterval(1)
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
      if Date() >= nextSignal {
        kill(owner.pid, controlSignal)
        nextSignal = Date().addingTimeInterval(1)
      }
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

  /// The control directory of the VM in `vmDirectory`: in the user's own
  /// Application Support, named by a hash of the VM directory's canonical
  /// path (symbolic links resolved), so the owner and every caller reach the
  /// same one. It is not in the VM directory: that may be on a volume
  /// mounted with `noowners`, where `stat` reports another owner for every
  /// file and the ownership checks refuse every request.
  nonisolated static func controlDirectory(for vmDirectory: VMDirectory) -> URL {
    controlDirectory(forVMPath: vmDirectory.dir.url.path)
  }

  nonisolated static func controlDirectory(forVMPath path: String, root: URL = controlRoot) -> URL {
    let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path
    let digest = SHA256.hash(data: Data(canonical.utf8))
    let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    return root.appendingPathComponent(name, isDirectory: true)
  }
}
