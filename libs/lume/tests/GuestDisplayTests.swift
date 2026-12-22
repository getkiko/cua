import CoreGraphics
import Foundation
import Testing

@testable import lume

private enum DisplayTestError: Error { case refused }

/// Stands for the framework and the guest: records what is asked, and has
/// the pictures arrive when the test says so.
@MainActor
private final class FakeDisplay {
  private(set) var asked: [GuestDisplaySize] = []
  var error: Error?

  func reconfigure(_ size: GuestDisplaySize) throws {
    asked.append(size)
    if let error { throw error }
  }
}

private let base = GuestDisplaySize(width: 3456, height: 2234, pixelsPerInch: 220)
private let external = GuestDisplaySize(width: 2560, height: 1440, pixelsPerInch: 72)

@MainActor
private func makeController(
  _ display: FakeDisplay, timeout: TimeInterval = 5
) -> GuestDisplayController {
  GuestDisplayController(base: base, macOS: true, name: "vm", timeout: timeout) { size in
    try display.reconfigure(size)
  }
}

@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async throws {
  // (the whole suite at once keeps the main actor busy for seconds)
  let deadline = Date().addingTimeInterval(30)
  while !condition() {
    guard Date() < deadline else {
      Issue.record("Timed out waiting for the display controller")
      return
    }
    try await Task.sleep(nanoseconds: 5_000_000)
  }
}

private func pixels(_ size: GuestDisplaySize) -> CGSize {
  CGSize(width: size.width, height: size.height)
}

@Test("A macOS guest covers a screen at the screen's own scale")
func guestDisplayCoversScreen() {
  let plain = CGSize(width: 2560, height: 1440)
  #expect(GuestDisplaySize.covering(points: plain, scale: 1, macOS: true) == external)
  #expect(
    GuestDisplaySize.covering(points: plain, scale: 2, macOS: true)
      == GuestDisplaySize(width: 5120, height: 2880, pixelsPerInch: 220))
  // the laptop's own screen is what the VM is configured with: no change
  #expect(
    GuestDisplaySize.covering(points: CGSize(width: 1728, height: 1117), scale: 2, macOS: true)
      == base)
}

@Test("With a Retina screen besides, a 1x screen is covered at 2x, up to a limit")
func guestDisplayKeepsRetina() {
  func covering(_ width: CGFloat, _ height: CGFloat, macOS: Bool = true) -> GuestDisplaySize? {
    GuestDisplaySize.covering(
      points: CGSize(width: width, height: height), scale: 1, retinaElsewhere: true, macOS: macOS)
  }
  #expect(covering(2560, 1440) == GuestDisplaySize(width: 5120, height: 2880, pixelsPerInch: 220))
  #expect(covering(1920, 1080) == GuestDisplaySize(width: 3840, height: 2160, pixelsPerInch: 220))
  #expect(covering(3840, 2160) == GuestDisplaySize(width: 3840, height: 2160, pixelsPerInch: 72))
  #expect(
    covering(1920, 1080, macOS: false)
      == GuestDisplaySize(width: 1920, height: 1080, pixelsPerInch: 72))
}

@Test("A guest that is told no density gets the screen's points as pixels")
func guestDisplayWithoutDensity() {
  #expect(
    GuestDisplaySize.covering(points: CGSize(width: 1728, height: 1117), scale: 2, macOS: false)
      == GuestDisplaySize(width: 1728, height: 1117, pixelsPerInch: 72))
}

@Test("Screen sizes that make no sense are refused")
func guestDisplaySenselessSizes() {
  for (points, scale) in [
    (CGSize.zero, 2.0), (CGSize(width: CGFloat.nan, height: 100), 1),
    (CGSize(width: 100, height: CGFloat.infinity), 1), (CGSize(width: 100, height: 100), 0),
  ] {
    #expect(GuestDisplaySize.covering(points: points, scale: scale, macOS: true) == nil)
  }
}

@MainActor
@Test("Covering a screen and leaving it asks once each, and reports what arrives")
func guestDisplayCoverAndRestore() async throws {
  let display = FakeDisplay()
  let controller = makeController(display)
  var changes: [GuestDisplaySize] = []
  controller.onChange = { changes.append($0) }

  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  try await eventually { display.asked == [external] }
  #expect(controller.current == base)  // until its pictures arrive

  controller.arrived(pixels(external))
  controller.arrived(pixels(external))
  #expect(controller.current == external)
  #expect(changes == [external])

  controller.restore()
  try await eventually { display.asked == [external, base] }
  controller.arrived(pixels(base))
  #expect(changes == [external, base])
}

