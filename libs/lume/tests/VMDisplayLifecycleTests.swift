import Foundation
import Testing

@testable import lume

private enum PresenterTestError: Error {
  case showFailed
}

@MainActor
private final class MockDisplayPresenter: VMDisplayPresenter {
  private(set) var showCount = 0
  private(set) var hideCount = 0
  private(set) var lastContext: VMDisplayContext?
  var showError: Error?

  func show(context: VMDisplayContext) async throws {
    showCount += 1
    lastContext = context
    if let showError { throw showError }
  }

  func hide() {
    hideCount += 1
  }
}

private func makeDisplayTestDirectory() throws -> (URL, VMDirectory, VMDirContext) {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  let directory = VMDirectory(Path(root.path))
  try Data(repeating: 0, count: 1024).write(to: directory.diskPath.url)
  try Data(repeating: 0, count: 1024).write(to: directory.nvramPath.url)

  var config = try VMConfig(
    os: "mock-os",
    cpuCount: 1,
    memorySize: 1024,
    diskSize: 1024,
    display: "1024x768"
  )
  config.setMacAddress("00:11:22:33:44:55")
  try directory.saveConfig(config)
  try Data().write(to: directory.dir.file(".initialized").url)

  return (
    root,
    directory,
    VMDirContext(
      dir: directory,
      config: config,
      home: Home(fileManager: .default),
      storage: nil
    )
  )
}

@MainActor
private func waitUntil(
  timeout: Duration = .seconds(2),
  _ condition: @escaping @MainActor () -> Bool
) async throws {
  let clock = ContinuousClock()
  let deadline = clock.now.advanced(by: timeout)
  while !condition() {
    guard clock.now < deadline else {
      Issue.record("Timed out waiting for asynchronous VM state")
      return
    }
    try await Task.sleep(for: .milliseconds(10))
  }
}

@MainActor
@Test("Every display mode uses the selected presenter and cleans it up once")
func presenterSelectionAndGuestShutdownCleanup() async throws {
  for mode in DisplayMode.allCases {
    let (root, _, context) = try makeDisplayTestDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let service = MockVMVirtualizationService()
    let vnc = MockVNCService(vmDirectory: context.dir)
    let presenter = MockDisplayPresenter()
    var selectedMode: DisplayMode?
    let vm = MockVM(
      vmDirContext: context,
      virtualizationServiceFactory: { _ in service },
      vncServiceFactory: { _ in vnc },
      displayPresenterFactory: { mode, _ in
        selectedMode = mode
        return presenter
      }
    )

    let runTask = Task {
      try await vm.run(displayMode: mode, sharedDirectories: [], mount: nil)
    }
    try await waitUntil { presenter.showCount == 1 }
    service.simulateGuestStop()
    try await runTask.value

    #expect(selectedMode == mode)
    #expect(presenter.showCount == 1)
    #expect(presenter.hideCount == 1)
    #expect(presenter.lastContext?.copyFilesToGuestDesktop != nil)
    #expect(vnc.startCallCount == 1)
    #expect(vnc.stopCallCount == 1)
    #expect(service.stopCallCount == 0)
  }
}

@MainActor
@Test("Fatal guest stop releases presenter and VNC resources")
func fatalGuestStopCleanup() async throws {
  let (root, _, context) = try makeDisplayTestDirectory()
  defer { try? FileManager.default.removeItem(at: root) }

  let service = MockVMVirtualizationService()
  let vnc = MockVNCService(vmDirectory: context.dir)
  let presenter = MockDisplayPresenter()
  let vm = MockVM(
    vmDirContext: context,
    virtualizationServiceFactory: { _ in service },
    vncServiceFactory: { _ in vnc },
    displayPresenterFactory: { _, _ in presenter }
  )

  let runTask = Task {
    try await vm.run(displayMode: .native, sharedDirectories: [], mount: nil)
  }
  try await waitUntil { presenter.showCount == 1 }
  service.simulateFatalStop()
  await #expect(throws: VMError.self) {
    try await runTask.value
  }

  #expect(service.stopCallCount == 0)
  #expect(presenter.hideCount == 1)
  #expect(vnc.stopCallCount == 1)
}

