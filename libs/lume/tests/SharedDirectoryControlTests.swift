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
private func makeSharedDirectoryTestVM(
  shareSlots: Int = 0
) throws -> (root: URL, context: VMDirContext) {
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
  config.shareSlots = shareSlots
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

/// Waits long: the whole suite at once keeps the main queue, on which the
/// owner answers, busy for up to 10 s.
@MainActor
private func waitUntil(
  timeout: Duration = .seconds(30),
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
  shareSlots: Int = 0,
  _ body: @MainActor (VM, MockVMVirtualizationService, URL) async throws -> Void
) async throws {
  let (root, context) = try makeSharedDirectoryTestVM(shareSlots: shareSlots)
  defer { try? FileManager.default.removeItem(at: root) }

  let service = MockVMVirtualizationService()
  let vnc = MockVNCService(vmDirectory: context.dir)
  let presenter = SilentDisplayPresenter()
  let vm = MockVM(
    vmDirContext: context,
    virtualizationServiceFactory: { configuration in
      // The slots the VM is configured with reach the device configuration.
      #expect(configuration.shareSlots == shareSlots)
      return service
    },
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
      == #"{"directories":[{"guestName":"docs (2)","hostPath":"/tmp/docs","kind":"automount","readOnly":true}],"directory":{"guestName":"docs (2)","hostPath":"/tmp/docs","kind":"automount","readOnly":true},"id":"0E0F6C1B-6C3B-4E0C-9C0E-2F4B0A1D2E3F"}"#
  )
  #expect(
    try JSONDecoder().decode(
      SharedDirectoryControlResponse.self, from: try encoder.encode(response)) == response)
  #expect(directory.macOSGuestPath == "/Volumes/My Shared Files/docs (2)")
  #expect(directory.macOSGuestMountCommand == nil)

  // Share slots extend the format with optional fields.
  let tagged = SharedDirectoryInfo(hostPath: "/Users/me/it's", tag: "lume-share-1", readOnly: false)
  let slotRequest = SharedDirectoryControlRequest(
    id: "x", action: .add, hostPath: "/Users/me/it's", readOnly: false, tag: "auto")
  #expect(
    String(decoding: try encoder.encode(slotRequest), as: UTF8.self)
      == #"{"action":"add","hostPath":"/Users/me/it's","id":"x","readOnly":false,"tag":"auto"}"#)
  let slotResponse = SharedDirectoryControlResponse(
    id: "x", directory: tagged, directories: [tagged],
    slots: SharedDirectorySlots(total: 2, free: ["lume-share-0"]))
  #expect(
    String(decoding: try encoder.encode(slotResponse), as: UTF8.self)
      == #"{"directories":[{"hostPath":"/Users/me/it's","kind":"tag","readOnly":false,"tag":"lume-share-1"}],"directory":{"hostPath":"/Users/me/it's","kind":"tag","readOnly":false,"tag":"lume-share-1"},"id":"x","slots":{"free":["lume-share-0"],"total":2}}"#
  )
  #expect(
    try JSONDecoder().decode(
      SharedDirectoryControlResponse.self, from: try encoder.encode(slotResponse))
      == slotResponse)
  #expect(tagged.macOSGuestPath == nil)
  #expect(tagged.macOSGuestMountCommand == #"mount_virtiofs lume-share-1 '/Users/me/it'\''s'"#)

  // The display actions and the display status travel on the same channel.
  let fullScreenRequest = SharedDirectoryControlRequest(id: "x", action: .showDisplayFullScreen)
  #expect(
    String(decoding: try encoder.encode(fullScreenRequest), as: UTF8.self)
      == #"{"action":"show-display-space","id":"x"}"#)
  #expect(SharedDirectoryControlRequest.showDisplayFullScreen().action == .showDisplayFullScreen)
  #expect(SharedDirectoryControlRequest.showDisplayFullScreen().screen == nil)
  // the screen travels with it
  let onScreen = SharedDirectoryControlRequest(id: "x", action: .showDisplayFullScreen, screen: 724_045_333)
  #expect(
    String(decoding: try encoder.encode(onScreen), as: UTF8.self)
      == #"{"action":"show-display-space","id":"x","screen":724045333}"#)
  #expect(SharedDirectoryControlRequest.showDisplayFullScreen(on: 7).screen == 7)
  // the action of an earlier lume, which covered the screen instead, is
  // another one, so that neither takes the other's
  #expect(throws: DecodingError.self) {
    try JSONDecoder().decode(
      SharedDirectoryControlRequest.self,
      from: Data(#"{"id":"x","action":"show-display-fullscreen"}"#.utf8))
  }
  #expect(
    try JSONDecoder().decode(
      SharedDirectoryControlRequest.self, from: Data(#"{"id":"x","action":"show-display-space"}"#.utf8))
      == fullScreenRequest)
  let exitRequest = SharedDirectoryControlRequest(id: "x", action: .exitDisplayFullScreen)
  #expect(
    String(decoding: try encoder.encode(exitRequest), as: UTF8.self)
      == #"{"action":"exit-display-fullscreen","id":"x"}"#)
  #expect(SharedDirectoryControlRequest.exitDisplayFullScreen.action == .exitDisplayFullScreen)
  #expect(
    try JSONDecoder().decode(
      SharedDirectoryControlRequest.self, from: Data(#"{"id":"x","action":"exit-display-fullscreen"}"#.utf8))
      == exitRequest)
  let status = SharedDirectoryControlResponse(
    id: "x", displayOpen: true, displayFullScreen: true, displayOwnerPID: 4242)
  #expect(
    String(decoding: try encoder.encode(status), as: UTF8.self)
      == #"{"directories":[],"displayFullScreen":true,"displayOpen":true,"displayOwnerPID":4242,"id":"x"}"#)
  #expect(
    try JSONDecoder().decode(SharedDirectoryControlResponse.self, from: try encoder.encode(status))
      == status)
  // an answer without the full-screen fields decodes to nil for them
  let plain = try JSONDecoder().decode(
    SharedDirectoryControlResponse.self,
    from: Data(#"{"id":"x","directories":[],"displayOpen":true}"#.utf8))
  #expect(plain.displayOpen == true && plain.displayFullScreen == nil && plain.displayOwnerPID == nil)

  // An owner that cannot read a request says why: an action it does not
  // know comes from a newer lume.
  let newer = SharedDirectoryControlService.undecodableRequestMessage(
    Data(#"{"id":"x","action":"show-display-everywhere"}"#.utf8))
  #expect(newer.contains("older than this lume"))
  #expect(newer.contains("'show-display-everywhere'"))
  #expect(newer.contains("Start the VM again"))
  #expect(
    SharedDirectoryControlService.undecodableRequestMessage(Data(#"{"id":"x"}"#.utf8))
      == "Malformed shared directory request")
  #expect(
    SharedDirectoryControlService.undecodableRequestMessage(Data("not json".utf8))
      == "Malformed shared directory request")
  // a known action with a wrong field is malformed, not newer
  #expect(
    SharedDirectoryControlService.undecodableRequestMessage(
      Data(#"{"id":"x","action":"add","readOnly":"yes"}"#.utf8))
      == "Malformed shared directory request")

  // An entry without `kind` (written before share slots existed) is an automount entry.
  #expect(
    try JSONDecoder().decode(
      SharedDirectoryInfo.self,
      from: Data(#"{"hostPath":"/tmp/docs","guestName":"docs (2)","readOnly":true}"#.utf8))
      == directory)
}

@MainActor
@Test("A running VM tells its display state and owner, refuses full screen without windows, and leaves it quietly")
func displayRequestsOnARunningVM() async throws {
  try await withRunningVM { vm, _, _ in
    let status = await vm.handleSharedDirectoryRequest(.displayStatus)
    #expect(status.error == nil)
    #expect(status.displayOpen == false)
    #expect(status.displayFullScreen == false)
    #expect(status.displayOwnerPID == getpid())

    // tests run without Lume's AppKit loop, as `lume serve` does: no
    // window, and no Dock icon, may come of it
    let fullScreen = await vm.handleSharedDirectoryRequest(.showDisplayFullScreen(on: 1))
    #expect(fullScreen.error?.contains("shows no windows") == true)
    let after = await vm.handleSharedDirectoryRequest(.displayStatus)
    #expect(after.displayOpen == false && after.displayFullScreen == false)

    // leaving full screen without a window is nothing to do: no error, and
    // no window comes of it
    let exit = await vm.handleSharedDirectoryRequest(.exitDisplayFullScreen)
    #expect(exit.error == nil)
    let afterExit = await vm.handleSharedDirectoryRequest(.displayStatus)
    #expect(afterExit.displayOpen == false && afterExit.displayFullScreen == false)
  }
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

@Test("Text output lists access, kind, guest name or tag, host path and the free slots")
func sharedDirectoryTable() throws {
  #expect(SharedDirectoryPrinter.table([], slots: nil) == "No shared directories")
  #expect(
    SharedDirectoryPrinter.table([], slots: SharedDirectorySlots(total: 0, free: []))
      == "No shared directories")
  let directories = [
    SharedDirectoryInfo(hostPath: "/Users/me/docs", guestName: "docs", readOnly: false),
    SharedDirectoryInfo(hostPath: "/Volumes/x/docs", guestName: "docs (2)", readOnly: true),
    SharedDirectoryInfo(hostPath: "/Users/me/app", tag: "lume-share-0", readOnly: false),
  ]
  let slots = SharedDirectorySlots(total: 4, free: ["lume-share-1", "lume-share-2", "lume-share-3"])
  #expect(
    SharedDirectoryPrinter.table(directories, slots: slots) == """
      access      kind       name or tag   host path
      read-write  automount  docs          /Users/me/docs
      read-only   automount  docs (2)      /Volumes/x/docs
      read-write  tag        lume-share-0  /Users/me/app
      Share slots: 3 of 4 free
      """)

  let listing = SharedDirectoryPrinter.Listing(
    SharedDirectoryControlResponse(id: "x", directories: [directories[2]], slots: slots))
  #expect(
    try SharedDirectoryPrinter.json(listing) == """
      {
        "directories" : [
          {
            "hostPath" : "/Users/me/app",
            "kind" : "tag",
            "readOnly" : false,
            "tag" : "lume-share-0"
          }
        ],
        "slots" : {
          "free" : [
            "lume-share-1",
            "lume-share-2",
            "lume-share-3"
          ],
          "total" : 4
        }
      }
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

// MARK: - Share slots

@MainActor
@Test("Share slots are stable, empty tagged devices appended in order")
func shareSlotDevices() throws {
  #expect(BaseVirtualizationService.shareSlotTags(count: 0).isEmpty)
  #expect(
    BaseVirtualizationService.shareSlotTags(count: 3)
      == ["lume-share-0", "lume-share-1", "lume-share-2"])

  let devices = BaseVirtualizationService.createShareSlotDevices(count: 3)
  #expect(
    devices.map { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
      == ["lume-share-0", "lume-share-1", "lume-share-2"])
  for device in devices {
    let share = try #require(
      (device as? VZVirtioFileSystemDeviceConfiguration)?.share as? VZSingleDirectoryShare)
    #expect(share.directory.url.path == "/var/empty")
    #expect(share.directory.isReadOnly)
  }
  #expect(BaseVirtualizationService.createShareSlotDevices(count: 0).isEmpty)
  #expect(
    BaseVirtualizationService.createShareSlotDevices(count: 1000).count
      == BaseVirtualizationService.maximumShareSlots)

  // An occupied slot shares the directory itself, not a parent that contains it.
  let share = try #require(
    BaseVirtualizationService.createShareSlotShare(
      SharedDirectory(hostPath: "/tmp/app", tag: "lume-share-0", readOnly: false))
      as? VZSingleDirectoryShare)
  #expect(share.directory.url.path == "/tmp/app")
  #expect(!share.directory.isReadOnly)
}

@Test("The share slot count is a per-VM setting that leaves other configurations unchanged")
func shareSlotsSetting() throws {
  var config = try VMConfig(os: "macOS", display: "1024x768")
  #expect(config.shareSlots == 0)
  let encoder = JSONEncoder()
  #expect(!String(decoding: try encoder.encode(config), as: UTF8.self).contains("shareSlots"))

  config.shareSlots = 16
  let data = try encoder.encode(config)
  #expect(String(decoding: data, as: UTF8.self).contains(#""shareSlots":16"#))
  #expect(try JSONDecoder().decode(VMConfig.self, from: data).shareSlots == 16)
  config.shareSlots = -1
  #expect(config.shareSlots == 0)
}

@MainActor
@Test("Tagged shares take, keep and free share slots")
func taggedSharesUseSlots() async throws {
  try await withRunningVM(shareSlots: 2) { vm, service, root in
    let app = try makeHostDirectory(root, "app")
    let data = try makeHostDirectory(root, "data")
    let extra = try makeHostDirectory(root, "extra")
    let name = vm.vmDirContext.name
    #expect(
      vm.sharedDirectorySlots
        == SharedDirectorySlots(total: 2, free: ["lume-share-0", "lume-share-1"]))

    // `auto` takes the first free slot; the device shares the directory itself.
    let first = await vm.handleSharedDirectoryRequest(
      .add(hostPath: app, readOnly: false, tag: "auto"))
    #expect(first.error == nil)
    #expect(first.directory == SharedDirectoryInfo(hostPath: app, tag: "lume-share-0", readOnly: false))
    #expect(first.slots == SharedDirectorySlots(total: 2, free: ["lume-share-1"]))
    #expect(service.shareSlots["lume-share-0"]?.hostPath == app)
    #expect(service.updateSharedDirectoriesCallCount == 0)

    // A named slot that is in use, or does not exist, is refused.
    let busy = await vm.handleSharedDirectoryRequest(
      .add(hostPath: data, readOnly: false, tag: "lume-share-0"))
    #expect(busy.error == "Share slot 'lume-share-0' is in use by '\(app)'")
    let unknown = await vm.handleSharedDirectoryRequest(
      .add(hostPath: data, readOnly: false, tag: "lume-share-2"))
    #expect(
      unknown.error
        == "'lume-share-2' is not a share slot of VM '\(name)'; its slots are lume-share-0 to lume-share-1"
    )

    let second = await vm.handleSharedDirectoryRequest(
      .add(hostPath: data, readOnly: true, tag: "lume-share-1"))
    #expect(second.directory == SharedDirectoryInfo(hostPath: data, tag: "lume-share-1", readOnly: true))
    #expect(second.slots?.free == [])

    // No slot left.
    let full = await vm.handleSharedDirectoryRequest(
      .add(hostPath: extra, readOnly: false, tag: "auto"))
    #expect(full.error?.contains("All 2 share slots of VM '\(name)' are in use") == true)
    #expect(full.error?.contains("lume set \(name) --share-slots") == true)

    // Sharing again changes the access in the same slot; another slot is refused.
    let updated = await vm.handleSharedDirectoryRequest(
      .add(hostPath: app, readOnly: true, tag: "auto"))
    #expect(updated.directory == SharedDirectoryInfo(hostPath: app, tag: "lume-share-0", readOnly: true))
    #expect(service.shareSlots["lume-share-0"]?.readOnly == true)
    let moved = await vm.handleSharedDirectoryRequest(
      .add(hostPath: app, readOnly: true, tag: "lume-share-1"))
    #expect(moved.error == "'\(app)' is already shared on tag 'lume-share-0'; unshare it first")

    // A directory is shared one way at a time.
    let alsoAutomount = await vm.handleSharedDirectoryRequest(.add(hostPath: app, readOnly: false))
    #expect(
      alsoAutomount.error == "'\(app)' is already shared on tag 'lume-share-0'; unshare it first")
    _ = await vm.handleSharedDirectoryRequest(.add(hostPath: extra, readOnly: false))
    let alsoTagged = await vm.handleSharedDirectoryRequest(
      .add(hostPath: extra, readOnly: false, tag: "auto"))
    #expect(alsoTagged.error == "'\(extra)' is already shared as 'extra'; unshare it first")

    // Automount entries first, then slots in tag order.
    let listed = await vm.handleSharedDirectoryRequest(.list)
    #expect(
      listed.directories == [
        SharedDirectoryInfo(hostPath: extra, guestName: "extra", readOnly: false),
        SharedDirectoryInfo(hostPath: app, tag: "lume-share-0", readOnly: true),
        SharedDirectoryInfo(hostPath: data, tag: "lume-share-1", readOnly: true),
      ])
    #expect(listed.slots == SharedDirectorySlots(total: 2, free: []))

    // Unsharing puts the empty placeholder back and frees the slot.
    let removed = await vm.handleSharedDirectoryRequest(.remove(hostPath: app))
    #expect(removed.error == nil)
    #expect(removed.directory?.tag == "lume-share-0")
    #expect(removed.slots == SharedDirectorySlots(total: 2, free: ["lume-share-0"]))
    #expect(service.shareSlots["lume-share-0"] == nil)
    #expect(service.updateShareSlotCalls.last?.tag == "lume-share-0")
    #expect(service.updateShareSlotCalls.last?.directory == nil)
    let reused = await vm.handleSharedDirectoryRequest(
      .add(hostPath: extra + "/../app", readOnly: false, tag: "auto"))
    #expect(reused.directory == SharedDirectoryInfo(hostPath: app, tag: "lume-share-0", readOnly: false))

    // A failure in the virtualization layer leaves the slot as it was.
    await service.configure(shouldFail: true)
    let failed = await vm.handleSharedDirectoryRequest(.remove(hostPath: data))
    #expect(failed.error?.contains("Mock operation failed") == true)
    #expect(failed.slots?.free == [])
    await service.configure(shouldFail: false)
  }
}

@MainActor
@Test("A VM started without share slots says how to reserve them")
func taggedShareWithoutSlots() async throws {
  try await withRunningVM { vm, service, root in
    let app = try makeHostDirectory(root, "app")
    let name = vm.vmDirContext.name
    let response = await vm.handleSharedDirectoryRequest(
      .add(hostPath: app, readOnly: false, tag: "auto"))
    #expect(
      response.error
        == "VM '\(name)' was started without share slots. Reserve some with "
        + "`lume set \(name) --share-slots <count>` and restart the VM.")
    #expect(response.slots == SharedDirectorySlots(total: 0, free: []))
    #expect(service.updateShareSlotCalls.isEmpty)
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
  // a request whose id differs from its file name is refused, saying so
  #expect(response(mismatched)?.error?.contains("differs") == true)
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

// MARK: - Lanes

/// A step the test lets finish when it wants: `wait()` returns once `open()`
/// was called.
@MainActor
private final class Gate {
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var isOpen = false
  private(set) var waiting = 0

  func wait() async {
    guard !isOpen else { return }
    waiting += 1
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    isOpen = true
    let all = waiters
    waiters = []
    all.forEach { $0.resume() }
  }
}

/// An owner of a fresh VM directory whose handler waits on `gate` for the
/// actions in `held`, records every request it handles, and answers with the
/// action as the guest name.
@MainActor
private func withGatedOwner(
  held: Swift.Set<SharedDirectoryAction>,
  _ body: @MainActor (URL, Gate, () -> [SharedDirectoryControlRequest]) async throws -> Void
) async throws {
  let (root, context) = try makeSharedDirectoryTestVM()
  defer { try? FileManager.default.removeItem(at: root) }
  let gate = Gate()
  var handled: [SharedDirectoryControlRequest] = []
  try SharedDirectoryControlService.register(vmDirectory: context.dir) { request in
    handled.append(request)
    if held.contains(request.action) {
      await gate.wait()
    }
    return SharedDirectoryControlResponse(
      id: request.id,
      directories: [
        SharedDirectoryInfo(
          hostPath: request.hostPath ?? "-", guestName: request.action.rawValue,
          readOnly: false)
      ])
  }
  defer {
    gate.open()
    SharedDirectoryControlService.unregister(vmDirectory: context.dir)
  }
  try await body(
    SharedDirectoryControlService.controlDirectory(for: context.dir), gate, { handled })
}

/// Writes the request file and signals this process, as another one would.
private func post(_ request: SharedDirectoryControlRequest, in directory: URL) throws {
  try JSONEncoder().encode(request).write(
    to: directory.appendingPathComponent("\(request.id).request.json"), options: .atomic)
  kill(getpid(), SIGUSR2)
}

private func response(
  _ request: SharedDirectoryControlRequest, in directory: URL
) -> SharedDirectoryControlResponse? {
  guard
    let data = try? Data(
      contentsOf: directory.appendingPathComponent("\(request.id).response.json"))
  else { return nil }
  return try? JSONDecoder().decode(SharedDirectoryControlResponse.self, from: data)
}

/// They change `stuckAfter`, which the others rely on: one at a time.
@MainActor
@Suite(.serialized)
struct SharedDirectoryLaneTests {
  @Test("A share that does not finish holds up neither listings nor the window")
  func stuckShareKeepsOtherLanesAnswering() async throws {
    try await withGatedOwner(held: [.add]) { directory, gate, handled in
      let add = SharedDirectoryControlRequest.add(hostPath: "/tmp/one", readOnly: false)
      try post(add, in: directory)
      try await waitUntil { gate.waiting == 1 }

      let list = SharedDirectoryControlRequest.list
      let status = SharedDirectoryControlRequest.displayStatus
      let hide = SharedDirectoryControlRequest.hideDisplay
      for request in [list, status, hide] {
        try post(request, in: directory)
      }
      try await waitUntil {
        [list, status, hide].allSatisfy { response($0, in: directory) != nil }
      }
      #expect(response(add, in: directory) == nil)

      // A second share waits behind the first, then is answered in order.
      let remove = SharedDirectoryControlRequest.remove(hostPath: "/tmp/one")
      try post(remove, in: directory)
      try await Task.sleep(for: .milliseconds(200))
      #expect(!handled().contains { $0.id == remove.id })
      gate.open()
      try await waitUntil {
        response(add, in: directory) != nil && response(remove, in: directory) != nil
      }
      let order = handled().map(\.id)
      #expect(order.firstIndex(of: add.id)! < order.firstIndex(of: remove.id)!)
      // Each request was handled once, and no request file is left.
      #expect(order.count == Swift.Set(order).count)
      #expect(
        !(try FileManager.default.contentsOfDirectory(atPath: directory.path))
          .contains { $0.hasSuffix(".request.json") })
    }
  }

  @Test("A queued share whose caller gave up is not made")
  func withdrawnShareIsDropped() async throws {
    try await withGatedOwner(held: [.add]) { directory, gate, handled in
      let first = SharedDirectoryControlRequest.add(hostPath: "/tmp/one", readOnly: false)
      try post(first, in: directory)
      try await waitUntil { gate.waiting == 1 }

      let second = SharedDirectoryControlRequest.remove(hostPath: "/tmp/two")
      try post(second, in: directory)
      try await Task.sleep(for: .milliseconds(200))
      // the caller stops waiting: it removes its request
      try FileManager.default.removeItem(
        at: directory.appendingPathComponent("\(second.id).request.json"))

      gate.open()
      try await waitUntil { response(first, in: directory) != nil }
      try await Task.sleep(for: .milliseconds(200))
      #expect(!handled().contains { $0.id == second.id })
      #expect(response(second, in: directory) == nil)
    }
  }

  @Test("While a share has run too long, later shares are refused at once with why")
  func laterSharesAreRefusedBehindAStuckOne() async throws {
    let saved = SharedDirectoryControlService.stuckAfter
    SharedDirectoryControlService.stuckAfter = 1
    defer { SharedDirectoryControlService.stuckAfter = saved }
    try await withGatedOwner(held: [.add]) { directory, gate, handled in
      let stuck = SharedDirectoryControlRequest.add(hostPath: "/tmp/one", readOnly: false)
      try post(stuck, in: directory)
      try await waitUntil { gate.waiting == 1 }

      // queued before the first turned out stuck: refused when it does,
      // without another request coming
      let queued = SharedDirectoryControlRequest.add(hostPath: "/tmp/two", readOnly: false)
      try post(queued, in: directory)
      try await Task.sleep(for: .milliseconds(100))
      #expect(response(queued, in: directory) == nil)
      try await waitUntil { response(queued, in: directory) != nil }
      #expect(response(queued, in: directory)?.error?.contains("'add'") == true)
      #expect(!handled().contains { $0.id == queued.id })

      let later = SharedDirectoryControlRequest.remove(hostPath: "/tmp/one")
      try post(later, in: directory)
      try await waitUntil { response(later, in: directory) != nil }
      let error = try #require(response(later, in: directory)?.error)
      #expect(error.contains("'add'"))
      #expect(!handled().contains { $0.id == later.id })

      // Listings are still answered.
      let list = SharedDirectoryControlRequest.list
      try post(list, in: directory)
      try await waitUntil { response(list, in: directory)?.error == nil && response(list, in: directory) != nil }
    }
  }

  @Test("A change that gets stuck after the one before it finished still refuses its queue")
  func queueRefusedBehindALaterStuckChange() async throws {
    let saved = SharedDirectoryControlService.stuckAfter
    SharedDirectoryControlService.stuckAfter = 1
    defer { SharedDirectoryControlService.stuckAfter = saved }
    let (root, context) = try makeSharedDirectoryTestVM()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = Gate()
    let second = Gate()
    var handled: [String] = []
    let a = SharedDirectoryControlRequest.add(hostPath: "/tmp/a", readOnly: false)
    let b = SharedDirectoryControlRequest.add(hostPath: "/tmp/b", readOnly: false)
    let c = SharedDirectoryControlRequest.add(hostPath: "/tmp/c", readOnly: false)
    try SharedDirectoryControlService.register(vmDirectory: context.dir) { request in
      handled.append(request.id)
      if request.id == a.id { await first.wait() }
      if request.id == b.id { await second.wait() }
      return SharedDirectoryControlResponse(id: request.id)
    }
    defer {
      first.open()
      second.open()
      SharedDirectoryControlService.unregister(vmDirectory: context.dir)
    }
    let directory = SharedDirectoryControlService.controlDirectory(for: context.dir)
    try post(a, in: directory)
    try await waitUntil { first.waiting == 1 }
    try post(b, in: directory)
    try post(c, in: directory)
    try await Task.sleep(for: .milliseconds(100))
    first.open()
    try await waitUntil { second.waiting == 1 }
    // b hangs; nothing else is posted: c is refused once b has run too long
    try await waitUntil(timeout: .seconds(5)) { response(c, in: directory) != nil }
    #expect(response(c, in: directory)?.error?.contains("'add'") == true)
    #expect(handled == [a.id, b.id])
  }

  @Test("Stopping the VM drops the requests queued for it")
  func unregisterDropsQueuedRequests() async throws {
    let (root, context) = try makeSharedDirectoryTestVM()
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = Gate()
    var handled: [String] = []
    try SharedDirectoryControlService.register(vmDirectory: context.dir) { request in
      handled.append(request.id)
      await gate.wait()
      return SharedDirectoryControlResponse(id: request.id)
    }
    let directory = SharedDirectoryControlService.controlDirectory(for: context.dir)
    let first = SharedDirectoryControlRequest.add(hostPath: "/tmp/one", readOnly: false)
    let second = SharedDirectoryControlRequest.add(hostPath: "/tmp/two", readOnly: false)
    try post(first, in: directory)
    try await waitUntil { gate.waiting == 1 }
    try post(second, in: directory)
    try await Task.sleep(for: .milliseconds(200))

    SharedDirectoryControlService.unregister(vmDirectory: context.dir)
    gate.open()
    try await Task.sleep(for: .milliseconds(200))
    #expect(handled == [first.id])
    #expect(!FileManager.default.fileExists(atPath: directory.path))

    // Registered again (a VM started again by `lume serve`): answered afresh.
    var again: [String] = []
    try SharedDirectoryControlService.register(vmDirectory: context.dir) { request in
      again.append(request.id)
      return SharedDirectoryControlResponse(id: request.id)
    }
    defer { SharedDirectoryControlService.unregister(vmDirectory: context.dir) }
    let third = SharedDirectoryControlRequest.add(hostPath: "/tmp/three", readOnly: false)
    try post(third, in: directory)
    try await waitUntil { response(third, in: directory) != nil }
    #expect(again == [third.id])
  }
}

@Test("The watchdog's timer runs off the main actor")
func watchdogRunsInTheBackground() async throws {
  let timer = SharedDirectoryControlService.makeWatchdog(interval: 0.02, age: 3600, untaken: 3600)
  try await Task.sleep(for: .milliseconds(200))
  timer.cancel()
}

@Test("Requests are sorted into lanes by what they do")
func requestLanes() {
  typealias S = SharedDirectoryControlService
  #expect(S.lane(of: .list) == .read)
  #expect(S.lane(of: .displayStatus) == .read)
  #expect(S.lane(of: .add) == .share)
  #expect(S.lane(of: .remove) == .share)
  #expect(S.lane(of: .hideDisplay) == .display)
  #expect(S.lane(of: .showDisplayFullScreen) == .display)
  #expect(S.lane(of: .exitDisplayFullScreen) == .display)
}

@Test("The control directory is local, the same through a symbolic link, and not in the VM directory")
func controlDirectoryPath() throws {
  let base = FileManager.default.temporaryDirectory
    .appendingPathComponent("lume-control-path-\(UUID().uuidString)", isDirectory: true)
  defer { try? FileManager.default.removeItem(at: base) }
  let vm = base.appendingPathComponent("vm", isDirectory: true)
  let other = base.appendingPathComponent("other", isDirectory: true)
  let link = base.appendingPathComponent("link")
  try FileManager.default.createDirectory(at: vm, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: vm)
  let root = base.appendingPathComponent("control", isDirectory: true)

  let direct = SharedDirectoryControlService.controlDirectory(forVMPath: vm.path, root: root)
  #expect(SharedDirectoryControlService.controlDirectory(forVMPath: link.path, root: root) == direct)
  #expect(
    SharedDirectoryControlService.controlDirectory(forVMPath: vm.path + "/../vm", root: root)
      == direct)
  #expect(SharedDirectoryControlService.controlDirectory(forVMPath: other.path, root: root) != direct)
  #expect(direct.deletingLastPathComponent() == root)

  let real = SharedDirectoryControlService.controlRoot
  #expect(real.path.hasSuffix("Library/Application Support/lume/control"))
}

@MainActor
@Test("A request the owner cannot take is logged and answered with an error, not dropped silently")
func refusedRequestsAreAnswered() async throws {
  let (root, context) = try makeSharedDirectoryTestVM()
  defer { try? FileManager.default.removeItem(at: root) }
  try SharedDirectoryControlService.register(vmDirectory: context.dir) { request in
    SharedDirectoryControlResponse(id: request.id)
  }
  defer { SharedDirectoryControlService.unregister(vmDirectory: context.dir) }
  let directory = SharedDirectoryControlService.controlDirectory(for: context.dir)
  var mode = stat()
  #expect(stat(directory.path, &mode) == 0 && mode.st_mode & 0o777 == 0o700)
  #expect(stat(SharedDirectoryControlService.controlRoot.path, &mode) == 0 && mode.st_mode & 0o777 == 0o700)

  let big = UUID().uuidString
  try Data(repeating: 0x20, count: 70 * 1024).write(
    to: directory.appendingPathComponent("\(big).request.json"))
  let bogus = directory.appendingPathComponent("not-a-uuid.request.json")
  try Data("{}".utf8).write(to: bogus)
  SharedDirectoryControlService.processPendingRequests()

  let responseURL = directory.appendingPathComponent("\(big).response.json")
  try await waitUntil { FileManager.default.fileExists(atPath: responseURL.path) }
  let response = try JSONDecoder().decode(
    SharedDirectoryControlResponse.self, from: Data(contentsOf: responseURL))
  #expect(response.id == big)
  #expect(response.error?.contains("larger than") == true)
  #expect(!FileManager.default.fileExists(atPath: bogus.path))
  #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(big).request.json").path))

  switch SharedDirectoryControlService.readOwnFileResult(directory.appendingPathComponent("missing")) {
  case .success: Issue.record("read a missing file")
  case .failure(let failure): #expect(failure.reason.contains("cannot stat"))
  }
}
