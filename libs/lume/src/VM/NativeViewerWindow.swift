//
// Copyright © 2026 Turing Software, LLC. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// Changed for Lume: after UTM's Platform/macOS/Display/VMDisplayWindow.swift
// (https://github.com/utmapp/UTM, licenses/UTM-LICENSE.txt). The frame comes
// from another of AppKit's questions, the menu bar waits before it shows,
// and the decisions stand apart from AppKit.

import AppKit

/// Whether the viewer's window takes the strip of screen beside a camera
/// housing while it is full screen. Apart from AppKit, for tests.
struct NativeViewerStrip: Equatable {
    struct Screen: Equatable {
        var number: CGDirectDisplayID
        var frame: CGRect
        /// The height of the strip; 0 without a housing.
        var housing: CGFloat
    }

    /// The screen on which the window server did not leave the window over
    /// the strip. It lets none return to it, so it is not asked again there
    /// until full screen is entered anew, or the window was on another one.
    private(set) var refusedOn: CGDirectDisplayID?

    func takes(_ screen: Screen?) -> Bool {
        guard let screen else { return false }
        return screen.housing > 0 && screen.number != refusedOn
    }

    func covered(by frame: CGRect, on screen: Screen?) -> Bool {
        takes(screen) && frame == screen?.frame
    }

    /// The window holds still at `frame`: true when it has just turned out
    /// not to have the strip, that is, to be the screen less the strip. Any
    /// other frame is on its way (a display unplugged, this Mac waking).
    mutating func settled(at frame: CGRect, on screen: Screen?) -> Bool {
        guard let screen, screen.number == refusedOn || refusedOn == nil,
            frame != screen.frame
        else {
            refusedOn = nil
            return false
        }
        guard takes(screen), frame.minX == screen.frame.minX, frame.minY == screen.frame.minY,
            frame.width == screen.frame.width,
            abs(screen.frame.height - frame.height - screen.housing) <= 2
        else { return false }
        refusedOn = screen.number
        return true
    }

    mutating func reset() {
        refusedOn = nil
    }
}

/// When this Mac's menu bar shows over a window that has the strip. The
/// guest's own menu bar is at the same edge, so the pointer has to rest at
/// the very top for a moment, without a click there.
struct NativeViewerMenuBar: Equatable {
    /// The pointer rested at the edge: macOS may show the menu bar.
    private(set) var allowed = false
    /// macOS shows the menu bar, and the toolbar below it.
    private(set) var revealed = false
    private(set) var toolbarRevealed = false
    /// A click at the top was meant for the guest: not before the pointer
    /// has left the strip.
    private var clicked = false
    /// Where the pointer is at the edge, while it is waited for.
    private var restingAt: CGPoint?

    /// How far a resting hand moves the pointer.
    static let slack: CGFloat = 2

    enum Wait { case start, goOn, cancel }

    /// The menu bar is kept away, not just hidden until the pointer comes.
    var keptAway: Bool { !allowed && !revealed }

    /// The pointer moved. Whether to begin (anew), go on or end waiting for
    /// it to rest: sliding along the edge, to a menu of the guest, is none.
    mutating func pointerMoved(
        to point: CGPoint, atEdge: Bool, inStrip: Bool, pressed: Bool
    ) -> Wait {
        if !inStrip {
            clicked = false
            // it left without the menu bar having come
            if !revealed { allowed = false }
        }
        guard atEdge, !pressed, !clicked, keptAway else {
            restingAt = nil
            return .cancel
        }
        if let restingAt, abs(restingAt.x - point.x) <= Self.slack { return .goOn }
        restingAt = point
        return .start
    }

    mutating func pointerPressed(inStrip: Bool) {
        guard inStrip, !revealed else { return }
        clicked = true
        allowed = false
        restingAt = nil
    }

    /// The wait is over, with the pointer at `point`: it may have gone to a
    /// screen above, which nobody tells.
    mutating func pointerRested(at point: CGPoint, atEdge: Bool, pressed: Bool) {
        guard let restingAt else { return }
        self.restingAt = nil
        guard atEdge, !pressed, abs(restingAt.x - point.x) <= Self.slack else { return }
        allowed = true
    }