@MainActor
@Test("Native presenter creation failure stops the VM and releases session resources")
func presenterFailureCleanup() async throws {
  let (root, _, context) = try makeDisplayTestDirectory()
  defer { try? FileManager.default.removeItem(at: root) }

  let service = MockVMVirtualizationService()
  let vnc = MockVNCService(vmDirectory: context.dir)
  let presenter = MockDisplayPresenter()
  presenter.showError = PresenterTestError.showFailed
  let vm = MockVM(
    vmDirContext: context,
    virtualizationServiceFactory: { _ in service },
    vncServiceFactory: { _ in vnc },
    displayPresenterFactory: { _, _ in presenter }
  )

  await #expect(throws: PresenterTestError.self) {
    try await vm.run(displayMode: .native, sharedDirectories: [], mount: nil)
  }
  #expect(service.stopCallCount == 1)
  #expect(presenter.hideCount == 1)
  #expect(vnc.stopCallCount == 1)
}

@MainActor
@Test("Cancelling VM run stops the guest and cleans up exactly once")
func cancellationCleanup() async throws {
  let (root, _, context) = try makeDisplayTestDirectory()
  defer { try? FileManager.default.removeItem(at: root) }

  let service = MockVMVirtualizationService()
  let vnc = MockVNCService(vmDirectory: context.dir)
  let presenter = MockDisplayPresenter()
  let vm = MockVM(
    vmDirContext: context,
    virtualizationServiceFactory: { _ in service },
    vncServiceFactory: { _ in vnc },
    displayPresenterFactory: { _, _ in presenter }
  )

  let runTask = Task {
    try await vm.run(displayMode: .none, sharedDirectories: [], mount: nil)
  }
  try await waitUntil { presenter.showCount == 1 }
  runTask.cancel()
  await #expect(throws: CancellationError.self) {
    try await runTask.value
  }

  #expect(service.stopCallCount == 1)
  #expect(presenter.hideCount == 1)
  #expect(vnc.stopCallCount == 1)
}

@Test("Covering the whole screen saves the window once and gives it back once")
func wholeScreenSavesAndGivesBack() {
  var state = NativeViewerWholeScreen()
  #expect(!state.isActive)
  // not covering: nothing to give back
  #expect(state.leave() == nil)

  let window = NativeViewerSavedWindow(
    styleMask: [.titled, .closable, .miniaturizable, .resizable],
    frame: CGRect(x: 100, y: 80, width: 1555, height: 1005),
    toolbarVisible: true, hasShadow: true)
  let entered = state.enter(saving: window)
  #expect(entered && state.isActive)
  #expect(state.saved == window)

  // asked again while covering: what was saved first is kept
  let borderless = NativeViewerSavedWindow(
    styleMask: [.borderless], frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
    toolbarVisible: false, hasShadow: false)
  let again = state.enter(saving: borderless)
  #expect(!again)
  #expect(state.saved == window)

  // leaving gives back what was saved, once
  let restored = state.leave()
  #expect(restored == window)
  #expect(!state.isActive)
  #expect(state.leave() == nil)
}

@Test("A window covering the screen follows its screen, and leaves when it has none")
func wholeScreenRefit() {
  let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
  var state = NativeViewerWholeScreen()
  // not covering: screen changes leave the window alone
  #expect(state.refit(screenFrame: screen, windowFrame: .zero) == .none)
  #expect(state.refit(screenFrame: nil, windowFrame: .zero) == .none)

  _ = state.enter(
    saving: NativeViewerSavedWindow(
      styleMask: [.titled], frame: CGRect(x: 10, y: 10, width: 800, height: 517),
      toolbarVisible: true, hasShadow: true))
  #expect(state.refit(screenFrame: screen, windowFrame: screen) == .none)
  // the screen changed size (another resolution), or the window moved to
  // another screen: cover that
  let larger = CGRect(x: 0, y: 0, width: 2056, height: 1329)
  #expect(state.refit(screenFrame: larger, windowFrame: screen) == .cover(larger))
  let external = CGRect(x: 1728, y: 0, width: 2560, height: 1440)
  #expect(state.refit(screenFrame: external, windowFrame: screen) == .cover(external))
  // no screen at all (the presenter passes the main screen when the
  // window's own is gone), or an empty one: leave
  #expect(state.refit(screenFrame: nil, windowFrame: screen) == .leave)
  #expect(state.refit(screenFrame: .zero, windowFrame: screen) == .leave)
}