@MainActor
@Test("The configured size is never asked for when the guest has it")
func guestDisplayRestoreIsIdle() async throws {
  let display = FakeDisplay()
  let controller = makeController(display)
  controller.restore()
  controller.cover(points: CGSize(width: 1728, height: 1117), scale: 2)
  try await Task.sleep(nanoseconds: 50_000_000)
  #expect(display.asked.isEmpty)
}

@MainActor
@Test("Pictures of an earlier request do not count")
func guestDisplayIgnoresEarlierRequest() async throws {
  let display = FakeDisplay()
  let controller = makeController(display)
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  controller.cover(points: CGSize(width: 1920, height: 1080), scale: 1)
  try await eventually { display.asked.count == 2 }
  controller.arrived(pixels(external))
  #expect(controller.current == base)
  controller.arrived(CGSize(width: 1920, height: 1080))
  #expect(controller.current.width == 1920)
}

@MainActor
@Test("A guest that does not answer gets its old size back, and is asked again the next time")
func guestDisplayNoAnswer() async throws {
  let display = FakeDisplay()
  let controller = makeController(display, timeout: 0.05)
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  try await eventually { display.asked == [external, base] }
  #expect(controller.current == base)
  #expect(!controller.waiting)

  // (a guest that was still starting)
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  try await eventually { display.asked == [external, base, external] }
}

@MainActor
@Test("A size the framework refuses is taken back at once, and does not stand in the way of another")
func guestDisplayRefused() async throws {
  let display = FakeDisplay()
  display.error = DisplayTestError.refused
  let controller = makeController(display)
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  try await eventually { display.asked == [external, base] }
  #expect(!controller.waiting)
  display.error = nil
  controller.cover(points: CGSize(width: 1920, height: 1080), scale: 1)
  try await eventually { display.asked.count == 3 }
  controller.arrived(CGSize(width: 1920, height: 1080))
  #expect(controller.current.width == 1920)
}

@MainActor
@Test("A size left and asked for again is reported again")
func guestDisplayAskedAgain() async throws {
  let display = FakeDisplay()
  let controller = makeController(display)
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  controller.arrived(pixels(external))
  var changes: [GuestDisplaySize] = []
  controller.onChange = { changes.append($0) }
  controller.restore()
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  controller.arrived(pixels(base))  // of the request in between
  #expect(changes.isEmpty)
  controller.arrived(pixels(external))
  #expect(changes == [external])
  try await eventually { display.asked == [external, base, external] }
}

@MainActor
@Test("Before a save the configured size is waited for, but not for ever")
func guestDisplayRestoreAndWait() async throws {
  let display = FakeDisplay()
  let controller = makeController(display)
  // a request on its way counts, though the guest still has its size
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  let waiting = Task { await controller.restoreAndWait() }
  try await eventually { display.asked == [external, base] }
  #expect(controller.waiting)
  controller.arrived(pixels(base))
  #expect(await waiting.value)

  let silent = FakeDisplay()
  let short = makeController(silent, timeout: 0.05)
  short.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  short.arrived(pixels(external))
  #expect(short.current == external)
  #expect(await short.restoreAndWait() == false)
  // the next save asks again
  #expect(await short.restoreAndWait() == false)
  #expect(silent.asked == [external, base, base])
}

@MainActor
@Test("While the VM is saved the guest keeps the configured size; a VM that goes on gets the viewer's")
func guestDisplaySaving() async throws {
  let display = FakeDisplay()
  let controller = makeController(display)
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  controller.arrived(pixels(external))
  let waiting = Task { await controller.restoreAndWait() }
  try await eventually { display.asked == [external, base] }
  // the viewer's window changes meanwhile
  controller.cover(points: CGSize(width: 1920, height: 1080), scale: 1)
  controller.arrived(pixels(base))
  #expect(await waiting.value)
  #expect(display.asked == [external, base])

  controller.resume()
  let full = GuestDisplaySize(width: 1920, height: 1080, pixelsPerInch: 72)
  try await eventually { display.asked == [external, base, full] }
  controller.arrived(pixels(full))
  #expect(controller.current == full)
  // not saving: nothing to take up again
  controller.resume()
  controller.restore()
  try await eventually { display.asked == [external, base, full, base] }
}

@MainActor
@Test("A stopped controller asks and reports nothing, also of a request under way")
func guestDisplayStopped() async throws {
  let display = FakeDisplay()
  let controller = makeController(display)
  var changes = 0
  controller.onChange = { _ in changes += 1 }
  controller.cover(points: CGSize(width: 2560, height: 1440), scale: 1)
  controller.stop()
  controller.arrived(pixels(external))
  controller.cover(points: CGSize(width: 1920, height: 1080), scale: 1)
  try await Task.sleep(nanoseconds: 50_000_000)
  #expect(display.asked.isEmpty)
  #expect(changes == 0)
}
