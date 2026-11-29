import Foundation
import Testing

@testable import lume

// One VM name in two storage locations: every lookup, log and temporary
// folder must belong to the VM in the location it was asked for.

@Test("A detached run in a named non-default location logs to <vm>@<location>.log")
func detachedLogPerLocation() {
  let home = URL(fileURLWithPath: "/Users/dev", isDirectory: true)
  func path(_ storage: String?) -> String {
    DetachedVMRunner.defaultLogURL(
      vmName: "dev", storage: storage, defaultStorage: "home", channel: .stable,
      userHome: home
    ).path
  }
  #expect(path(nil) == "/Users/dev/Library/Logs/lume/dev.log")
  #expect(path("home") == "/Users/dev/Library/Logs/lume/dev.log")
  #expect(path("") == "/Users/dev/Library/Logs/lume/dev.log")
  #expect(path("ssd") == "/Users/dev/Library/Logs/lume/dev@ssd.log")
  #expect(path("/Volumes/ssd/vms") == "/Users/dev/Library/Logs/lume/dev.log")
  // An "@" in the VM name can never forge another location's log.
  #expect(
    DetachedVMRunner.defaultLogURL(
      vmName: "dev@ssd", defaultStorage: "home", channel: .stable, userHome: home
    ).path == "/Users/dev/Library/Logs/lume/dev_ssd.log")
}

@Test("The lume-config folder is named after the VM folder, not the VM name")
func lumeConfigFolderPerVMFolder() {
  let tmp = URL(fileURLWithPath: "/tmp/t", isDirectory: true)
  let a = VMDirContext.lumeConfigDirectory(vmPath: "/Users/dev/.lume/dev", tmp: tmp)
  let b = VMDirContext.lumeConfigDirectory(vmPath: "/Volumes/ssd/vms/dev", tmp: tmp)
  #expect(a != b)
  #expect(a == VMDirContext.lumeConfigDirectory(vmPath: "/Users/dev/.lume/dev", tmp: tmp))
  #expect(a.deletingLastPathComponent().path == "/tmp/t")
  let name = a.lastPathComponent
  #expect(name.hasPrefix("lume-config-"))
  let hex = name.dropFirst("lume-config-".count)
  #expect(hex.count == 12)
  #expect(hex.allSatisfy { "0123456789abcdef".contains($0) })
}

@MainActor
private final class LocationsTestVMFactory: VMFactory {
  func createVM(
    vmDirContext: VMDirContext,
    imageLoader: ImageLoader?
  ) throws -> VM {
    MockVM(
      vmDirContext: vmDirContext,
      virtualizationServiceFactory: { _ in MockVMVirtualizationService() },
      vncServiceFactory: { MockVNCService(vmDirectory: $0) }
    )
  }
}

private func makeVM(_ dir: VMDirectory, fill: UInt8, mac: String) throws {
  try FileManager.default.createDirectory(at: dir.dir.url, withIntermediateDirectories: true)
  try Data(repeating: fill, count: 1024).write(to: dir.diskPath.url)
  try Data(repeating: fill, count: 1024).write(to: dir.nvramPath.url)
  try dir.saveConfig(
    VMConfig(
      os: "macOS", cpuCount: 2, memorySize: 1 << 30, diskSize: 1024,
      macAddress: mac, display: "1024x768",
      hardwareModel: Data(repeating: 0x22, count: 32),
      machineIdentifier: Data(repeating: fill, count: 32)))
}

@MainActor
@Test("Clone copies the source from the location it was found in, and leaves another location's same-named VM alone")
func cloneAcrossLocations() throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let configDir = base.appendingPathComponent("config")
  let homeDir = base.appendingPathComponent("home")
  let otherDir = base.appendingPathComponent("other")
  for dir in [configDir, homeDir, otherDir] {
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  }
  defer { try? fm.removeItem(at: base) }

  let previousXDGConfigHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
  setenv("XDG_CONFIG_HOME", configDir.path, 1)
  defer {
    if let previousXDGConfigHome {
      setenv("XDG_CONFIG_HOME", previousXDGConfigHome, 1)
    } else {
      unsetenv("XDG_CONFIG_HOME")
    }
  }

  let settingsManager = SettingsManager(fileManager: .default)
  try settingsManager.setHomeDirectory(path: homeDir.path)
  let home = Home(settingsManager: settingsManager, fileManager: .default)
  try home.addLocation(name: "other", path: otherDir.path)
  let controller = LumeController(home: home, vmFactory: LocationsTestVMFactory())

  // The source lives only in the non-default location; the destination's
  // name is also taken there, by a VM the clone must not touch.
  try makeVM(try home.getVMDirectory("seed", storage: "other"), fill: 0x5E, mac: "02:00:00:00:00:05")
  let otherCopy = try home.getVMDirectory("copy", storage: "other")
  try makeVM(otherCopy, fill: 0x0C, mac: "02:00:00:00:00:0c")
  let otherCopyConfig = try otherCopy.loadConfig()

  try controller.clone(name: "seed", newName: "copy")

  let clone = try home.getVMDirectory("copy")
  #expect(try Data(contentsOf: clone.diskPath.url) == Data(repeating: 0x5E, count: 1024))
  #expect(try clone.loadConfig().macAddress != "02:00:00:00:00:05")
  let untouched = try otherCopy.loadConfig()
  #expect(untouched.macAddress == otherCopyConfig.macAddress)
  #expect(untouched.machineIdentifier == otherCopyConfig.machineIdentifier)
}

