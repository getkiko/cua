import Darwin
import Foundation
import Testing
import Virtualization

@testable import lume

// MARK: - Helpers

@MainActor
private final class SilentDisplayPresenter: VMDisplayPresenter {
  private(set) var showCount = 0
  func show(context: VMDisplayContext) async throws { showCount += 1 }
  func hide() {}
}

/// A VM directory with the files `VM.run` needs, inside a fresh temporary root.
private func makeSharedDirectoryTestVM() throws -> (root: URL, context: VMDirContext) {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("lume-share-\(UUID().uuidString)")
  let vmURL = root.appendingPathComponent("vm-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: vmURL, withIntermediateDirectories: true)
  let directory = VMDirectory(Path(vmURL.path))
  try Data(repeating: 0, count: 1024).write(to: directory.diskPath.url)
  try Data(repeating: 0, count: 1024).write(to: directory.nvramPath.url)

  var config = try VMConfig(
    os: "mock-os", cpuCount: 1, memorySize: 1024, diskSize: 1024, display: "1024x768")
  config.setMacAddress("00:11:22:33:44:55")
  try directory.saveConfig(config)
  try Data().write(to: directory.dir.file(".initialized").url)

  return (
    root,
    VMDirContext(dir: directory, config: config, home: Home(fileManager: .default), storage: nil)
  )
}

/// Creates `root/<components>` and returns its path with symlinks resolved.
private func makeHostDirectory(_ root: URL, _ components: String...) throws -> String {
  let url = components.reduce(root) { $0.appendingPathComponent($1) }
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return SharedDirectory.canonicalHostPath(url.path)
}

@MainActor
private func waitUntil(
  timeout: Duration = .seconds(5),
  _ condition: @escaping @MainActor () -> Bool
) async throws {
  let clock = ContinuousClock()
  let deadline = clock.now.advanced(by: timeout)
  while !condition() {
    guard clock.now < deadline else {
      Issue.record("Timed out waiting for a condition")
      return
    }
    try await Task.sleep(for: .milliseconds(10))
  }
}

/// Runs a mock VM for the duration of `body`, then stops it like a guest shutdown.
@MainActor
private func withRunningVM(
  sharedDirectories: [SharedDirectory] = [],
  _ body: @MainActor (VM, MockVMVirtualizationService, URL) async throws -> Void
) async throws {
  let (root, context) = try makeSharedDirectoryTestVM()
  defer { try? FileManager.default.removeItem(at: root) }

  let service = MockVMVirtualizationService()
  let vnc = MockVNCService(vmDirectory: context.dir)
  let presenter = SilentDisplayPresenter()
  let vm = MockVM(
    vmDirContext: context,
    virtualizationServiceFactory: { _ in service },
    vncServiceFactory: { _ in vnc },
    displayPresenterFactory: { _, _ in presenter }
  )
  let runTask = Task {
    try await vm.run(displayMode: .none, sharedDirectories: sharedDirectories, mount: nil)
  }
  try await waitUntil {
    presenter.showCount == 1
      && FileManager.default.fileExists(
        atPath: SharedDirectoryControlService.controlDirectory(for: context.dir)
          .appendingPathComponent(SharedDirectoryControlService.ownerFileName).path)
  }

  do {
    try await body(vm, service, root)
  } catch {
    service.simulateGuestStop()
    try? await runTask.value
    throw error
  }
  service.simulateGuestStop()
  try await runTask.value
}

private let automountTag = VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag

private struct FixedProbe: RunLockProbe {
  let pids: [pid_t]?
  func lockHolderPIDs(ofFileAt path: String) -> [pid_t]? { pids }
}

// MARK: - Wire format

@Test("Shared directory requests and responses keep their JSON shape")
func sharedDirectoryWireFormat() throws {
  let request = SharedDirectoryControlRequest(
    id: "0E0F6C1B-6C3B-4E0C-9C0E-2F4B0A1D2E3F", action: .add, hostPath: "/tmp/docs",
    readOnly: true)
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  #expect(
    String(decoding: try encoder.encode(request), as: UTF8.self)
      == #"{"action":"add","hostPath":"/tmp/docs","id":"0E0F6C1B-6C3B-4E0C-9C0E-2F4B0A1D2E3F","readOnly":true}"#
  )
  #expect(
    try JSONDecoder().decode(
      SharedDirectoryControlRequest.self, from: try encoder.encode(request)) == request)

  // `list` needs neither a path nor an access mode.
  let list = try JSONDecoder().decode(
    SharedDirectoryControlRequest.self, from: Data(#"{"id":"x","action":"list"}"#.utf8))
  #expect(list == SharedDirectoryControlRequest(id: "x", action: .list))
  #expect(
    (try? JSONDecoder().decode(
      SharedDirectoryControlRequest.self, from: Data(#"{"id":"x","action":"format"}"#.utf8)))
      == nil)

  let directory = SharedDirectoryInfo(hostPath: "/tmp/docs", guestName: "docs (2)", readOnly: true)
  let response = SharedDirectoryControlResponse(
    id: request.id, directory: directory, directories: [directory])
  #expect(
    String(decoding: try encoder.encode(response), as: UTF8.self)
      == #"{"directories":[{"guestName":"docs (2)","hostPath":"/tmp/docs","readOnly":true}],"directory":{"guestName":"docs (2)","hostPath":"/tmp/docs","readOnly":true},"id":"0E0F6C1B-6C3B-4E0C-9C0E-2F4B0A1D2E3F"}"#
  )
  #expect(
    try JSONDecoder().decode(
      SharedDirectoryControlResponse.self, from: try encoder.encode(response)) == response)
  #expect(directory.macOSGuestPath == "/Volumes/My Shared Files/docs (2)")
}

@Test("Guest names follow the share's de-duplication, in order")
func guestDirectoryNamesAreDeduplicated() throws {
  let directories = [
    SharedDirectory(hostPath: "/tmp/a/docs", tag: automountTag, readOnly: false),
    SharedDirectory(hostPath: "/tmp/b/docs", tag: automountTag, readOnly: true),
    SharedDirectory(hostPath: "/tmp/c/docs/", tag: automountTag, readOnly: false),
    SharedDirectory(hostPath: "/tmp/.lume-live-share", tag: automountTag, readOnly: true),
  ]
  #expect(
    BaseVirtualizationService.guestDirectoryNames(for: directories)
      == ["docs", "docs (2)", "docs (3)", ".lume-live-share"])
  let live = BaseVirtualizationService.guestDirectoryNames(
    for: directories, withLiveUpdatePlaceholder: true)
  #expect(live == ["docs", "docs (2)", "docs (3)", ".lume-live-share (2)"])

  // The names reported are the keys of the share that is handed to the framework.
  let share = try #require(
    BaseVirtualizationService.createDirectoryShare(directories, withLiveUpdatePlaceholder: true)
      as? VZMultipleDirectoryShare)
  #expect(Swift.Set(share.directories.keys) == Swift.Set(live + [".lume-live-share"]))
  #expect(share.directories["docs (2)"]?.url.path == "/tmp/b/docs")
  #expect(share.directories["docs (2)"]?.isReadOnly == true)
}

