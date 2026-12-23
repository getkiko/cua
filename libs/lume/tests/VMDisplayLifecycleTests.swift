import AppKit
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

/// Stands for macOS and the window: does what a toggle says when the test
/// lets it, and may refuse or ignore one.
@MainActor
private final class FakeFullScreen {
  enum Answer { case done, refused, ignored }
  var isFullScreen = false
  /// What the next toggles come to; then `done`.
  var answers: [Answer] = []
  /// Whether transitions end by themselves.
  var finishes = true
  private(set) var toggles = 0
  private let ignoredAfter: TimeInterval
  private let grace: TimeInterval

  init(ignoredAfter: TimeInterval = 0.1, grace: TimeInterval = NativeViewerFullScreen.grace) {
    self.ignoredAfter = ignoredAfter
    self.grace = grace
  }

  lazy var driver = NativeViewerFullScreen(
    ignoredAfter: ignoredAfter, retryAfter: 0.03, grace: grace,
    isFullScreen: { [unowned self] in self.isFullScreen },
    toggle: { [unowned self] in self.toggle() })

  private func toggle() {
    toggles += 1
    switch answers.isEmpty ? .done : answers.removeFirst() {
    case .ignored:
      break
    case .refused:
      begin()
      driver.ended(refused: true)
    case .done:
      begin()
      if finishes { finish() }
    }
  }

  private func begin() {
    if isFullScreen { driver.willExit() } else { driver.willEnter() }
  }

  func finish() {
    isFullScreen.toggle()
    driver.ended()
  }
}

private func soon(_ seconds: TimeInterval = 20) -> Date { Date().addingTimeInterval(seconds) }

@MainActor
@Test("Full screen is toggled once, and only when the window is not as asked")
func fullScreenTogglesOnce() async throws {
  let window = FakeFullScreen()
  try await window.driver.set(true, until: soon()) {}
  #expect(window.isFullScreen && window.toggles == 1)
  try await window.driver.set(true, until: soon()) {}
  #expect(window.toggles == 1)
  try await window.driver.set(false, until: soon()) {}
  #expect(!window.isFullScreen && window.toggles == 2)
  #expect(!window.driver.busy)
}

@MainActor
@Test("A toggle macOS refuses or ignores is made again")
func fullScreenToggledAgain() async throws {
  let window = FakeFullScreen()
  window.answers = [.refused, .ignored, .refused]
  try await window.driver.set(true, until: soon()) {}
  #expect(window.isFullScreen && window.toggles == 4)
  window.answers = [.ignored]
  try await window.driver.set(false, until: soon()) {}
  #expect(!window.isFullScreen && window.toggles == 6)
}

@MainActor
@Test("A transition under way is waited for, not toggled into")
func fullScreenWaitsForTransition() async throws {
  let window = FakeFullScreen()
  window.finishes = false
  // the user's green button
  window.driver.willEnter()
  let request = Task { try await window.driver.set(true, until: soon()) {} }
  try await Task.sleep(nanoseconds: 200_000_000)
  #expect(window.toggles == 0)
  window.finish()
  try await request.value
  #expect(window.toggles == 0 && window.isFullScreen)
}

@MainActor
@Test("What does not come about in time is said, and does not stand in the way of the next request")
func fullScreenTimesOut() async throws {
  let window = FakeFullScreen()
  window.answers = Array(repeating: .refused, count: 1000)
  await #expect(throws: VMDisplayPresenterError.fullScreenFailed) {
    try await window.driver.set(true, until: soon(0.2)) {}
  }
  window.answers = Array(repeating: .ignored, count: 1000)
  await #expect(throws: VMDisplayPresenterError.fullScreenTimedOut) {
    try await window.driver.set(true, until: soon(0.3)) {}
  }
  // a transition no word came of
  window.driver.willEnter()
  await #expect(throws: VMDisplayPresenterError.fullScreenTimedOut) {
    try await window.driver.settle(until: soon(0.1)) {}
  }
  #expect(!window.driver.busy)
  window.driver.willEnter()
  await #expect(throws: VMDisplayPresenterError.fullScreenTimedOut) {
    try await window.driver.set(false, until: soon(0.1)) {}
  }
  #expect(!window.driver.busy)
  window.answers = []
  window.finishes = true
  try await window.driver.set(true, until: soon()) {}
  #expect(window.isFullScreen)

  window.answers = Array(repeating: .refused, count: 1000)
  await #expect(throws: VMDisplayPresenterError.exitFullScreenFailed) {
    try await window.driver.set(false, until: soon(0.2)) {}
  }
}