@MainActor
@Test("Showing full screen is given less time than a control request")
func fullScreenTimeoutFitsTheRequest() {
  #expect(NativeVMDisplayPresenter.fullScreenTimeout < SharedDirectoryControlService.defaultTimeout - 3)
}

@Test("The viewer rebuilds its view only when the window's scale left the one it was attached at")
func viewerScaleCheck() {
  let changed = NativeViewerScaleCheck(attachedScale: 2, currentScale: 1, viewAttached: true)
  #expect(changed.decision == .rebuildNow)
  // the same scale (a move between two Retina screens, a colour change)
  #expect(
    NativeViewerScaleCheck(attachedScale: 2, currentScale: 2, viewAttached: true).decision == .none)
  // no view attached (closed): a reopen makes a fresh one
  #expect(
    NativeViewerScaleCheck(attachedScale: 2, currentScale: 1, viewAttached: false).decision == .none)
  // never attached yet: nothing to compare with
  #expect(
    NativeViewerScaleCheck(attachedScale: nil, currentScale: 1, viewAttached: true).decision == .none)

  // the guest's display changed its size: as for a change of scale, not
  // while a mouse button is down, and not without a view
  var guest = NativeViewerScaleCheck(
    attachedScale: 2, currentScale: 2, viewAttached: true, guestChanged: true)
  #expect(guest.decision == .rebuildNow)
  guest.mouseDown = true
  #expect(guest.decision == .retrySoon)
  guest.viewAttached = false
  #expect(guest.decision == .none)

  // in the Dock: taking it out runs the check
  var miniaturized = changed
  miniaturized.miniaturized = true
  #expect(miniaturized.decision == .waitForEvent)
  // a drag across screens: again a moment later
  var dragging = changed
  dragging.mouseDown = true
  #expect(dragging.decision == .retrySoon)
  // busy, but the scale is right: nothing waits
  var settled = NativeViewerScaleCheck(attachedScale: 1, currentScale: 1, viewAttached: true)
  settled.miniaturized = true
  settled.mouseDown = true
  #expect(settled.decision == .none)
  // in the Dock with a mouse button down: the Dock comes first
  var dockDragging = changed
  dockDragging.miniaturized = true
  dockDragging.mouseDown = true
  #expect(dockDragging.decision == .waitForEvent)
  // busy, but no view attached (closed): nothing to do, nothing waits
  var busyDetached = NativeViewerScaleCheck(attachedScale: 2, currentScale: 1, viewAttached: false)
  busyDetached.miniaturized = true
  busyDetached.mouseDown = true
  #expect(busyDetached.decision == .none)
}

