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
      the native viewer again, as its close button does.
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

  @Flag(name: .customLong("status"), help: "Print whether the native viewer is 'open' or 'closed' instead of opening one")
  var status: Bool = false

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
      print(answer.displayOpen == true ? "open" : "closed")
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
