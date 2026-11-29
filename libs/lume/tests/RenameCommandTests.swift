import ArgumentParser
import Foundation
import Testing

@testable import lume

@Test("rename parses the name, the new name and an optional storage location")
func renameParsing() throws {
    let plain = try Rename.parse(["dev", "work"])
    #expect(plain.name == "dev")
    #expect(plain.newName == "work")
    #expect(plain.storage == nil)

    let located = try Rename.parse(["dev", "dev-ssd", "--storage", "ssd"])
    #expect(located.name == "dev")
    #expect(located.newName == "dev-ssd")
    #expect(located.storage == "ssd")
}

@Test("rename needs both names")
func renameNeedsBothNames() {
    #expect(throws: (any Error).self) { try Rename.parse(["dev"]) }
    #expect(throws: (any Error).self) { try Rename.parse([]) }
}

@Test("rename is a registered command")
func renameRegistered() {
    #expect(CommandRegistry.allCommands.contains { $0 == Rename.self })
}