    /// Called for every step of the menu bar's slide.
    mutating func shows(menuBar: Bool, toolbar: Bool) {
        if revealed, !menuBar { allowed = false }
        revealed = menuBar
        toolbarRevealed = toolbar
    }
}

/// The viewer's window. Full screen on a screen with a camera housing it
/// covers the strip beside the housing, too.
///
/// Two things keep a full-screen window out of it: AppKit gives it the
/// screen less the height of the menu bar, and the window server draws the
/// menu bar of its Space, opaque and black, over the rest. The first is one
/// question AppKit asks everywhere (`reservesSpaceForMenuBarInFullScreen`;
/// on a screen without a housing the answer is no). For the second the menu
/// bar is made transparent while macOS does not show it, again and again:
/// the Dock and the window manager undo it for every Space at times, and
/// tell nobody. (Raising the window
/// above it would do, too, but also above Spotlight and notifications.) All
/// of this is private to macOS: it is looked up and
/// checked when it is needed, and without it the strip stays black.
final class NativeViewerWindow: NSWindow {
    /// The options of the window's Space: the menu bar and the toolbar come
    /// to the pointer.
    static let spaceOptions: NSApplication.PresentationOptions = [
        .fullScreen, .autoHideMenuBar, .autoHideToolbar,
    ]
    /// How long the pointer rests at the top edge before the menu bar comes.
    static let restTime: TimeInterval = 0.4
    /// How often the menu bar is made transparent again.
    static let watchInterval: TimeInterval = 1

    /// The height of a screen's strip (other in tests).
    var housing: (NSScreen) -> CGFloat = { $0.safeAreaInsets.top }

    private var strip = NativeViewerStrip()
    private var menuBar = NativeViewerMenuBar()
    /// From having entered full screen until leaving it: the style says so
    /// earlier and later than the Space.
    private var inSpace = false
    /// From being about to enter full screen until leaving it.
    private var keepsFrame = false
    /// The Space whose menu bar is hidden for the window.
    private var hiddenSpace: UInt64?
    private var optionsForced = false
    private var optionsObservation: NSKeyValueObservation?
    private var pointerMonitor: Any?
    private var rest: DispatchWorkItem?
    private var watch: Timer?
    /// The full-screen toolbar's window, while its views are hidden.
    private weak var hiddenToolbar: NSWindow?
    private var loggedState: String?

    /// The window has the strip now.
    var coversStrip: Bool { hiddenSpace != nil }

    /// In a word, for the log.
    var stripState: String {
        if coversStrip { return "covered" }
        guard let screen = stripScreen, screen.housing > 0 else { return "none" }
        if Self.menuBarAlwaysShown { return "left to the menu bar, always shown" }
        if !AppKitFullScreen.isHooked || WindowServerMenuBar.shared == nil {
            return "black: this macOS lacks what it takes"
        }
        guard strip.takes(screen) else { return "black: macOS moved the window out" }
        return strip.covered(by: frame, on: screen)
            ? "black: its Space is not known" : "not covered yet"
    }

    // MARK: Full screen

    /// Full screen is about to be entered, before AppKit asks for a frame.
    func willEnterFullScreen() {
        strip.reset()
        loggedState = nil
        keepsFrame = true
        _ = AppKitFullScreen.isHooked
    }

    func didEnterFullScreen() {
        inSpace = true
        keepsFrame = true
        observe(true)
        updateMenuBar()
    }

    /// The window leaves full screen, or is taken off the screen: macOS gets
    /// back what was changed.
    func leavesFullScreen() {
        inSpace = false
        keepsFrame = false
        observe(false)
        updateMenuBar()
    }

    /// The window has another frame or screen.
    func frameChanged() {
        updateMenuBar()
    }

    /// The window has held still for a moment.
    func settled() {
        if inSpace, AppKitFullScreen.isHooked, !Self.menuBarAlwaysShown {
            _ = strip.settled(at: frame, on: stripScreen)
        }
        updateMenuBar()
        guard inSpace, stripState != loggedState else { return }
        loggedState = stripState
        Logger.info(
            "The strip beside the camera housing",
            metadata: [
                "state": stripState, "windowFrame": "\(frame)",
                "screenFrame": "\(stripScreen?.frame ?? .zero)",
            ])
    }

