import ArgumentParser
import Foundation
import Testing

@testable import lume

@Test("Attach parses native and VNC display choices")
func attachCommandParsing() throws {
  let automatic = try Attach.parse(["test-vm"])
  let native = try Attach.parse(["test-vm", "--display", "native"])
  let vnc = try Attach.parse(["test-vm", "--display=vnc", "--storage", "external"])

  #expect(automatic.display == nil)
  #expect(native.display == .native)
  #expect(vnc.display == .vnc)
  #expect(vnc.storage == "external")
  #expect(throws: Error.self) {
    _ = try Attach.parse(["test-vm", "--display", "none"])
  }
}

@Test("A VM without a registered owner cannot accept native attachment")
func nativeAttachRequiresRegisteredOwner() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }

  let directory = VMDirectory(Path(root.path))
  #expect(!NativeDisplayAttachService.isAvailable(vmDirectory: directory))
  #expect(throws: NativeDisplayAttachError.self) {
    try NativeDisplayAttachService.requestNativeDisplay(vmDirectory: directory)
  }
}

@Test("Attach --fullscreen asks for the native viewer and nothing else")
func attachFullScreenParsing() throws {
  let fullScreen = try Attach.parse(["test-vm", "--fullscreen"])
  #expect(fullScreen.fullScreen)
  #expect(!fullScreen.close && !fullScreen.status)
  let native = try Attach.parse(["test-vm", "--fullscreen", "--display", "native", "--storage", "ssd"])
  #expect(native.fullScreen && native.display == .native && native.storage == "ssd")
  #expect(try !Attach.parse(["test-vm"]).fullScreen)
  #expect(native.screen == nil)
  #expect(try Attach.parse(["test-vm", "--fullscreen", "--screen", "724045333"]).screen == 724_045_333)

  for arguments in [
    ["test-vm", "--fullscreen", "--close"],
    ["test-vm", "--fullscreen", "--status"],
    ["test-vm", "--fullscreen", "--display", "vnc"],
    ["test-vm", "--fullscreen", "--screen", "LG"],
    ["test-vm", "--fullscreen", "--screen", "-1"],
    ["test-vm", "--screen", "1"],
    ["test-vm", "--exit-fullscreen", "--screen", "1"],
    ["test-vm", "--status", "--screen", "1"],
  ] {
    #expect(throws: Error.self) {
      _ = try Attach.parse(arguments)
    }
  }
}

@Test("Attach --status names the viewer's state first")
func attachStatusWord() {
  let closed = SharedDirectoryControlResponse(
    id: "x", displayOpen: false, displayFullScreen: false, displayOwnerPID: 42)
  let open = SharedDirectoryControlResponse(
    id: "x", displayOpen: true, displayFullScreen: false, displayOwnerPID: 42)
  let fullScreen = SharedDirectoryControlResponse(
    id: "x", displayOpen: true, displayFullScreen: true, displayOwnerPID: 42)
  // a window that is closing is closed, whatever its style says
  let closing = SharedDirectoryControlResponse(id: "x", displayOpen: false, displayFullScreen: true)
  #expect(Attach.statusWord(closed) == "closed")
  #expect(Attach.statusWord(open) == "open")
  #expect(Attach.statusWord(fullScreen) == "fullscreen")
  #expect(Attach.statusWord(closing) == "closed")
  #expect(Attach.statusWord(SharedDirectoryControlResponse(id: "x")) == "closed")
}

@Test("Attach --exit-fullscreen is about the native viewer and nothing else")
func attachExitFullScreenParsing() throws {
  let exit = try Attach.parse(["test-vm", "--exit-fullscreen"])
  #expect(exit.exitFullScreen && !exit.fullScreen && !exit.close && !exit.status)
  let native = try Attach.parse(["test-vm", "--exit-fullscreen", "--display", "native", "--storage", "ssd"])
  #expect(native.exitFullScreen && native.display == .native && native.storage == "ssd")
  #expect(try !Attach.parse(["test-vm"]).exitFullScreen)

  for arguments in [
    ["test-vm", "--exit-fullscreen", "--fullscreen"],
    ["test-vm", "--exit-fullscreen", "--close"],
    ["test-vm", "--exit-fullscreen", "--status"],
    ["test-vm", "--exit-fullscreen", "--display", "vnc"],
  ] {
    #expect(throws: Error.self) {
      _ = try Attach.parse(arguments)
    }
  }
}
