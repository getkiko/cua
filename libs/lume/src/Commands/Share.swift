import ArgumentParser
import Foundation

/// Text and JSON output shared by `lume share` and `lume unshare`.
enum SharedDirectoryPrinter {
  static func json<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
  }

  static func access(_ directory: SharedDirectoryInfo) -> String {
    directory.readOnly ? "read-only" : "read-write"
  }

  /// One line per directory: access, guest name, host path.
  static func table(_ directories: [SharedDirectoryInfo]) -> String {
    guard !directories.isEmpty else { return "No shared directories" }
    let nameWidth = directories.reduce("guest name".count) { max($0, $1.guestName.count) } + 2
    func row(_ access: String, _ name: String, _ path: String) -> String {
      access.padding(toLength: 12, withPad: " ", startingAt: 0)
        + name.padding(toLength: nameWidth, withPad: " ", startingAt: 0) + path
    }
    return ([row("access", "guest name", "host path")]
      + directories.map { row(access($0), $0.guestName, $0.hostPath) })
      .joined(separator: "\n")
  }

  /// Makes a path given on the command line absolute. The process that owns
  /// the VM has its own working directory, so it only accepts absolute paths.
  static func absolutePath(_ path: String) -> String {
    let expanded = NSString(string: path).expandingTildeInPath
    return URL(
      fileURLWithPath: expanded,
      relativeTo: URL(
        fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    ).standardizedFileURL.path
  }
}

struct Share: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "share",
    abstract: "Share a host directory with a running virtual machine",
    discussion: """
      The directory is added while the VM runs, like "Share a Folder" in the
      native viewer; nothing is restarted. A macOS guest sees it at
      /Volumes/My Shared Files/<guest name>. The guest name is the directory's
      name, with " (2)", " (3)", … appended when that name is already shared.
      Sharing a directory again changes its access and keeps its name.

      Directories shared this way last until the VM stops. Use
      `lume run --shared-dir` for the ones every run should have.

      With --list the command prints every directory the VM currently shares,
      including those from `lume run --shared-dir` and the viewer's menu.
      """
  )

  @Argument(help: "Name of the virtual machine", completion: .custom(completeVMName))
  var name: String

  @Argument(help: "Host directory to share", completion: .directory)
  var directory: String?

  @Flag(name: .customLong("read-only"), help: "Share the directory read-only")
  var readOnly = false

  @Flag(name: .long, help: "List the directories shared with the VM")
  var list = false

  @Option(name: [.long, .customShort("f")], help: "Output format (json|text)")
  var format: FormatOption = .text

  @Option(name: .customLong("storage"), help: "VM storage location to use or direct path to VM location")
  var storage: String?

  func validate() throws {
    if list {
      if directory != nil || readOnly {
        throw ValidationError("--list takes no directory and no --read-only.")
      }
    } else if directory == nil {
      throw ValidationError("Give a host directory to share, or --list.")
    }
  }

  @MainActor
  func run() async throws {
    let controller = LumeController()
    guard let directory else {
      let response = try await controller.sharedDirectories(
        name: name, storage: storage, request: .list)
      print(
        format == .json
          ? try SharedDirectoryPrinter.json(response.directories)
          : SharedDirectoryPrinter.table(response.directories))
      return
    }

    let path = SharedDirectoryPrinter.absolutePath(directory)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw ValidationError("Host path does not exist or is not a directory: \(path)")
    }

    let response = try await controller.sharedDirectories(
      name: name, storage: storage, request: .add(hostPath: path, readOnly: readOnly))
    guard let shared = response.directory else {
      throw SharedDirectoryControlError.ownerError(
        "The running VM process did not report the shared directory.")
    }
    if format == .json {
      print(try SharedDirectoryPrinter.json(shared))
    } else {
      print(
        "Shared \(shared.hostPath) with '\(name)' as '\(shared.guestName)' "
          + "(\(SharedDirectoryPrinter.access(shared))).")
      print("macOS guest path: \(shared.macOSGuestPath)")
    }
  }
}

struct Unshare: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "unshare",
    abstract: "Stop sharing a host directory with a running virtual machine",
    discussion: """
      Removes a directory that `lume share`, `lume run --shared-dir` or the
      native viewer shared, while the VM runs. The guest names of the remaining
      directories are assigned again in order, so a de-duplicated name such as
      "docs (2)" can become "docs". `lume share <name> --list` shows them.
      """
  )

  @Argument(help: "Name of the virtual machine", completion: .custom(completeVMName))
  var name: String

  @Argument(help: "Host directory to stop sharing", completion: .directory)
  var directory: String

  @Option(name: [.long, .customShort("f")], help: "Output format (json|text)")
  var format: FormatOption = .text

  @Option(name: .customLong("storage"), help: "VM storage location to use or direct path to VM location")
  var storage: String?

  @MainActor
  func run() async throws {
    let path = SharedDirectoryPrinter.absolutePath(directory)
    let response = try await LumeController().sharedDirectories(
      name: name, storage: storage, request: .remove(hostPath: path))
    if format == .json {
      print(try SharedDirectoryPrinter.json(response.directories))
    } else {
      print("Stopped sharing \(response.directory?.hostPath ?? path) with '\(name)'.")
    }
  }
}