    /// The answer to AppKit whether the window, in a Space on `space`,
    /// leaves room for the menu bar is no.
    fileprivate func takesStrip(on space: NSScreen?) -> Bool {
        takesStrip(on: space.flatMap(describe) ?? stripScreen)
    }

    private func takesStrip(on screen: NativeViewerStrip.Screen?) -> Bool {
        !Self.menuBarAlwaysShown && strip.takes(screen) && WindowServerMenuBar.shared != nil
            && AppKitFullScreen.isHooked
    }

    /// The screen the window's frame is on: `screen` still names the old one
    /// for a moment when the Space goes to another display.
    private var stripScreen: NativeViewerStrip.Screen? {
        let centre = CGPoint(x: frame.midX, y: frame.midY)
        return (NSScreen.screens.first { $0.frame.contains(centre) } ?? screen).flatMap(describe)
    }

    private func describe(_ screen: NSScreen) -> NativeViewerStrip.Screen? {
        screen.number.map { .init(number: $0, frame: screen.frame, housing: housing(screen)) }
    }

    /// "Automatically hide and show the menu bar" leaves full screen out.
    private static var menuBarAlwaysShown: Bool {
        UserDefaults.standard.bool(forKey: "AppleMenuBarVisibleInFullscreen")
    }

    /// The window server moves a window out of the strip that asks for the
    /// frame it has already (AppKit does, ordering it front).
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        guard keepsFrame, styleMask.contains(.fullScreen), frameRect == frame,
            takesStrip(on: stripScreen), strip.covered(by: frame, on: stripScreen)
        else {
            super.setFrame(frameRect, display: flag)
            return
        }
        if flag { display() }
    }

    // MARK: The menu bar

    /// Spaces, displays or windows changed, or this Mac woke.
    private func observe(_ on: Bool) {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
        ] {
            workspace.removeObserver(self, name: name, object: nil)
            if on { workspace.addObserver(self, selector: #selector(refresh), name: name, object: nil) }
        }
        let occlusion = NSWindow.didChangeOcclusionStateNotification
        NotificationCenter.default.removeObserver(self, name: occlusion, object: nil)
        if on {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowShowsOrHides), name: occlusion, object: nil)
        }
    }

    @objc private func refresh() {
        updateMenuBar()
    }

    /// (the full-screen toolbar is a window of its own, shown later)
    @objc private func windowShowsOrHides(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
            window === self || window.className == "NSToolbarFullScreenWindow"
        else { return }
        updateMenuBar()
    }

    /// Hides the menu bar while the window has the strip, and gives it back
    /// when it has not. Called again whenever something may have changed.
    private func updateMenuBar() {
        let covered = inSpace && takesStrip(on: stripScreen)
            && strip.covered(by: frame, on: stripScreen)
        watch(covered)
        guard covered else {
            releaseMenuBar()
            return
        }
        // (not known for a moment, it is still the same)
        guard let space = WindowServerMenuBar.shared?.fullScreenSpace(of: self) else { return }
        guard hiddenSpace != space else {
            apply()
            return
        }
        releaseMenuBar()
        hiddenSpace = space
        // AppKit sets the Space's options again when Spaces or menus change
        optionsObservation = NSApplication.shared.observe(\.currentSystemPresentationOptions) {
            [weak self] _, _ in
            DispatchQueue.main.async { self?.updateMenuBar() }
        }
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ]) { [weak self] event in
            self?.pointerEvent(event.type)
            return event
        }
        apply()
    }

    private func releaseMenuBar() {
        guard let space = hiddenSpace else { return }
        optionsObservation = nil
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
        pointerMonitor = nil
        rest?.cancel()
        rest = nil
        hideToolbar(false)
        WindowServerMenuBar.shared?.setAlpha(1, inSpace: space)
        if optionsForced, isOnActiveScreen {
            NSApplication.shared.presentationOptions = Self.spaceOptions
        }
        optionsForced = false
        menuBar = NativeViewerMenuBar()
        hiddenSpace = nil
    }

    private func watch(_ on: Bool) {
        guard on != (watch != nil) else { return }
        watch?.invalidate()
        watch = nil
        guard on else { return }
        let timer = Timer(timeInterval: Self.watchInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMenuBar() }
        }
        timer.tolerance = Self.watchInterval / 2
        RunLoop.main.add(timer, forMode: .common)
        watch = timer
    }

    private func apply() {
        guard let hiddenSpace else { return }
        WindowServerMenuBar.shared?.setAlpha(menuBar.revealed ? 1 : 0, inSpace: hiddenSpace)
        hideToolbar(!menuBar.toolbarRevealed)
        applyOptions()
    }

    /// macOS shows the menu bar as soon as the pointer is anywhere in the
    /// strip, unless the options of the app keep it away (and the Dock with
    /// it: macOS allows the one only with the other). Only for the key
    /// window: a sheet has the menu bar as usual.
    private func applyOptions() {
        guard hiddenSpace != nil, isOnActiveScreen else { return }
        let options: NSApplication.PresentationOptions
        if menuBar.keptAway, isKeyWindow {
            options = [.fullScreen, .hideMenuBar, .hideDock]
            optionsForced = true
        } else if optionsForced {
            options = Self.spaceOptions
            optionsForced = false
        } else {
            return
        }
        // (AppKit keeps the toolbar's from before while full screen)
        let toolbar = NSApplication.PresentationOptions.autoHideToolbar
        if NSApplication.shared.presentationOptions.subtracting(toolbar)
            != options.subtracting(toolbar) {
            NSApplication.shared.presentationOptions = options
        }
    }

    /// AppKit gives the options an app sets to the full-screen Space on the
    /// active screen; without one there, to the whole app, wherever its
    /// windows are and after full screen, too. So they are set only while
    /// that is the window's (AppKit sets the Space's own whenever the app
    /// becomes active).
    private var isOnActiveScreen: Bool {
        guard let active = NSScreen.main?.number else { return false }
        return active == stripScreen?.number
    }

    override func becomeKey() {
        super.becomeKey()
        updateMenuBar()
    }

    override func resignKey() {
        super.resignKey()
        applyOptions()
    }

    private func pointerEvent(_ type: NSEvent.EventType) {
        guard hiddenSpace != nil, isKeyWindow else { return }
        let (pointer, inStrip, atEdge) = pointerNow()
        let before = menuBar
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            menuBar.pointerPressed(inStrip: inStrip)
            rest?.cancel()
            rest = nil
        default:
            switch menuBar.pointerMoved(
                to: pointer, atEdge: atEdge, inStrip: inStrip,
                pressed: NSEvent.pressedMouseButtons != 0)
            {
            case .start:
                rest?.cancel()
                waitForRest()
            case .goOn:
                if rest == nil { waitForRest() }
            case .cancel:
                rest?.cancel()
                rest = nil
            }
        }
        if menuBar != before { apply() }
    }

    private func pointerNow() -> (point: CGPoint, inStrip: Bool, atEdge: Bool) {
        let point = NSEvent.mouseLocation
        guard let screen = stripScreen,
            point.x >= screen.frame.minX, point.x < screen.frame.maxX,
            point.y >= screen.frame.maxY - screen.housing, point.y <= screen.frame.maxY
        else { return (point, false, false) }
        // a display above does not stop the pointer at the edge
        let open = NSScreen.screens.contains {
            abs($0.frame.minY - screen.frame.maxY) <= 1 && point.x >= $0.frame.minX
                && point.x < $0.frame.maxX
        }
        return (point, true, point.y >= screen.frame.maxY - (open ? 4 : 1))
    }

    private func waitForRest() {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.hiddenSpace != nil else { return }
                self.rest = nil
                let (pointer, _, atEdge) = self.pointerNow()
                self.menuBar.pointerRested(
                    at: pointer, atEdge: atEdge && self.isKeyWindow,
                    pressed: NSEvent.pressedMouseButtons != 0)
                self.apply()
            }
        }
        rest = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restTime, execute: work)
    }

    fileprivate func reveals(menuBar bar: Bool, toolbar: Bool) {
        guard hiddenSpace != nil else { return }
        let before = menuBar
        menuBar.shows(menuBar: bar, toolbar: toolbar)
        if menuBar != before { apply() }
    }

    // MARK: The toolbar

    /// AppKit parks the hidden toolbar behind the menu bar, over the
    /// content here. (It sets the window's alpha at every step of the slide,
    /// so its views are hidden.)
    private func hideToolbar(_ hidden: Bool) {
        var toolbar: NSWindow?
        if hidden, let space = hiddenSpace, let server = WindowServerMenuBar.shared {
            toolbar = NSApplication.shared.windows.first {
                $0 !== self && $0.className == "NSToolbarFullScreenWindow"
                    && server.space(of: $0) == space
            }
            // (taken off the screen, it is in no Space)
            if toolbar == nil { return }
        }
        guard toolbar !== hiddenToolbar else { return }
        for (window, hides) in [(hiddenToolbar, false), (toolbar, true)] {
            guard let window, let content = window.contentView else { continue }
            (content.superview ?? content).isHidden = hides
            window.ignoresMouseEvents = hides
        }
        hiddenToolbar = toolbar
    }
}

