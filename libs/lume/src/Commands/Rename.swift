import ArgumentParser
import Foundation

struct Rename: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Rename a stopped virtual machine"
    )

    @Argument(help: "Name of the virtual machine to rename", completion: .custom(completeVMName))
    var name: String

    @Argument(help: "New name for the virtual machine")
    var newName: String

    @Option(name: .customLong("storage"), help: "VM storage location to use or direct path to VM location")
    var storage: String?

    init() {}

    @MainActor
    func run() async throws {
        try LumeController().renameVM(name: name, newName: newName, storage: storage)
        print("Renamed '\(name)' to '\(newName)'.")
    }
}