@MainActor
@Test("Rename with a storage location renames only that location's VM")
func renameInOneLocation() throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let configDir = base.appendingPathComponent("config")
  let homeDir = base.appendingPathComponent("home")
  let otherDir = base.appendingPathComponent("other")
  for dir in [configDir, homeDir, otherDir] {
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  }
  defer { try? fm.removeItem(at: base) }

  let previousXDGConfigHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
  setenv("XDG_CONFIG_HOME", configDir.path, 1)
  defer {
    if let previousXDGConfigHome {
      setenv("XDG_CONFIG_HOME", previousXDGConfigHome, 1)
    } else {
      unsetenv("XDG_CONFIG_HOME")
    }
  }

  let settingsManager = SettingsManager(fileManager: .default)
  try settingsManager.setHomeDirectory(path: homeDir.path)
  let home = Home(settingsManager: settingsManager, fileManager: .default)
  try home.addLocation(name: "other", path: otherDir.path)
  let controller = LumeController(home: home, vmFactory: LocationsTestVMFactory())

  try makeVM(try home.getVMDirectory("dev"), fill: 0x01, mac: "02:00:00:00:00:01")
  try makeVM(try home.getVMDirectory("dev", storage: "other"), fill: 0x02, mac: "02:00:00:00:00:02")

  try controller.renameVM(name: "dev", newName: "dev-other", storage: "other")

  #expect(try home.getVMDirectory("dev").initialized())
  #expect(!(try home.getVMDirectory("dev", storage: "other")).exists())
  let renamed = try home.getVMDirectory("dev-other", storage: "other")
  #expect(try Data(contentsOf: renamed.diskPath.url) == Data(repeating: 0x02, count: 1024))
}

@MainActor
@Test("Rename by case alone renames the VM's folder in place; another VM's name is refused")
func renameByCase() throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let configDir = base.appendingPathComponent("config")
  let homeDir = base.appendingPathComponent("home")
  for dir in [configDir, homeDir] {
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  }
  defer { try? fm.removeItem(at: base) }

  let previousXDGConfigHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
  setenv("XDG_CONFIG_HOME", configDir.path, 1)
  defer {
    if let previousXDGConfigHome {
      setenv("XDG_CONFIG_HOME", previousXDGConfigHome, 1)
    } else {
      unsetenv("XDG_CONFIG_HOME")
    }
  }

  let settingsManager = SettingsManager(fileManager: .default)
  try settingsManager.setHomeDirectory(path: homeDir.path)
  let home = Home(settingsManager: settingsManager, fileManager: .default)
  let controller = LumeController(home: home, vmFactory: LocationsTestVMFactory())

  try makeVM(try home.getVMDirectory("dev"), fill: 0x01, mac: "02:00:00:00:00:01")
  try makeVM(try home.getVMDirectory("work"), fill: 0x02, mac: "02:00:00:00:00:02")

  try controller.renameVM(name: "dev", newName: "Dev")
  let names = try fm.contentsOfDirectory(atPath: homeDir.path).filter { !$0.hasPrefix(".") }
  #expect(names.sorted() == ["Dev", "work"])
  #expect(try home.getVMDirectory("Dev").initialized())

  #expect(throws: (any Error).self) { try controller.renameVM(name: "Dev", newName: "work") }
  if fm.fileExists(atPath: homeDir.appendingPathComponent("WORK").path) {
    // a case-insensitive volume: "WORK" is work's folder
    #expect(throws: (any Error).self) { try controller.renameVM(name: "Dev", newName: "WORK") }
  }
  #expect(try Data(contentsOf: home.getVMDirectory("work").diskPath.url) == Data(repeating: 0x02, count: 1024))
}