/// What the viewer's window changes in AppKit's full screen, for itself
/// only: looked up by name, with the signatures expected, all or nothing.
@MainActor
enum AppKitFullScreen {
    private typealias Question = @convention(c) (NSObject, Selector) -> Bool
    private typealias QuestionBlock = @convention(block) (NSObject) -> Bool
    private typealias Reveal = @convention(c) (NSObject, Selector) -> Double
    private typealias SetReveal = @convention(c) (NSObject, Selector, Double) -> Void
    private typealias SetRevealBlock = @convention(block) (NSObject, Double) -> Void

    /// Done once, when it is first asked for.
    static let isHooked: Bool = {
        let content = "_NSFullScreenContentController"
        let companion = "_NSFullScreenMenuBarCompanionController"
        guard
            let reserves = method(content, "reservesSpaceForMenuBarInFullScreen", "B16@0:8"),
            method(content, "window", "@16@0:8") != nil,
            method(content, "space", "@16@0:8") != nil,
            method("_NSFullScreenSpace", "screen", "@16@0:8") != nil,
            method(companion, "contentController", "@16@0:8") != nil,
            let menuBar = method(companion, "menuBarReveal", "d16@0:8"),
            let toolbar = method(companion, "toolbarWindowReveal", "d16@0:8"),
            let setMenuBar = method(companion, "setMenuBarReveal:", "v24@0:8d16"),
            let setToolbar = method(companion, "setToolbarWindowReveal:", "v24@0:8d16")
        else { return false }

        // asked for the frame of a full-screen window, wherever AppKit needs it
        let reservesSelector = method_getName(reserves)
        let reservesByDefault = unsafeBitCast(method_getImplementation(reserves), to: Question.self)
        let answer: QuestionBlock = { controller in
            guard reservesByDefault(controller, reservesSelector) else { return false }
            guard Thread.isMainThread else { return true }
            nonisolated(unsafe) let controller = controller
            return MainActor.assumeIsolated {
                guard let viewer = viewer(of: controller) else { return true }
                // (the window's own is out of date while the Space moves)
                let space = object(controller, "space").flatMap { object($0, "screen") }
                return !viewer.takesStrip(on: space as? NSScreen)
            }
        }
        method_setImplementation(reserves, imp_implementationWithBlock(answer))

        // told of every step in which the menu bar or the toolbar slides
        let menuBarSelector = method_getName(menuBar)
        let menuBarReveal = unsafeBitCast(method_getImplementation(menuBar), to: Reveal.self)
        let toolbarSelector = method_getName(toolbar)
        let toolbarReveal = unsafeBitCast(method_getImplementation(toolbar), to: Reveal.self)
        for setter in [setMenuBar, setToolbar] {
            let selector = method_getName(setter)
            let set = unsafeBitCast(method_getImplementation(setter), to: SetReveal.self)
            let observed: SetRevealBlock = { companion, reveal in
                set(companion, selector, reveal)
                guard Thread.isMainThread else { return }
                let bar = menuBarReveal(companion, menuBarSelector) > 0
                let tools = toolbarReveal(companion, toolbarSelector) > 0
                nonisolated(unsafe) let companion = companion
                MainActor.assumeIsolated {
                    guard let controller = object(companion, "contentController") else { return }
                    viewer(of: controller)?.reveals(menuBar: bar, toolbar: tools)
                }
            }
            method_setImplementation(setter, imp_implementationWithBlock(observed))
        }
        return true
    }()