@MainActor
@Test("A window on its way at the deadline is let arrive")
func fullScreenArrivesLate() async throws {
  // (long: other tests may hold up this one)
  let window = FakeFullScreen(grace: 60)
  window.finishes = false
  let request = Task { try await window.driver.set(true, until: soon(0.1)) {} }
  try await Task.sleep(nanoseconds: 400_000_000)
  window.finish()
  try await request.value
  #expect(window.isFullScreen && window.toggles == 1)
}

@MainActor
@Test("A request that is no longer wanted ends without another toggle")
func fullScreenNoLongerWanted() async throws {
  let window = FakeFullScreen()
  window.answers = Array(repeating: .refused, count: 1000)
  await #expect(throws: VMDisplayPresenterError.closedBeforeFullScreen) {
    try await window.driver.set(true, until: soon()) {
      if window.toggles == 2 { throw VMDisplayPresenterError.closedBeforeFullScreen }
    }
  }
  #expect(window.toggles == 2)
}

@MainActor
@Test("A viewer closes at once as a window, and after full screen, or the way into it, is left")
func fullScreenViewerCloses() async throws {
  // (long: the test acts before the toggle counts as ignored)
  let window = FakeFullScreen(ignoredAfter: 60)
  #expect(window.driver.close())
  #expect(!window.driver.closing)

  try await window.driver.set(true, until: soon()) {}
  #expect(!window.driver.close())
  #expect(window.driver.closing)
  window.driver.reopen()  // shown again: called off
  #expect(!window.driver.closing)

  try await window.driver.set(false, until: soon()) {}
  // told to go full screen, and macOS has not said yet that it begins
  window.answers = [.ignored]
  let request = Task {
    try await window.driver.set(true, until: soon()) {
      if window.driver.closing { throw VMDisplayPresenterError.closedBeforeFullScreen }
    }
  }
  while window.toggles < 3 { await Task.yield() }
  #expect(!window.driver.close())
  // it does begin, late: the close waits for it, then leaves
  window.driver.willEnter()
  let close = Task { try await window.driver.set(false, until: soon()) {} }
  await #expect(throws: VMDisplayPresenterError.closedBeforeFullScreen) { try await request.value }
  window.finish()
  try await close.value
  #expect(!window.isFullScreen && window.toggles == 4)
  window.driver.closed()
  #expect(!window.driver.closing)
}