@Test("Text output lists access, guest name and host path")
func sharedDirectoryTable() {
  #expect(SharedDirectoryPrinter.table([]) == "No shared directories")
  let table = SharedDirectoryPrinter.table([
    SharedDirectoryInfo(hostPath: "/Users/me/docs", guestName: "docs", readOnly: false),
    SharedDirectoryInfo(hostPath: "/Volumes/x/docs", guestName: "docs (2)", readOnly: true),
  ])
  #expect(
    table == """
      access      guest name  host path
      read-write  docs        /Users/me/docs
      read-only   docs (2)    /Volumes/x/docs
      """)
  #expect(SharedDirectoryPrinter.absolutePath("/tmp/a/../b/") == "/tmp/b")
  #expect(
    SharedDirectoryPrinter.absolutePath("sub/dir")
      == URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
      .appendingPathComponent("sub/dir").standardizedFileURL.path)
}

// MARK: - Owner side: the VM

@MainActor
@Test("A running VM adds, updates, lists and removes shared directories on request")
func runningVMHandlesSharedDirectoryRequests() async throws {
  try await withRunningVM { vm, service, root in
    let first = try makeHostDirectory(root, "a", "docs")
    let second = try makeHostDirectory(root, "b", "docs")

    let added = await vm.handleSharedDirectoryRequest(.add(hostPath: first, readOnly: false))
    #expect(added.error == nil)
    #expect(
      added.directory == SharedDirectoryInfo(hostPath: first, guestName: "docs", readOnly: false))
    #expect(added.directories == [added.directory])

    let duplicateName = await vm.handleSharedDirectoryRequest(
      .add(hostPath: second, readOnly: true))
    #expect(
      duplicateName.directory
        == SharedDirectoryInfo(hostPath: second, guestName: "docs (2)", readOnly: true))
    #expect(service.sharedDirectories.map(\.hostPath) == [first, second])
    #expect(service.sharedDirectories.allSatisfy { $0.tag == automountTag })

    // Sharing again changes the access and keeps the guest name.
    let updated = await vm.handleSharedDirectoryRequest(.add(hostPath: first, readOnly: true))
    #expect(
      updated.directory == SharedDirectoryInfo(hostPath: first, guestName: "docs", readOnly: true))
    #expect(updated.directories.map(\.guestName) == ["docs", "docs (2)"])
    #expect(service.sharedDirectories.map(\.readOnly) == [true, true])

    let listed = await vm.handleSharedDirectoryRequest(.list)
    #expect(listed.directory == nil)
    #expect(listed.directories == updated.directories)

    // The session marker other processes read follows the live state.
    #expect(service.updateSharedDirectoriesCallCount == 3)

    let removed = await vm.handleSharedDirectoryRequest(.remove(hostPath: first))
    #expect(removed.error == nil)
    #expect(removed.directory?.hostPath == first)
    #expect(
      removed.directories
        == [SharedDirectoryInfo(hostPath: second, guestName: "docs", readOnly: true)])
    #expect(service.sharedDirectories.map(\.hostPath) == [second])
  }
}