    private static func viewer(of controller: NSObject) -> NativeViewerWindow? {
        object(controller, "window") as? NativeViewerWindow
    }

    private static func object(_ receiver: NSObject, _ getter: String) -> NSObject? {
        receiver.perform(NSSelectorFromString(getter))?.takeUnretainedValue() as? NSObject
    }

    private static func method(_ className: String, _ name: String, _ types: String) -> Method? {
        guard let found = NSClassFromString(className).flatMap({
            class_getInstanceMethod($0, NSSelectorFromString(name))
        }), let encoding = method_getTypeEncoding(found), String(cString: encoding) == types
        else {
            Logger.info(
                "AppKit lacks a method: the strip beside a camera housing stays black",
                metadata: ["method": "-[\(className) \(name)]"])
            return nil
        }
        return found
    }
}

/// The window server's functions for the menu bar of a full-screen Space.
@MainActor
struct WindowServerMenuBar {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SpacesForWindows = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias SpaceType = @convention(c) (Int32, UInt64) -> Int32
    private typealias CreateTransaction = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
    private typealias SetAlpha = @convention(c) (CFTypeRef, UInt64, Float) -> Void
    private typealias Commit = @convention(c) (CFTypeRef, Int32) -> Int32

    private let connection: MainConnection
    private let spacesForWindows: SpacesForWindows
    private let spaceType: SpaceType
    private let createTransaction: CreateTransaction
    private let setAlpha: SetAlpha
    private let commit: Commit

