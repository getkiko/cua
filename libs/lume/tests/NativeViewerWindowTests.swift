import AppKit
import ObjectiveC
import Testing

@testable import lume

private let laptop = NativeViewerStrip.Screen(
  number: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), housing: 33)
private let external = NativeViewerStrip.Screen(
  number: 2, frame: CGRect(x: 1728, y: 0, width: 2560, height: 1440), housing: 0)
private let below = CGRect(x: 0, y: 0, width: 1728, height: 1084)

@Test("The strip is taken only on a screen with a camera housing")
func stripOnlyWithHousing() {
  let strip = NativeViewerStrip()
  #expect(strip.takes(laptop))
  #expect(!strip.takes(external))
  #expect(!strip.takes(nil))
  #expect(strip.covered(by: laptop.frame, on: laptop))
  #expect(!strip.covered(by: below, on: laptop))
  #expect(!strip.covered(by: external.frame, on: external))
}

@Test("A strip macOS refuses is not asked for again, until another screen or another full screen")
func stripRefused() {
  var strip = NativeViewerStrip()
  func settled(at frame: CGRect, on screen: NativeViewerStrip.Screen) -> Bool {
    strip.settled(at: frame, on: screen)
  }
  #expect(!settled(at: laptop.frame, on: laptop))
  #expect(strip.takes(laptop))

  #expect(settled(at: below, on: laptop))
  #expect(!strip.takes(laptop))
  #expect(!settled(at: below, on: laptop))  // said once

  // its Space dragged to the external display and back
  #expect(!settled(at: external.frame, on: external))
  #expect(strip.takes(laptop))

  #expect(settled(at: below, on: laptop))
  strip.reset()
  #expect(strip.takes(laptop))
}

@Test("Only the screen less the strip is a refusal: another frame is on its way")
func stripNotRefusedOnTheWay() {
  var strip = NativeViewerStrip()
  func settled(_ frame: CGRect) -> Bool { strip.settled(at: frame, on: laptop) }
  // the display it was on is gone, or the resolution has just changed
  #expect(!settled(CGRect(x: 0, y: 0, width: 2560, height: 1440)))
  #expect(!settled(CGRect(x: 0, y: 0, width: 1512, height: 949)))
  #expect(!settled(CGRect(x: 40, y: 0, width: 1728, height: 1084)))
  #expect(strip.takes(laptop))
  // a menu bar a point higher than the housing
  #expect(settled(CGRect(x: 0, y: 0, width: 1728, height: 1083)))
  #expect(!strip.takes(laptop))
  // it got the whole screen after all
  #expect(!settled(laptop.frame))
  #expect(strip.takes(laptop))
}

@Test("The menu bar comes to a pointer that rests at the top edge, and goes with it")
func menuBarComesToRestingPointer() {
  var bar = NativeViewerMenuBar()
  func moved(
    _ x: CGFloat = 700, atEdge: Bool, inStrip: Bool, pressed: Bool
  ) -> NativeViewerMenuBar.Wait {
    bar.pointerMoved(
      to: CGPoint(x: x, y: 1117), atEdge: atEdge, inStrip: inStrip, pressed: pressed)
  }
  func rested(_ x: CGFloat = 700, atEdge: Bool = true, pressed: Bool = false) {
    bar.pointerRested(at: CGPoint(x: x, y: 1117), atEdge: atEdge, pressed: pressed)
  }
  #expect(bar.keptAway)
  // the guest's menu bar is used below the edge
  #expect(moved(atEdge: false, inStrip: true, pressed: false) == .cancel)
  #expect(moved(atEdge: true, inStrip: true, pressed: false) == .start)
  rested()
  #expect(!bar.keptAway && !bar.revealed)

  bar.shows(menuBar: true, toolbar: false)
  bar.shows(menuBar: true, toolbar: true)
  #expect(bar.revealed && bar.toolbarRevealed)
  // the pointer goes down to the toolbar: macOS decides when they go
  #expect(moved(atEdge: false, inStrip: false, pressed: false) == .cancel)
  #expect(!bar.keptAway)
  bar.shows(menuBar: true, toolbar: false)
  bar.shows(menuBar: false, toolbar: false)
  #expect(bar.keptAway)
}

@Test("The menu bar does not come for a click at the top, a drag, or a pointer that passes by")
func menuBarStaysAway() {
  var bar = NativeViewerMenuBar()
  func moved(
    _ x: CGFloat = 700, atEdge: Bool, inStrip: Bool, pressed: Bool
  ) -> NativeViewerMenuBar.Wait {
    bar.pointerMoved(
      to: CGPoint(x: x, y: 1117), atEdge: atEdge, inStrip: inStrip, pressed: pressed)
  }
  func rested(_ x: CGFloat = 700, atEdge: Bool = true, pressed: Bool = false) {
    bar.pointerRested(at: CGPoint(x: x, y: 1117), atEdge: atEdge, pressed: pressed)
  }
  // a click on the guest's menu bar: not until the pointer left it
  bar.pointerPressed(inStrip: true)
  #expect(moved(atEdge: true, inStrip: true, pressed: false) == .cancel)
  rested()
  #expect(bar.keptAway)
  #expect(moved(atEdge: false, inStrip: false, pressed: false) == .cancel)
  #expect(moved(atEdge: true, inStrip: true, pressed: false) == .start)
  // a drag
  #expect(moved(atEdge: true, inStrip: true, pressed: true) == .cancel)
  // allowed, and gone before macOS showed it
  rested()
  #expect(moved(atEdge: false, inStrip: false, pressed: false) == .cancel)
  #expect(bar.keptAway)
  // a click elsewhere, or on the menu bar itself, changes nothing
  bar.pointerPressed(inStrip: false)
  #expect(moved(atEdge: true, inStrip: true, pressed: false) == .start)
  rested()
  bar.shows(menuBar: true, toolbar: true)
  bar.pointerPressed(inStrip: true)
  #expect(!bar.keptAway && bar.revealed)
}

