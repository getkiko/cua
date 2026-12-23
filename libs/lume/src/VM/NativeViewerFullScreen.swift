import AppKit

/// The full-screen side of the native viewer's window, apart from AppKit so
/// that it can be tested. Full screen is macOS's own: the window gets a Space
/// of its own on its screen, beside that screen's desktops.
///
/// macOS is told to toggle, and says later what came of it. It refuses, or
/// does nothing, while it is busy (Spaces that slide, another window's
/// animation), so `set` toggles again until the window is as asked. Nothing
/// toggles while a toggle is under way: the second would undo the first.
@MainActor
final class NativeViewerFullScreen {
    enum Transition: Equatable {
        case entering
        case exiting
    }

    private(set) var transition: Transition?
    /// The viewer was closed and its window leaves full screen first: ordered
    /// out at once, it would leave its Space behind, empty.
    private(set) var closing = false
    /// The window leaves one screen to be full screen on another: the
    /// guest's display keeps its size in between.
    private(set) var moving = false

    /// When macOS was told to toggle, until it says that it begins.
    private var toggled: Date?
    /// macOS said that it did not do what it was told last.
    private var refused = false
    private let ignoredAfter: TimeInterval
    private let retryAfter: TimeInterval
    private let grace: TimeInterval
    /// How long a transition towards what is asked for may go on after the
    /// deadline: a window that arrives is no failure.
    nonisolated static let grace: TimeInterval = 3
    private let windowIsFullScreen: () -> Bool
    private let toggle: () -> Void

    /// A toggle nothing came of within `ignoredAfter` was ignored (one macOS
    /// takes begins at once); after that, or a refusal, the next one comes
    /// `retryAfter` later.
    init(
        ignoredAfter: TimeInterval = 0.5, retryAfter: TimeInterval = 0.5,
        grace: TimeInterval = NativeViewerFullScreen.grace,
        isFullScreen: @escaping () -> Bool, toggle: @escaping () -> Void
    ) {
        self.ignoredAfter = ignoredAfter
        self.retryAfter = retryAfter
        self.grace = grace
        windowIsFullScreen = isFullScreen
        self.toggle = toggle
    }

    var isFullScreen: Bool { windowIsFullScreen() }

    /// A toggle is under way.
    var busy: Bool {
        transition != nil || toggled.map { Date().timeIntervalSince($0) < ignoredAfter } ?? false
    }

    // What the window's delegate hears.

    func willEnter() {
        transition = .entering
        toggled = nil
    }

    func willExit() {
        transition = .exiting
        toggled = nil
    }

    func ended(refused: Bool = false) {
        transition = nil
        toggled = nil
        self.refused = refused
    }

    /// Waits for a toggle under way. Throws when `wanted` does, and when
    /// `deadline` passes: a transition no word came of is then taken as over,
    /// so that it does not stand in the way of the next request.
    func settle(until deadline: Date, while wanted: @MainActor () throws -> Void) async throws {
        while true {
            try wanted()
            guard busy else { return }
            guard Date() < deadline, !Task.isCancelled else {
                transition = nil
                toggled = nil
                throw VMDisplayPresenterError.fullScreenTimedOut
            }
            await Self.pause(0.02)
        }
    }