@MainActor
@Test("Showing full screen is given less time than a control request")
func fullScreenTimeoutFitsTheRequest() {
  typealias S = SharedDirectoryControlService
  let longest = NativeVMDisplayPresenter.fullScreenTimeout + NativeViewerFullScreen.grace
  #expect(longest < S.displayStuckAfter)
  #expect(S.displayStuckAfter < S.displayTimeout - 2)
  #expect(S.timeout(of: .showDisplayFullScreen) == S.displayTimeout)
  #expect(S.timeout(of: .exitDisplayFullScreen) == S.displayTimeout)
  #expect(S.timeout(of: .add) == S.defaultTimeout && S.timeout(of: .displayStatus) == S.defaultTimeout)
  // Kiko Space gives the whole command 35 s, 10 of them for finding the owner
  #expect(S.displayTimeout + 10 < 35)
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
  // so does a full-screen transition, and a window that is closing
  var transition = changed
  transition.transitionRunning = true
  #expect(transition.decision == .waitForEvent)
  var closing = changed
  closing.closing = true
  #expect(closing.decision == .waitForEvent)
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

@Test("The viewer's window is centred on the screen it is to be shown on, its content made to fit")
func viewerPlacedOnScreen() {
  let visible = CGRect(x: 1728, y: 40, width: 2560, height: 1375)
  let placed = NativeViewerPlacement.centred(CGSize(width: 1200, height: 842), bar: 66, in: visible)
  #expect(placed.size == CGSize(width: 1200, height: 842))
  #expect(placed.midX == visible.midX && placed.midY == visible.midY)
  // larger than the screen: made to fit, the content in its proportions,
  // the title bar as it is
  let small = CGRect(x: 0, y: 0, width: 1000, height: 566)
  let fitted = NativeViewerPlacement.centred(CGSize(width: 1200, height: 1066), bar: 66, in: small)
  #expect(abs(fitted.width - 600) < 0.001 && abs(fitted.height - 566) < 0.001)
  #expect(abs(fitted.midX - 500) < 0.001 && abs(fitted.minY) < 0.001)
  let wide = NativeViewerPlacement.centred(CGSize(width: 2000, height: 1066), bar: 66, in: small)
  #expect(abs(wide.width - 1000) < 0.001 && abs(wide.height - 566) < 0.001)
  // nothing to fit into: the size it had, there
  let none = NativeViewerPlacement.centred(CGSize(width: 10, height: 10), bar: 5, in: .zero)
  #expect(none == CGRect(x: 0, y: 0, width: 10, height: 10))
}

@Test("A window that left full screen gets its frame back, or a place on the screen it is on now")
func viewerAfterFullScreen() {
  let builtIn = CGRect(x: 0, y: 0, width: 1728, height: 1117)
  let builtInVisible = CGRect(x: 0, y: 70, width: 1728, height: 1009)
  let external = CGRect(x: 1728, y: 0, width: 2560, height: 1440)
  let externalVisible = CGRect(x: 1728, y: 0, width: 2560, height: 1415)
  func after(_ before: CGRect, _ screen: CGRect, _ visible: CGRect) -> CGRect {
    NativeViewerPlacement.afterFullScreen(before, bar: 66, screen: screen, visible: visible)
  }
  let before = CGRect(x: 100, y: 80, width: 1200, height: 842)
  #expect(after(before, builtIn, builtInVisible) == before)
  // one that reaches behind the Dock stays as it was
  let low = CGRect(x: 100, y: 10, width: 1500, height: 1040)
  #expect(after(low, builtIn, builtInVisible) == low)
  // its Space was dragged to the external display, also when a corner of it
  // was there before
  for frame in [before, CGRect(x: 900, y: 80, width: 1200, height: 842)] {
    let moved = after(frame, external, externalVisible)
    #expect(moved.size == before.size)
    #expect(moved.midX == externalVisible.midX && moved.midY == externalVisible.midY)
  }
  // it was on the external display, which is gone, and larger than this one
  let large = CGRect(x: 1800, y: 0, width: 2000, height: 1300)
  let back = after(large, builtIn, builtInVisible)
  #expect(builtInVisible.insetBy(dx: -0.001, dy: -0.001).contains(back))
  #expect(abs(back.width / (back.height - 66) - 2000 / (1300 - 66)) < 0.001)
}

@Test("The system's shortcuts go to the guest in full screen, and as set before in the window")
func systemKeysFollowFullScreen() {
  var keys = NativeViewerKeys()
  #expect(!keys.captured)
  keys.fullScreen(true)
  #expect(keys.captured)
  // said again for the same stay (shown again, a move that failed)
  keys.toggle()
  keys.fullScreen(true)
  #expect(!keys.captured)
  keys.fullScreen(false)
  #expect(!keys.captured)
  // the next stay begins anew, the window keeps its own
  keys.toggle()
  #expect(keys.captured)
  keys.fullScreen(true)
  keys.toggle()
  #expect(!keys.captured)
  keys.fullScreen(false)
  #expect(keys.captured)
  keys.fullScreen(true)
  keys.closed()
  #expect(!keys.captured)
}

@MainActor
@Test("Shift-Command-K is the viewer's own, whoever gets the system's shortcuts")
func captureShortcutStaysWithTheViewer() throws {
  let view = NativeVirtualMachineView(frame: .init(x: 0, y: 0, width: 100, height: 100))
  var pressed = 0
  view.onCaptureShortcut = { pressed += 1 }
  func event(_ code: UInt16, repeats: Bool) -> NSEvent? {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
      windowNumber: 0, context: nil, characters: "K", charactersIgnoringModifiers: "K",
      isARepeat: repeats, keyCode: code)
  }
  // the key that is K on this Mac's layout
  let code = try #require(
    (0..<128).first {
      event($0, repeats: false)?.characters(byApplyingModifiers: .command)?.lowercased() == "k"
    })
  func press(repeats: Bool) throws {
    view.keyDown(with: try #require(event(code, repeats: repeats)))
  }
  try press(repeats: false)
  try press(repeats: true)
  #expect(pressed == 1)
  view.capturesSystemKeys = true
  try press(repeats: false)
  #expect(pressed == 2)
}
