import Foundation
import Testing

@testable import lume

@Test("Guest copy wait command succeeds only after the pasteboard changes")
func guestClipboardWaitCommandDetectsChange() throws {
    let command = ClipboardWatcher.guestClipboardWaitCommand(
        after: 41,
        attempts: 3,
        changeCountExpression: "42"
    )
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try process.run()
    process.waitUntilExit()

    #expect(process.terminationStatus == 0)
}

@Test("Guest copy wait command reports a distinct timeout")
func guestClipboardWaitCommandTimesOut() throws {
    let command = ClipboardWatcher.guestClipboardWaitCommand(
        after: 41,
        attempts: 1,
        changeCountExpression: "41"
    )
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    try process.run()
    process.waitUntilExit()

    #expect(process.terminationStatus == 75)
}

@Test("Command-V brings host content the guest does not have")
func hostClipboardNeedsPushForNewHostContent() {
    #expect(
        ClipboardWatcher.hostClipboardNeedsPush(
            hostPayload: .text("copied on the Mac"),
            lastGuestPayload: .text("copied in the guest")
        ))
    #expect(
        ClipboardWatcher.hostClipboardNeedsPush(
            hostPayload: .png(Data([1, 2, 3])),
            lastGuestPayload: nil
        ))
}

@Test("Command-V leaves the guest clipboard alone when the host has nothing new for it")
func hostClipboardNeedsNoPushForGuestContent() {
    // What was copied in the guest and came over: the guest pastes its own,
    // with every format the guest app gave it.
    #expect(
        !ClipboardWatcher.hostClipboardNeedsPush(
            hostPayload: .text("copied in the guest"),
            lastGuestPayload: .text("copied in the guest")
        ))
    #expect(
        !ClipboardWatcher.hostClipboardNeedsPush(
            hostPayload: .png(Data([1, 2, 3])),
            lastGuestPayload: .png(Data([1, 2, 3]))
        ))
    // Nothing the bridge carries, or too much of it.
    #expect(!ClipboardWatcher.hostClipboardNeedsPush(hostPayload: nil, lastGuestPayload: nil))
    #expect(
        !ClipboardWatcher.hostClipboardNeedsPush(
            hostPayload: .text(String(repeating: "x", count: 1_000_001)),
            lastGuestPayload: nil
        ))
}

@Test("The sync state starts with the bridge unreachable")
func clipboardSyncStateStartsUnreachable() {
    let state = ClipboardSyncState()
    #expect(!state.bridgeReachable)
    #expect(state.hostChangeCountInGuest == nil)
    state.bridgeReachable = true
    state.hostChangeCountInGuest = 7
    state.lastGuestPayload = .text("a")
    #expect(state.bridgeReachable)
    #expect(state.hostChangeCountInGuest == 7)
    #expect(state.lastGuestPayload == .text("a"))
}

@Test("the clipboard SSH password: the given one, else lume only for lume")
func guestSSHEffectivePassword() {
    #expect(GuestSSH.effectivePassword(user: "lume", password: nil) == "lume")
    #expect(GuestSSH.effectivePassword(user: "lume", password: "") == "lume")
    #expect(GuestSSH.effectivePassword(user: "ana", password: nil) == nil)
    #expect(GuestSSH.effectivePassword(user: "ana", password: "pw") == "pw")
    #expect(GuestSSH.effectivePassword(user: "lume", password: "pw") == "pw")
}