    /// Makes the window full screen, or a window again, and returns once it
    /// is: at once when it is already. `wanted` throws when that is no longer
    /// asked for, which ends it. Throws, too, when `deadline` passes, as
    /// `settle`; only a transition that runs towards it then is let finish
    /// (`grace`).
    func set(
        _ fullScreen: Bool, until deadline: Date, while wanted: @MainActor () throws -> Void
    ) async throws {
        refused = false
        var wasRefused = false
        var first = true
        while true {
            try wanted()
            if !busy, isFullScreen == fullScreen { return }
            let arriving = transition == (fullScreen ? .entering : .exiting)
            let limit = arriving ? deadline.addingTimeInterval(grace) : deadline
            if Date() >= limit || Task.isCancelled {
                transition = nil
                toggled = nil
                guard wasRefused || refused else { throw VMDisplayPresenterError.fullScreenTimedOut }
                throw fullScreen
                    ? VMDisplayPresenterError.fullScreenFailed
                    : VMDisplayPresenterError.exitFullScreenFailed
            }
            if busy {
                await Self.pause(0.02)
                continue
            }
            wasRefused = wasRefused || refused
            if !first {
                // (macOS may say that it is done before the window says so)
                let next = min(deadline, Date().addingTimeInterval(retryAfter))
                while Date() < next, !busy, isFullScreen != fullScreen, !Task.isCancelled {
                    await Self.pause(0.02)
                }
                try wanted()
                guard !busy, isFullScreen != fullScreen, Date() < deadline else { continue }
            }
            first = false
            refused = false
            toggled = Date()
            toggle()
        }
    }

    /// The viewer is to be closed: true when its window can be ordered out
    /// now, else once it has left full screen (`closed`).
    func close() -> Bool {
        closing = busy || isFullScreen
        return !closing
    }

    /// The window was ordered out.
    func closed() {
        closing = false
    }

    /// The viewer is shown again: a close that waits is called off.
    func reopen() {
        closing = false
    }

    func beginMove() {
        moving = true
    }

    func endMove() {
        moving = false
    }

    /// The window is gone.
    func reset() {
        transition = nil
        toggled = nil
        refused = false
        closing = false
        moving = false
    }

    private static func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Whether the system's shortcuts (Command-Tab, Command-Space, Control-Up, …)
/// typed into the viewer go to the guest. In a window they stay with this Mac
/// until the owner says otherwise; full screen the guest's desktop is the one
/// in use, so they go to the guest, until said otherwise for that stay.
/// (Virtualization lets go of them by itself whenever the viewer has not the
/// keyboard: another desktop, a click on another display, a sheet.)
struct NativeViewerKeys: Equatable {
    private var window = false
    /// What holds for this stay in full screen; nil outside.
    private var stay: Bool?

    var captured: Bool { stay ?? window }

    /// Turns it round where the viewer is now.
    mutating func toggle() {
        if let stay { self.stay = !stay } else { window.toggle() }
    }

    /// The window becomes full screen, or is a window again.
    mutating func fullScreen(_ on: Bool) {
        stay = on ? stay ?? true : nil
    }

    /// The viewer was closed.
    mutating func closed() {
        self = .init()
    }
}

/// Where the viewer's window goes on a screen.
enum NativeViewerPlacement {
    /// A window of `size` centred in `visible` (the screen without the menu
    /// bar and the Dock), made to fit it: its content in its own
    /// proportions, below the title bar and toolbar of height `bar`, which
    /// stays as it is.
    static func centred(_ size: CGSize, bar: CGFloat, in visible: CGRect) -> CGRect {
        let content = size.height - bar
        guard visible.width > 0, visible.height > bar, size.width > 0, content > 0 else {
            return CGRect(origin: visible.origin, size: size)
        }
        let scale = min(1, visible.width / size.width, (visible.height - bar) / content)
        let width = size.width * scale
        let height = content * scale + bar
        return CGRect(
            x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height)
    }

    /// The frame of a window that left full screen on a screen of frame
    /// `screen`: the one it had `before`, unless that is mostly on another
    /// screen (its Space was moved here, or its screen is gone) or larger
    /// than this one: then it is centred.
    static func afterFullScreen(
        _ before: CGRect, bar: CGFloat, screen: CGRect, visible: CGRect
    ) -> CGRect {
        let here = screen.contains(CGPoint(x: before.midX, y: before.midY))
        let fits = before.width <= screen.width && before.height <= screen.height
        return here && fits ? before : centred(before.size, bar: bar, in: visible)
    }
}