    /// nil when this macOS lacks one of them.
    static let shared: WindowServerMenuBar? = {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        guard let library = dlopen(path, RTLD_LAZY) else { return nil }
        func function<T>(_ name: String, _ type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }
        guard let connection = function("SLSMainConnectionID", MainConnection.self),
            let spacesForWindows = function("SLSCopySpacesForWindows", SpacesForWindows.self),
            let spaceType = function("SLSSpaceGetType", SpaceType.self),
            let createTransaction = function("SLSTransactionCreate", CreateTransaction.self),
            let setAlpha = function("SLSTransactionSetMenuBarSystemOverrideAlpha", SetAlpha.self),
            let commit = function("SLSTransactionCommit", Commit.self)
        else {
            Logger.info("The window server lacks a function: the strip beside a camera housing stays black")
            return nil
        }
        return WindowServerMenuBar(
            connection: connection, spacesForWindows: spacesForWindows, spaceType: spaceType,
            createTransaction: createTransaction, setAlpha: setAlpha, commit: commit)
    }()

    /// The Space the window is in, when it is in one alone.
    func space(of window: NSWindow) -> UInt64? {
        let everySpace: Int32 = 7
        let windows = [NSNumber(value: window.windowNumber)] as CFArray
        guard let spaces = spacesForWindows(connection(), everySpace, windows)?.takeRetainedValue()
            as? [NSNumber], spaces.count == 1
        else { return nil }
        return spaces[0].uint64Value
    }

    /// The same, when it is one of a full-screen window.
    func fullScreenSpace(of window: NSWindow) -> UInt64? {
        let fullScreen: Int32 = 4
        guard let space = space(of: window), spaceType(connection(), space) == fullScreen else {
            return nil
        }
        return space
    }

    /// It lasts as long as the Space.
    func setAlpha(_ alpha: Float, inSpace space: UInt64) {
        guard let transaction = createTransaction(connection())?.takeRetainedValue() else { return }
        setAlpha(transaction, space, alpha)
        _ = commit(transaction, 1)
    }
}