@Test("The guest's picture fits its viewer centred, in its own proportions, on device pixels")
func viewerAspectFit() {
  let guest = CGSize(width: 3456, height: 2234)
  // a wider area (full screen below a notch): bars left and right
  let wide = NativeDisplayLayout.aspectFit(guest, in: CGRect(x: 0, y: 0, width: 2000, height: 1000))
  #expect(wide.height == 1000)
  #expect(abs(wide.width - 1547) <= 1)
  #expect(abs(wide.midX - 1000) <= 0.5 && wide.minY == 0)
  // a taller area: bars at the top and bottom
  let tall = NativeDisplayLayout.aspectFit(
    CGSize(width: 1920, height: 1080), in: CGRect(x: 0, y: 0, width: 1000, height: 1000))
  #expect(tall.width == 1000 && tall.minX == 0)
  #expect(abs(tall.height - 562.5) <= 0.5)
  #expect(abs(tall.midY - 500) <= 0.5)
  // the same proportions: all of it, an offset origin kept
  let same = CGRect(x: 10, y: 20, width: 1728, height: 1117)
  #expect(NativeDisplayLayout.aspectFit(guest, in: same) == same)
  // within a point of the whole area (a window kept in the guest's
  // proportions, rounded): all of it, no hairline of black
  let near = CGRect(x: 0, y: 0, width: 1000, height: 647)
  #expect(NativeDisplayLayout.aspectFit(guest, in: near, scale: 2) == near)
  // nothing to fit, or nothing to fit into: the area itself
  let area = CGRect(x: 0, y: 0, width: 800, height: 600)
  #expect(NativeDisplayLayout.aspectFit(.zero, in: area) == area)
  #expect(NativeDisplayLayout.aspectFit(CGSize(width: -4, height: 3), in: area) == area)
  #expect(NativeDisplayLayout.aspectFit(CGSize(width: CGFloat.infinity, height: 3), in: area) == area)
  #expect(NativeDisplayLayout.aspectFit(CGSize(width: CGFloat.nan, height: 3), in: area) == area)
  #expect(NativeDisplayLayout.aspectFit(guest, in: .zero) == .zero)
  #expect(NativeDisplayLayout.aspectFit(guest, in: area, scale: 0) == area)
  // edges on device pixels: whole points at 1x, half points at 2x
  let odd = NativeDisplayLayout.aspectFit(
    CGSize(width: 3, height: 2), in: CGRect(x: 0, y: 0, width: 1001, height: 1001), scale: 1)
  for value in [odd.minX, odd.minY, odd.maxX, odd.maxY] {
    #expect(value == value.rounded())
  }
  let retina = NativeDisplayLayout.aspectFit(
    CGSize(width: 3, height: 2), in: CGRect(x: 0, y: 0, width: 1001, height: 1001), scale: 2)
  for value in [retina.minX, retina.minY, retina.maxX, retina.maxY] {
    #expect(value * 2 == (value * 2).rounded())
  }
  #expect(abs(retina.width - 1001) <= 0.5 && abs(retina.midY - 500.5) <= 0.5)
}

@Test("A window leaving the whole screen gets its frame back, fitted to a screen that changed")
func wholeScreenRestoredFrame() {
  let builtIn = CGRect(x: 0, y: 0, width: 1728, height: 1117)
  let visible = CGRect(x: 0, y: 0, width: 1728, height: 1079)
  let saved = CGRect(x: 100, y: 80, width: 1200, height: 776)
  // on a screen and fitting: as it was
  #expect(
    NativeViewerWholeScreen.restoredFrame(saved, screens: [builtIn], visible: visible) == saved)
  // saved on an external display that is gone: centred on this one
  let external = CGRect(x: 1800, y: 0, width: 1200, height: 776)
  let moved = NativeViewerWholeScreen.restoredFrame(external, screens: [builtIn], visible: visible)
  #expect(moved.size == external.size)
  #expect(moved.midX == visible.midX && moved.midY == visible.midY)
  // larger than this screen: made to fit, in its proportions, centred
  let large = CGRect(x: 0, y: 0, width: 2400, height: 1552)
  let fitted = NativeViewerWholeScreen.restoredFrame(large, screens: [builtIn], visible: visible)
  #expect(fitted.width <= visible.width && fitted.height <= visible.height)
  #expect(abs(fitted.width / fitted.height - large.width / large.height) < 0.001)
  #expect(abs(fitted.midX - visible.midX) < 0.001 && abs(fitted.midY - visible.midY) < 0.001)
  // nothing to fit into, or nothing saved: as it was
  #expect(NativeViewerWholeScreen.restoredFrame(external, screens: [], visible: nil) == external)
  #expect(NativeViewerWholeScreen.restoredFrame(.zero, screens: [builtIn], visible: visible) == .zero)
}
