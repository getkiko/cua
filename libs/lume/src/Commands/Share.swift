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

  /// One line per directory (access, kind, guest name or tag, host path),
  /// then the share slot count when the VM has slots.
  static func table(_ directories: [SharedDirectoryInfo], slots: SharedDirectorySlots?) -> String {
    var lines: [String] = []
    if directories.isEmpty {
      lines.append("No shared directories")
    } else {
      func label(_ directory: SharedDirectoryInfo) -> String {
        directory.tag ?? directory.guestName ?? "-"
      }
      let width = directories.reduce("name or tag".count) { max($0, label($1).count) } + 2
      func row(_ access: String, _ kind: String, _ name: String, _ path: String) -> String {
        access.padding(toLength: 12, withPad: " ", startingAt: 0)
          + kind.padding(toLength: 11, withPad: " ", startingAt: 0)
          + name.padding(toLength: width, withPad: " ", startingAt: 0) + path
      }
      lines.append(row("access", "kind", "name or tag", "host path"))
      lines += directories.map { row(access($0), $0.kind.rawValue, label($0), $0.hostPath) }
    }
    if let slots, slots.total > 0 {
      lines.append("Share slots: \(slots.free.count) of \(slots.total) free")
    }
    return lines.joined(separator: "\n")
  }

  /// The JSON form of a listing: the directories and the share slots.
  struct Listing: Encodable {
    let directories: [SharedDirectoryInfo]
    let slots: SharedDirectorySlots

    init(_ response: SharedDirectoryControlResponse) {
      directories = response.directories
      slots = response.slots ?? SharedDirectorySlots(total: 0, free: [])
    }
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
      native viewer; nothing is restarted. Without --tag a macOS guest sees it
      at /Volumes/My Shared Files/<guest name>. The guest name is the directory's
      name, with " (2)", " (3)", … appended when that name is already shared.
      Sharing a directory again changes its access and keeps its name.

      With --tag the directory gets a VirtioFS device of its own, which the
      guest mounts wherever it wants, for example at the path it has on the
      host: `mount_virtiofs <tag> <directory>` in a macOS guest (as root),
      `mount -t virtiofs <tag> <directory>` in a Linux guest. The devices
      (share slots) must be reserved before the VM starts, with
      `lume set <name> --share-slots <count>`. `--tag auto` takes the first
      free slot; `--tag lume-share-3` takes that one.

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

  @Option(
    name: .long,
    help: "Share through a share slot the guest mounts itself: 'auto' for the first free slot, or a slot's tag (lume-share-0, …)")
  var tag: String?

  @Flag(name: .long, help: "List the directories shared with the VM")
  var list = false

  @Option(name: [.long, .customShort("f")], help: "Output format (json|text)")
  var format: FormatOption = .text

  @Option(name: .customLong("storage"), help: "VM storage location to use or direct path to VM location")
  var storage: String?

  func validate() throws {
    if list {
      if directory != nil || readOnly || tag != nil {
        throw ValidationError("--list takes no directory, --read-only or --tag.")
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
          ? try SharedDirectoryPrinter.json(SharedDirectoryPrinter.Listing(response))
          : SharedDirectoryPrinter.table(response.directories, slots: response.slots))
      return
    }

    let path = SharedDirectoryPrinter.absolutePath(directory)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw SharedDirectoryControlError.rejected(
        "Host path does not exist or is not a directory: \(path)")
    }

    let response = try await controller.sharedDirectories(
      name: name, storage: storage, request: .add(hostPath: path, readOnly: readOnly, tag: tag))
    guard let shared = response.directory else {
      throw SharedDirectoryControlError.rejected(
        "The running VM process did not report the shared directory.")
    }
    if format == .json {
      print(try SharedDirectoryPrinter.json(shared))
    } else if let tag = shared.tag {
      print(
        "Shared \(shared.hostPath) with '\(name)' on tag '\(tag)' "
          + "(\(SharedDirectoryPrinter.access(shared))).")
      print("Mount it in a macOS guest (as root): \(shared.macOSGuestMountCommand ?? "")")
    } else {
      print(
        "Shared \(shared.hostPath) with '\(name)' as '\(shared.guestName ?? "")' "
          + "(\(SharedDirectoryPrinter.access(shared))).")
      print("macOS guest path: \(shared.macOSGuestPath ?? "")")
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

      A directory shared with --tag frees its share slot. Unmount it in the
      guest first: the slot is emptied whether or not the guest still has it
      mounted.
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
      print(try SharedDirectoryPrinter.json(SharedDirectoryPrinter.Listing(response)))
    } else {
      print("Stopped sharing \(response.directory?.hostPath ?? path) with '\(name)'.")
    }
  }
}