@MainActor
@Test("Directories given at start are listed and can be removed; symlinks name the same share")
func startupDirectoriesAndSymlinks() async throws {
  let (hostRoot, _) = try makeSharedDirectoryTestVM()
  defer { try? FileManager.default.removeItem(at: hostRoot) }
  let startup = try makeHostDirectory(hostRoot, "startup")
  let link = hostRoot.appendingPathComponent("link")
  try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: startup)

  try await withRunningVM(
    sharedDirectories: [SharedDirectory(hostPath: link.path, tag: automountTag, readOnly: true)]
  ) { vm, service, _ in
    // Reported with symlinks resolved, under the name the guest got at boot.
    #expect(
      vm.sharedDirectoryInfos
        == [SharedDirectoryInfo(hostPath: startup, guestName: "link", readOnly: true)])

    // The resolved path addresses the same share instead of adding a second one.
    let updated = await vm.handleSharedDirectoryRequest(.add(hostPath: startup, readOnly: false))
    #expect(updated.error == nil)
    #expect(updated.directories.count == 1)
    #expect(updated.directories.first?.hostPath == startup)
    #expect(updated.directories.first?.readOnly == false)

    let removed = await vm.handleSharedDirectoryRequest(.remove(hostPath: link.path))
    #expect(removed.error == nil)
    #expect(removed.directories.isEmpty)
    #expect(service.sharedDirectories.isEmpty)
  }
}

