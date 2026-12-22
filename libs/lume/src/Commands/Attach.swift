import AppKit
import ArgumentParser
import Foundation

enum AttachDisplayMode: String, CaseIterable, ExpressibleByArgument, Sendable {
  case native
  case vnc
}

enum AttachError: LocalizedError {
  case vmNotRunning(String)
  case vncUnavailable(String)
  case failedToOpenVNC

  var errorDescription: String? {
    switch self {
    case .vmNotRunning(let name):
      return "VM '\(name)' is not running."
    case .vncUnavailable(let name):
      return "VM '\(name)' does not have an active VNC session."
    case .failedToOpenVNC:
      return "Failed to open the VNC session in Screen Sharing."
    }
  }
}

struct Attach: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "attach",
    abstract: "Open a viewer for a running virtual machine",
    discussion: """
      Native display is preferred when the owning `lume run` process supports
      live attachment. VNC is used as the automatic fallback. `--close` closes
      the native viewer again, as its close button does. `--fullscreen` shows
      the native viewer full screen, in a Space of its own (no VNC fallback),
      on the screen `--screen` names; `--exit-fullscreen` takes it out of full
      screen again, leaving it open.
      """
  )

  @Argument(help: "Name of the virtual machine", completion: .custom(completeVMName))
  var name: String

  @Option(help: "Viewer to open: 'native' or 'vnc' (default: native with VNC fallback)")
  var display: AttachDisplayMode?

  @Option(name: .customLong("storage"), help: "VM storage location to use")
  var storage: String?

  @Flag(name: .customLong("close"), help: "Close the native viewer instead of opening one; the VM keeps running")
  var close: Bool = false

  @Flag(
    name: .customLong("status"),
    help: "Print whether the native viewer is 'fullscreen', 'open' or 'closed', then 'pid <n>' of the process that shows it, instead of opening one"
  )
  var status: Bool = false

  @Flag(
    name: .customLong("fullscreen"),
    help: "Show the native viewer full screen, in a Space of its own; waits until it is"
  )
  var fullScreen: Bool = false

  @Option(
    name: .customLong("screen"),
    help: "With --fullscreen: the screen to show it on, by its CGDirectDisplayID (default: the one the viewer is on)"
  )
  var screen: UInt32?

  @Flag(
    name: .customLong("exit-fullscreen"),
    help: "Take the native viewer out of full screen; it stays open. Nothing to do when it is not full screen"
  )
  var exitFullScreen: Bool = false

  func validate() throws {
    if exitFullScreen {
      if fullScreen || close || status {
        throw ValidationError(
          "--exit-fullscreen cannot be combined with --fullscreen, --close or --status.")
      }
      if display == .vnc {
        throw ValidationError(
          "--exit-fullscreen is about the native viewer; it cannot be combined with --display vnc.")
      }
    }
    if screen != nil, !fullScreen {
      throw ValidationError("--screen is only for --fullscreen.")
    }
    guard fullScreen else { return }
    if close || status {
      throw ValidationError("--fullscreen cannot be combined with --close or --status.")
    }
    if display == .vnc {
      throw ValidationError(
        "--fullscreen shows the native viewer; it cannot be combined with --display vnc.")
    }
  }

  @MainActor
  func run() async throws {
    TelemetryClient.shared.record(event: "lume_attach")

    let controller = LumeController()
    let details = try controller.getDetails(name: name, storage: storage)
    guard details.status == "running" else {
      throw AttachError.vmNotRunning(name)
    }
    let vm = try controller.get(name: name, storage: storage)
    let vmDirectory = vm.vmDirContext.dir

    if status {
      let answer = try await SharedDirectoryControlService.send(.displayStatus, to: vmDirectory)
      print(Self.statusWord(answer))
      if let pid = answer.displayOwnerPID {
        print("pid \(pid)")
      }
      return
    }

    if fullScreen {
      _ = try await SharedDirectoryControlService.send(
        .showDisplayFullScreen(on: screen), to: vmDirectory)
      print("Showed the native display of '\(name)' full screen.")
      return
    }

    if exitFullScreen {
      _ = try await SharedDirectoryControlService.send(.exitDisplayFullScreen, to: vmDirectory)
      print("The native display of '\(name)' is not full screen.")
      return
    }

    if close {
      _ = try await SharedDirectoryControlService.send(.hideDisplay, to: vmDirectory)
      print("Closed the native display of '\(name)'.")
      return
    }

    switch display {
    case .native:
      try NativeDisplayAttachService.requestNativeDisplay(vmDirectory: vmDirectory)
      print("Requested native display for '\(name)'.")
    case .vnc:
      try openVNC(details: details)
    case nil:
      if NativeDisplayAttachService.isAvailable(vmDirectory: vmDirectory) {
        do {
          try NativeDisplayAttachService.requestNativeDisplay(vmDirectory: vmDirectory)
          print("Requested native display for '\(name)'.")
          return
        } catch {
          Logger.debug(
            "Native display attachment failed; falling back to VNC",
            metadata: [
              "name": name,
              "error": error.localizedDescription,
            ])
        }
      }
      try openVNC(details: details)
    }
  }

  /// The first line `--status` prints.
  static func statusWord(_ answer: SharedDirectoryControlResponse) -> String {
    guard answer.displayOpen == true else { return "closed" }
    return answer.displayFullScreen == true ? "fullscreen" : "open"
  }

  private func openVNC(details: VMDetails) throws {
    guard let value = details.vncUrl,
      let url = URL(string: value),
      !value.isEmpty
    else {
      throw AttachError.vncUnavailable(name)
    }
    guard NSWorkspace.shared.open(url) else {
      throw AttachError.failedToOpenVNC
    }
    print("Opened VNC display for '\(name)'.")
  }
}