@Test("A pointer that slides along the top edge, or has gone when the wait ends, does not rest")
func pointerSlidesAlongTheEdge() {
  var bar = NativeViewerMenuBar()
  func moved(_ x: CGFloat) -> NativeViewerMenuBar.Wait {
    bar.pointerMoved(to: CGPoint(x: x, y: 1117), atEdge: true, inStrip: true, pressed: false)
  }
  #expect(moved(100) == .start)
  #expect(moved(101) == .goOn)
  #expect(moved(102) == .goOn)
  #expect(moved(110) == .start)  // it slides: the wait begins anew
  #expect(moved(200) == .start)
  // on a screen above when the wait ends
  bar.pointerRested(at: CGPoint(x: 200, y: 1300), atEdge: false, pressed: false)
  #expect(bar.keptAway)
  #expect(moved(200) == .start)
  bar.pointerRested(at: CGPoint(x: 260, y: 1117), atEdge: true, pressed: false)
  #expect(bar.keptAway)
  #expect(moved(260) == .start)
  bar.pointerRested(at: CGPoint(x: 260, y: 1117), atEdge: true, pressed: true)
  #expect(bar.keptAway)
  #expect(moved(260) == .start)
  bar.pointerRested(at: CGPoint(x: 261, y: 1117), atEdge: true, pressed: false)
  #expect(!bar.keptAway)
}

@MainActor
@Test("Scale to fit below the camera, ticked for the app that started Lume, does not reach it")
func cameraCompatibilityModeIsLeft() {
  let names = ["APPLE_DISPLAY_SAFE_AREA_COMPATIBILITY_MODE", "_NS_SAFE_APERTURE_COMPATIBILITY_MODES"]
  for name in names { setenv(name, "YES", 1) }
  NativeApplicationLoop.leaveCameraCompatibilityMode()
  for name in names { #expect(getenv(name) == nil) }
}

/// AppKit's object for a full-screen window, without a Space: one that would
/// have to leave room for the menu bar ("always show the menu bar").
@MainActor
private func contentController(for window: NSWindow) throws -> NSObject {
  let type = try #require(NSClassFromString("_NSFullScreenContentController"))
  let controller = try #require(class_createInstance(type, 0) as? NSObject)
  let windowIvar = try #require(class_getInstanceVariable(type, "_window"))
  object_setIvar(controller, windowIvar, window)
  let base = Unmanaged.passUnretained(controller).toOpaque()
  let options = try #require(class_getInstanceVariable(type, "_presentationOptions"))
  base.storeBytes(
    of: NSApplication.PresentationOptions.autoHideMenuBar.rawValue,
    toByteOffset: ivar_getOffset(options), as: UInt.self)
  let always = try #require(class_getInstanceVariable(type, "_hasAlwaysVisibleMenuBar"))
  base.storeBytes(of: 1, toByteOffset: ivar_getOffset(always), as: UInt8.self)
  return controller
}

@MainActor
private func leavesRoomForMenuBar(_ controller: NSObject) throws -> Bool {
  typealias Question = @convention(c) (NSObject, Selector) -> Bool
  let selector = NSSelectorFromString("reservesSpaceForMenuBarInFullScreen")
  let method = try #require(class_getInstanceMethod(type(of: controller), selector))
  return unsafeBitCast(method_getImplementation(method), to: Question.self)(controller, selector)
}

@MainActor
@Test("AppKit is told that the viewer's window alone leaves no room for the menu bar")
func onlyTheViewerTakesTheStrip() throws {
  // (macOS before 27 may lack what it takes: the strip stays black there)
  guard #available(macOS 27, *) else { return }
  try #require(AppKitFullScreen.isHooked)
  try #require(WindowServerMenuBar.shared != nil)
  // never shown
  let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
  let viewer = NativeViewerWindow(
    contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
  viewer.isReleasedWhenClosed = false
  let other = NSWindow(
    contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
  other.isReleasedWhenClosed = false
  // a runner without a screen has none to cover
  guard viewer.screen != nil else { return }

  viewer.housing = { _ in 33 }
  // the controllers are not whole: they are not to be released
  let ofViewer = Unmanaged.passRetained(try contentController(for: viewer)).takeUnretainedValue()
  let ofOther = Unmanaged.passRetained(try contentController(for: other)).takeUnretainedValue()
  #expect(try leavesRoomForMenuBar(ofOther))
  #expect(try !leavesRoomForMenuBar(ofViewer))
  #expect(viewer.stripState == "not covered yet")

  // without a housing AppKit's own answer stands
  viewer.housing = { _ in 0 }
  #expect(try leavesRoomForMenuBar(ofViewer))
  #expect(viewer.stripState == "none")
}

@MainActor
@Test("A window that is not full screen changes nothing about the menu bar, and moves as asked")
func viewerWindowOutsideFullScreen() {
  let viewer = NativeViewerWindow(
    contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
    styleMask: [.titled, .resizable], backing: .buffered, defer: true)
  viewer.isReleasedWhenClosed = false
  viewer.housing = { _ in 33 }
  viewer.frameChanged()
  viewer.settled()
  #expect(!viewer.coversStrip)
  let moved = CGRect(x: 40, y: 50, width: 500, height: 400)
  viewer.setFrame(moved, display: true)
  #expect(viewer.frame == moved)
  viewer.leavesFullScreen()
  #expect(NSApplication.shared.presentationOptions == [])
}
