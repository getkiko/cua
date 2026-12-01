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

@Test("A full-screen viewer leaves full screen before it closes")
func fullScreenViewerClosesAfterLeavingFullScreen() {
  var state = NativeViewerFullScreenState()
  let step1 = state.enter(isFullScreen: false)
  #expect(step1 == .toggle)
  state.willEnter()
  // a second request while it enters waits for the transition
  let step2 = state.enter(isFullScreen: true)
  #expect(step2 == .waitForTransition)
  let step3 = state.didEnter()
  #expect(!step3)
  #expect(state.transition == nil)
  let step4 = state.enter(isFullScreen: true)
  #expect(step4 == .bringForward)
  #expect(state.isOpen(windowUp: true))

  // closed while full screen: it leaves first, is closed meanwhile, and is
  // ordered out once it has left
  let step5 = state.close(isFullScreen: true)
  #expect(step5 == .exitFullScreenFirst)
  #expect(!state.isOpen(windowUp: true))
  state.willExit()
  let step6 = state.didExit()
  #expect(step6)
  #expect(!state.closeAfterExit)
  #expect(state.isOpen(windowUp: true))
  #expect(!state.isOpen(windowUp: false))

  // a windowed viewer closes at once
  let step7 = state.close(isFullScreen: false)
  #expect(step7 == .closeNow)
  #expect(!state.closeAfterExit)
}

@Test("A viewer closed while it enters full screen leaves it again, then closes")
func viewerClosedWhileEnteringFullScreen() {
  var state = NativeViewerFullScreenState()
  let step8 = state.enter(isFullScreen: false)
  #expect(step8 == .toggle)
  state.willEnter()
  let step9 = state.close(isFullScreen: true)
  #expect(step9 == .waitForTransition)
  #expect(!state.isOpen(windowUp: true))
  let step10 = state.didEnter()
  #expect(step10)  // leave again at once
  state.willExit()
  let step11 = state.didExit()
  #expect(step11)  // and close
  #expect(state.transition == nil && !state.closeAfterExit)
}

@Test("Showing the viewer again calls off a close that waits for full screen to end")
func showCancelsPendingClose() {
  var state = NativeViewerFullScreenState()
  state.willEnter()
  _ = state.didEnter()
  let step12 = state.close(isFullScreen: true)
  #expect(step12 == .exitFullScreenFirst)
  state.willExit()
  state.show()
  #expect(state.isOpen(windowUp: true))
  // full screen asked for again: waits for the exit, then toggles back
  let step13 = state.enter(isFullScreen: true)
  #expect(step13 == .waitForTransition)
  let step14 = state.didExit()
  #expect(!step14)
  let step15 = state.enter(isFullScreen: false)
  #expect(step15 == .toggle)
}

@Test("A failed entry is reported, and a close that waited for it goes ahead")
func failedFullScreenEntry() {
  var state = NativeViewerFullScreenState()
  let step16 = state.enter(isFullScreen: false)
  #expect(step16 == .toggle)
  state.willEnter()
  state.didFailToEnter()
  #expect(state.failedToEnter && state.transition == nil)
  // the next attempt starts afresh
  let step17 = state.enter(isFullScreen: false)
  #expect(step17 == .toggle)
  #expect(!state.failedToEnter)

  state.willEnter()
  let step18 = state.close(isFullScreen: false)
  #expect(step18 == .waitForTransition)
  state.didFailToEnter()
  #expect(state.closeAfterExit)
  let step19 = state.didExit()
  #expect(step19)  // what the presenter does on that failure

  state.willEnter()
  state.reset()
  #expect(state == NativeViewerFullScreenState())
}

@Test("A close that waits too long for full screen to end goes ahead")
func closeAfterExitTimesOut() {
  var state = NativeViewerFullScreenState()
  state.willEnter()
  _ = state.didEnter()
  let step = state.close(isFullScreen: true)
  #expect(step == .exitFullScreenFirst)
  state.willExit()
  // no didExit: the safety timer closes the viewer
  let timedOut = state.closeTimedOut()
  #expect(timedOut)
  #expect(state.transition == nil && !state.closeAfterExit)
  #expect(state.isOpen(windowUp: false) == false)
  // a late didExit then closes nothing more
  let late = state.didExit()
  #expect(!late)
  // a timer of a close that was called off (shown again) does nothing
  let again = state.close(isFullScreen: true)
  #expect(again == .exitFullScreenFirst)
  state.show()
  let calledOff = state.closeTimedOut()
  #expect(!calledOff)
}

@MainActor
@Test("Showing full screen is given less time than a control request")
func fullScreenTimeoutFitsTheRequest() {
  #expect(NativeVMDisplayPresenter.fullScreenTimeout < SharedDirectoryControlService.defaultTimeout - 3)
  #expect(NativeVMDisplayPresenter.closeAfterExitTimeout < NativeVMDisplayPresenter.fullScreenTimeout)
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

  // busy windows wait for the event that ends it
  var transition = changed
  transition.transitionRunning = true
  #expect(transition.decision == .waitForEvent)
  var miniaturized = changed
  miniaturized.miniaturized = true
  #expect(miniaturized.decision == .waitForEvent)
  var closing = changed
  closing.closing = true
  #expect(closing.decision == .waitForEvent)
  // a drag across screens: again a moment later
  var dragging = changed
  dragging.mouseDown = true
  #expect(dragging.decision == .retrySoon)
  // busy, but the scale is right: nothing waits
  var settled = NativeViewerScaleCheck(attachedScale: 1, currentScale: 1, viewAttached: true)
  settled.transitionRunning = true
  settled.mouseDown = true
  #expect(settled.decision == .none)
  // a busy window waits for its event before a mouse button is looked at
  var busyDragging = changed
  busyDragging.transitionRunning = true
  busyDragging.mouseDown = true
  #expect(busyDragging.decision == .waitForEvent)
  // busy, but no view attached (closed): nothing to do, nothing waits
  var busyDetached = NativeViewerScaleCheck(attachedScale: 2, currentScale: 1, viewAttached: false)
  busyDetached.transitionRunning = true
  busyDetached.miniaturized = true
  busyDetached.closing = true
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