@MainActor
@Test("Invalid requests are refused and leave the shared directories unchanged")
func invalidSharedDirectoryRequests() async throws {
  try await withRunningVM { vm, service, root in
    let shared = try makeHostDirectory(root, "shared")
    _ = await vm.handleSharedDirectoryRequest(.add(hostPath: shared, readOnly: false))
    let file = root.appendingPathComponent("file.txt")
    try Data("x".utf8).write(to: file)

    let requests: [(SharedDirectoryControlRequest, String)] = [
      (.add(hostPath: "relative/dir", readOnly: false), "absolute host path"),
      (SharedDirectoryControlRequest(action: .add), "absolute host path"),
      (
        .add(hostPath: root.appendingPathComponent("missing").path, readOnly: false),
        "does not exist or is not a directory"
      ),
      (.add(hostPath: file.path, readOnly: false), "does not exist or is not a directory"),
      // The framework would raise an exception for this entry name.
      (.add(hostPath: "/", readOnly: true), "is not a valid shared directory name"),
      (.remove(hostPath: root.path), "is not shared with this VM"),
      (SharedDirectoryControlRequest(action: .remove), "absolute host path"),
    ]
    for (request, expected) in requests {
      let response = await vm.handleSharedDirectoryRequest(request)
      #expect(response.id == request.id)
      #expect(response.error?.contains(expected) == true, "\(request): \(response)")
      #expect(response.directory == nil)
      #expect(response.directories.map(\.hostPath) == [shared])
    }
    #expect(service.updateSharedDirectoriesCallCount == 1)

    // A failure in the virtualization layer is reported, not applied.
    await service.configure(shouldFail: true)
    let other = try makeHostDirectory(root, "other")
    let failed = await vm.handleSharedDirectoryRequest(.add(hostPath: other, readOnly: false))
    #expect(failed.error?.contains("Mock operation failed") == true)
    #expect(failed.directories.map(\.hostPath) == [shared])
    let failedRemove = await vm.handleSharedDirectoryRequest(.remove(hostPath: shared))
    #expect(failedRemove.error?.contains("Mock operation failed") == true)
    #expect(vm.sharedDirectoryInfos.map(\.hostPath) == [shared])
    await service.configure(shouldFail: false)
  }
}

// MARK: - Control channel

@MainActor
@Test("A running VM owns a private control directory and removes it when it stops")
func controlDirectoryLifecycle() async throws {
  var controlDirectory: URL?
  try await withRunningVM { vm, _, _ in
    let directory = SharedDirectoryControlService.controlDirectory(for: vm.vmDirContext.dir)
    controlDirectory = directory
    var info = stat()
    #expect(lstat(directory.path, &info) == 0)
    #expect(info.st_mode & S_IFMT == S_IFDIR)
    #expect(info.st_mode & 0o777 == 0o700)
    #expect(info.st_uid == getuid())
    #expect(
      RunOwner.load(directory.appendingPathComponent("owner.json")) == RunOwner.current())

    // A request from this process is answered without files or signals.
    let host = try makeHostDirectory(directory.deletingLastPathComponent(), "host")
    let response = try await SharedDirectoryControlService.send(
      .add(hostPath: host, readOnly: true), to: vm.vmDirContext.dir)
    #expect(response.directory?.guestName == "host")
    await #expect(throws: SharedDirectoryControlError.self) {
      try await SharedDirectoryControlService.send(
        .remove(hostPath: "/not/shared"), to: vm.vmDirContext.dir)
    }
  }
  let directory = try #require(controlDirectory)
  #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@MainActor
@Test("The owner answers request files when another process signals it")
func ownerAnswersSignalledRequests() async throws {
  let (root, context) = try makeSharedDirectoryTestVM()
  defer { try? FileManager.default.removeItem(at: root) }

  // Left by an earlier owner: must be gone before any request is read.
  let directory = SharedDirectoryControlService.controlDirectory(for: context.dir)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  let leftover = directory.appendingPathComponent("\(UUID().uuidString).request.json")
  try JSONEncoder().encode(SharedDirectoryControlRequest.list).write(to: leftover)

  var handled: [SharedDirectoryControlRequest] = []
  try SharedDirectoryControlService.register(vmDirectory: context.dir) { request in
    handled.append(request)
    return SharedDirectoryControlResponse(
      id: request.id,
      directories: [
        SharedDirectoryInfo(
          hostPath: request.hostPath ?? "-", guestName: request.action.rawValue,
          readOnly: request.readOnly ?? false)
      ])
  }
  defer { SharedDirectoryControlService.unregister(vmDirectory: context.dir) }
  #expect(!FileManager.default.fileExists(atPath: leftover.path))

  let requests = [
    SharedDirectoryControlRequest.add(hostPath: "/tmp/one", readOnly: true),
    SharedDirectoryControlRequest.list,
  ]
  for request in requests {
    try JSONEncoder().encode(request).write(
      to: directory.appendingPathComponent("\(request.id).request.json"), options: .atomic)
  }
  // Files the owner must not treat as requests.
  try Data("{}".utf8).write(to: directory.appendingPathComponent("not-a-uuid.request.json"))
  let mismatched = UUID().uuidString
  try JSONEncoder().encode(SharedDirectoryControlRequest.list).write(
    to: directory.appendingPathComponent("\(mismatched).request.json"))
  let malformed = UUID().uuidString
  try Data("not json".utf8).write(
    to: directory.appendingPathComponent("\(malformed).request.json"))
  let abandoned = directory.appendingPathComponent("\(UUID().uuidString).response.json")
  try Data("{}".utf8).write(to: abandoned)
  try FileManager.default.setAttributes(
    [.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: abandoned.path)

  // One real signal from another process, as `lume share` sends it.
  let signaller = Process()
  signaller.executableURL = URL(fileURLWithPath: "/bin/kill")
  signaller.arguments = ["-USR2", String(getpid())]
  try signaller.run()
  signaller.waitUntilExit()
  #expect(signaller.terminationStatus == 0)

  func response(_ id: String) -> SharedDirectoryControlResponse? {
    guard
      let data = try? Data(
        contentsOf: directory.appendingPathComponent("\(id).response.json"))
    else { return nil }
    return try? JSONDecoder().decode(SharedDirectoryControlResponse.self, from: data)
  }
  try await waitUntil {
    requests.allSatisfy { response($0.id) != nil } && response(malformed) != nil
  }

  #expect(Swift.Set(handled.map(\.id)) == Swift.Set(requests.map(\.id)))
  #expect(response(requests[0].id)?.directories.first?.hostPath == "/tmp/one")
  #expect(response(requests[0].id)?.directories.first?.guestName == "add")
  #expect(response(requests[1].id)?.directories.first?.guestName == "list")
  #expect(response(malformed)?.error == "Malformed shared directory request")
  #expect(response(mismatched) == nil)
  let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  #expect(!remaining.contains { $0.hasSuffix(".request.json") })
  #expect(!FileManager.default.fileExists(atPath: abandoned.path))
}

/// A stand-in for the process that owns a VM: it holds the run lock on
/// `config.json` and answers request files on SIGUSR2 (`answer`), ignores the
/// signal (`ignore`), or exits on it (`exit`).
private func startForeignOwner(
  config: URL, directory: URL, mode: String
) throws -> (process: Process, owner: RunOwner) {
  let ready = Pipe()
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
  process.arguments = [
    "-e",
    """
    $| = 1;
    my ($config, $dir, $mode) = @ARGV;
    open(my $file, '<', $config) or die $!;
    flock($file, 6) or die $!;
    my $pending = 0;
    $SIG{USR2} = $mode eq 'ignore' ? 'IGNORE' : sub { $pending = 1; };
    print '1';
    while (1) {
      select(undef, undef, undef, 0.01);
      next unless $pending;
      exit 0 if $mode eq 'exit';
      $pending = 0;
      opendir(my $handle, $dir) or next;
      for my $name (readdir($handle)) {
        next unless $name =~ /^(.+)\\.request\\.json$/;
        my $id = $1;
        open(my $in, '<', "$dir/$name") or next;
        local $/;
        my $body = <$in>;
        close($in);
        my ($action) = $body =~ /"action":"(\\w+)"/;
        open(my $out, '>', "$dir/$id.tmp") or next;
        print $out qq({"id":"$id","directories":[{"hostPath":"/from/owner","guestName":"$action","readOnly":true}]});
        close($out);
        rename("$dir/$id.tmp", "$dir/$id.response.json");
        unlink("$dir/$name");
      }
      closedir($handle);
    }
    """, config.path, directory.path, mode,
  ]
  process.standardOutput = ready
  try process.run()
  _ = ready.fileHandleForReading.readData(ofLength: 1)
  guard let owner = RunOwner.current(process.processIdentifier) else {
    kill(process.processIdentifier, SIGKILL)
    throw SharedDirectoryControlError.requestFailed("cannot identify the test owner")
  }
  return (process, owner)
}

@MainActor
@Test("A caller reaches the verified owning process through request files and SIGUSR2")
func callerReachesForeignOwner() async throws {
  let (root, context) = try makeSharedDirectoryTestVM()
  defer { try? FileManager.default.removeItem(at: root) }
  let vmDirectory = context.dir
  let directory = SharedDirectoryControlService.controlDirectory(for: vmDirectory)
  try FileManager.default.createDirectory(
    at: directory, withIntermediateDirectories: true,
    attributes: [.posixPermissions: 0o700])
  let record = directory.appendingPathComponent("owner.json")

  // Nothing runs the VM, and nothing wrote an owner record: never signal.
  await #expect(throws: SharedDirectoryControlError.unavailable) {
    try await SharedDirectoryControlService.send(.list, to: vmDirectory)
  }

  let (process, owner) = try startForeignOwner(
    config: vmDirectory.configPath.url, directory: directory, mode: "answer")
  defer {
    kill(process.processIdentifier, SIGKILL)
    process.waitUntilExit()
  }

  // The lock holder alone is not enough: it must have announced itself (an
  // older lume would be terminated by SIGUSR2).
  #expect(!SharedDirectoryControlService.isAvailable(vmDirectory: vmDirectory))

  // A record whose start time does not match (a crashed owner whose PID was
  // reused) is refused, as is a PID that does not hold the run lock.
  try RunOwner(pid: owner.pid, seconds: owner.seconds + 1, microseconds: owner.microseconds)
    .save(record)
  #expect(!SharedDirectoryControlService.isAvailable(vmDirectory: vmDirectory))
  try owner.save(record)
  #expect(
    !SharedDirectoryControlService.isAvailable(
      vmDirectory: vmDirectory, probe: FixedProbe(pids: [getpid()])))

  // Verified with the real lsof probe; answered across processes.
  #expect(SharedDirectoryControlService.isAvailable(vmDirectory: vmDirectory))
  let request = SharedDirectoryControlRequest.remove(hostPath: "/tmp/x")
  let response = try await SharedDirectoryControlService.send(request, to: vmDirectory)
  #expect(response.id == request.id)
  #expect(
    response.directories
      == [SharedDirectoryInfo(hostPath: "/from/owner", guestName: "remove", readOnly: true)])

  // Concurrent callers each get their own answer.
  async let first = SharedDirectoryControlService.send(.list, to: vmDirectory)
  async let second = SharedDirectoryControlService.send(
    .add(hostPath: "/tmp/y", readOnly: false), to: vmDirectory)
  let answers = try await [first, second]
  #expect(answers.map { $0.directories.first?.guestName } == ["list", "add"])

  // Nothing is left behind.
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["owner.json"])
}

@MainActor
@Test("A caller gives up on an owner that does not answer or exits")
func callerTimesOutOrSeesOwnerExit() async throws {
  for (mode, expected) in [
    ("ignore", SharedDirectoryControlError.timedOut),
    ("exit", SharedDirectoryControlError.requestFailed("the VM process exited")),
  ] {
    let (root, context) = try makeSharedDirectoryTestVM()
    defer { try? FileManager.default.removeItem(at: root) }
    let vmDirectory = context.dir
    let directory = SharedDirectoryControlService.controlDirectory(for: vmDirectory)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let (process, owner) = try startForeignOwner(
      config: vmDirectory.configPath.url, directory: directory, mode: mode)
    defer {
      kill(process.processIdentifier, SIGKILL)
      process.waitUntilExit()
    }
    try owner.save(directory.appendingPathComponent("owner.json"))

    await #expect(throws: expected) {
      try await SharedDirectoryControlService.send(.list, to: vmDirectory, timeout: 0.5)
    }
    // The request is withdrawn so it cannot be applied later.
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["owner.json"])
  }
}
