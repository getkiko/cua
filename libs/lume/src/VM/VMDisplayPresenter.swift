import AppKit
import Foundation
import Virtualization

struct VMDisplayContext {
    let virtualMachine: VZVirtualMachine?
    /// Nil when the run started with `--vnc disabled`, which has no listener.
    let vncURL: String?
    let resolution: VMDisplayResolution
    let vmName: String
    let copyFromGuest: (@MainActor () async throws -> Void)?
    let pasteIntoGuest: (@MainActor () async throws -> Void)?
    /// Whether Command-V has to carry this Mac's clipboard to the guest
    /// first (`ClipboardWatcher.hostClipboardNeedsPush()`); without it, or
    /// when it says no, the guest gets Command-V as typed.
    let hostClipboardNeedsPush: (@MainActor () -> Bool)?
    let addSharedFolder: (@MainActor (URL, Bool) async throws -> Void)?
    let copyFilesToGuestDesktop: (@MainActor ([URL]) async throws -> Void)?
    /// Changes the guest's display and knows the size it has now, which
    /// `resolution` (the configured one) does not follow.
    let guestDisplay: GuestDisplayController?

    init(
        virtualMachine: VZVirtualMachine?,
        vncURL: String?,
        resolution: VMDisplayResolution,
        vmName: String = "Lume VM",
        copyFromGuest: (@MainActor () async throws -> Void)? = nil,
        pasteIntoGuest: (@MainActor () async throws -> Void)? = nil,
        hostClipboardNeedsPush: (@MainActor () -> Bool)? = nil,
        addSharedFolder: (@MainActor (URL, Bool) async throws -> Void)? = nil,
        copyFilesToGuestDesktop: (@MainActor ([URL]) async throws -> Void)? = nil,
        guestDisplay: GuestDisplayController? = nil
    ) {
        self.virtualMachine = virtualMachine
        self.vncURL = vncURL
        self.resolution = resolution
        self.vmName = vmName
        self.copyFromGuest = copyFromGuest
        self.pasteIntoGuest = pasteIntoGuest
        self.hostClipboardNeedsPush = hostClipboardNeedsPush
        self.addSharedFolder = addSharedFolder
        self.copyFilesToGuestDesktop = copyFilesToGuestDesktop
        self.guestDisplay = guestDisplay
    }
}

/// Presents a local view of a VM without owning its lifecycle or remote display service.
@MainActor
protocol VMDisplayPresenter: AnyObject {
    func show(context: VMDisplayContext) async throws
    func virtualMachineDidStart()
    func hide()
}

extension VMDisplayPresenter {
    func virtualMachineDidStart() {}
}

@MainActor
final class NoDisplayPresenter: VMDisplayPresenter {
    func show(context: VMDisplayContext) async throws {}
    func hide() {}
}

@MainActor
final class VNCClientPresenter: VMDisplayPresenter {
    private let vncService: VNCService

    init(vncService: VNCService) {
        self.vncService = vncService
    }

    func show(context: VMDisplayContext) async throws {
        guard let vncURL = context.vncURL else {
            throw VMError.vncNotConfigured
        }
        try await vncService.openClient(url: vncURL)
    }

    func hide() {}
}

enum VMDisplayPresenterError: LocalizedError {
    case virtualMachineUnavailable
    case applicationSetupFailed
    case windowNotShown
    case closedBeforeFullScreen

    var errorDescription: String? {
        switch self {
        case .virtualMachineUnavailable:
            return "The native display requires a Virtualization.framework virtual machine."
        case .applicationSetupFailed:
            return "Failed to initialize the native display application."
        case .windowNotShown:
            return "The native display window did not come to the front."
        case .closedBeforeFullScreen:
            return "The native display window was closed before it covered the screen."
        }
    }
}

/// What the viewer's window was before it covered the whole screen, to be
/// given back when it leaves.
struct NativeViewerSavedWindow: Equatable {
    var styleMask: NSWindow.StyleMask
    var frame: CGRect
    var toolbarVisible: Bool
    var hasShadow: Bool
}

/// The viewer's "full screen", apart from AppKit so it can be tested: the
/// window covers the whole screen it is on, the strips beside the camera
/// housing included, borderless, with the menu bar and the Dock hidden
/// until the pointer reaches them. macOS's own full screen (a Space of its
/// own) keeps a window below the notch, so the viewer does not use it.
struct NativeViewerWholeScreen: Equatable {
    /// What to give back; nil while the window does not cover the screen.
    private(set) var saved: NativeViewerSavedWindow?

    var isActive: Bool { saved != nil }

    /// What a change of screens does to a window that covers one.
    enum Refit: Equatable {
        /// Nothing: not covering, or already the whole screen.
        case none
        /// Cover this frame: the screen changed size or the window moved.
        case cover(CGRect)
        /// Leave: there is no screen to cover.
        case leave
    }

    /// Enters with what the window is now; false when it covers the
    /// screen already (what was saved first is kept).
    mutating func enter(saving window: NativeViewerSavedWindow) -> Bool {
        guard saved == nil else { return false }
        saved = window
        return true
    }

    /// Leaves: what to give back, nil when it did not cover the screen.
    mutating func leave() -> NativeViewerSavedWindow? {
        defer { saved = nil }
        return saved
    }

    /// The frame a window that leaves gets: the saved one, unless it is on
    /// no screen any more (`screens`) or larger than the visible part of
    /// the screen it is on now (`visible`): then it is made to fit there,
    /// in its proportions, centred.
    static func restoredFrame(_ frame: CGRect, screens: [CGRect], visible: CGRect?) -> CGRect {
        guard let visible, visible.width > 0, visible.height > 0,
            frame.width > 0, frame.height > 0
        else { return frame }
        let onScreen = screens.contains { $0.intersects(frame) }
        if onScreen, frame.width <= visible.width, frame.height <= visible.height {
            return frame
        }
        let scale = min(1, visible.width / frame.width, visible.height / frame.height)
        let width = frame.width * scale
        let height = frame.height * scale
        return CGRect(
            x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height)
    }

    func refit(screenFrame: CGRect?, windowFrame: CGRect) -> Refit {
        guard isActive else { return .none }
        guard let screenFrame, screenFrame.width > 0, screenFrame.height > 0 else { return .leave }
        return screenFrame == windowFrame ? .none : .cover(screenFrame)
    }
}

/// Whether the native viewer's machine view is to be rebuilt after the
/// window's backing scale changed, apart from AppKit so it can be tested.
///
/// `VZVirtualMachineView` keeps the mapping from the guest's framebuffer to
/// its own points that it had when the virtual machine was attached: moved
/// to a screen of another scale (a Retina display and an external one), it
/// goes on showing part of the guest display, enlarged. A view attached
/// afresh on the new screen maps it right.
struct NativeViewerScaleCheck: Equatable {
    enum Decision: Equatable {
        /// Nothing to do: the scale is the one the view was attached at, or
        /// no view is attached (a reopen makes a fresh one).
        case none
        /// Rebuild the view now.
        case rebuildNow
        /// Not now: the window is in the Dock. Taking it out runs the check.
        case waitForEvent
        /// Not now: a mouse button is down (a drag across screens); check
        /// again a moment later.
        case retrySoon
    }

    /// The backing scale the current view was attached at; nil before it was.
    var attachedScale: Double?
    var currentScale: Double
    var viewAttached: Bool
    /// The guest's display changed its size since the view was attached: its
    /// mapping is of the old one, as after a change of scale.
    var guestChanged = false
    var miniaturized = false
    var mouseDown = false

    var decision: Decision {
        guard viewAttached, let attachedScale, guestChanged || attachedScale != currentScale else {
            return .none
        }
        if miniaturized { return .waitForEvent }
        if mouseDown { return .retrySoon }
        return .rebuildNow
    }
}

@MainActor
enum NativeFileDrop {
    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: options
        ) as? [NSURL]
        return (objects ?? []).map { $0 as URL }.filter(\.isFileURL)
    }
}

/// Where the guest's picture goes in the viewer: as large as fits, centred,
/// in the guest display's proportions, with black around it (full screen on
/// a screen of other proportions, or below a notch).
enum NativeDisplayLayout {
    /// The largest rect of `content`'s proportions centred in `bounds`,
    /// its edges on device pixels of `scale`. Sizes that are zero, negative
    /// or not finite give `bounds` itself.
    static func aspectFit(_ content: CGSize, in bounds: CGRect, scale: CGFloat = 1) -> CGRect {
        let values = [
            content.width, content.height, bounds.origin.x, bounds.origin.y,
            bounds.width, bounds.height, scale,
        ]
        guard values.allSatisfy(\.isFinite), content.width > 0, content.height > 0,
            bounds.width > 0, bounds.height > 0, scale > 0
        else { return bounds }
        let factor = min(bounds.width / content.width, bounds.height / content.height)
        let width = content.width * factor
        let height = content.height * factor
        let x = bounds.midX - width / 2
        let y = bounds.midY - height / 2
        // (nearly) the whole area, as in a window kept in the guest's
        // proportions: all of it, no hairline of black at an edge
        if bounds.width - width <= 1, bounds.height - height <= 1 { return bounds }
        func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = pixel(x), minY = pixel(y)
        return CGRect(x: minX, y: minY, width: pixel(x + width) - minX, height: pixel(y + height) - minY)
    }
}

/// The viewer window's content: black, with the machine view laid out at
/// the aspect-fit rect of the guest display (`NativeDisplayLayout`) and the
/// overlay above. Files dropped on the black bars go where files dropped on
/// the picture go.
@MainActor
private final class NativeDisplayContainerView: NSView {
    /// The guest display's size in pixels.
    var contentSize = CGSize(width: 1024, height: 768) {
        didSet { needsLayout = true }
    }
    /// The machine view it lays out (one at a time; a rebuild swaps it).
    weak var machineView: NativeVirtualMachineView? {
        didSet { needsLayout = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        registerForDraggedTypes([.fileURL])
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let machineView else { return }
        let fit = NativeDisplayLayout.aspectFit(
            contentSize, in: bounds, scale: window?.backingScaleFactor ?? 1)
        machineView.frame = backingAlignedRect(fit, options: .alignAllEdgesNearest)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        machineView?.draggingEntered(sender) ?? []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        machineView?.draggingUpdated(sender) ?? []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        machineView?.performDragOperation(sender) ?? false
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        machineView?.draggingExited(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        machineView?.concludeDragOperation(sender)
    }
}

@MainActor
private final class NativeVirtualMachineView: VZVirtualMachineView {
    /// Command-V was pressed; true when it was taken care of, and the guest
    /// must not get the key itself.
    var onPasteShortcut: (() -> Bool)?
    var onFileDragEntered: (() -> Void)?
    var canAcceptFileDrop: (() -> Bool)?
    var onFileDrop: (([URL]) -> Bool)?
    private var cachedDragSequenceNumber: Int?
    private var cachedDragURLs: [URL] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    /// Command-C, Command-X, Command-A and every other shortcut go to the
    /// guest as typed: copying there must leave the guest clipboard as the
    /// guest app made it. Only a plain Command-V may stop here, to bring
    /// over what was copied on this Mac first (`onPasteShortcut`); Shift-,
    /// Option- and Control-Command-V are the guest's.
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 9, modifiers == .command, !event.isARepeat,
            onPasteShortcut?() == true
        {
            return
        }
        super.keyDown(with: event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard onFileDrop != nil, canAcceptFileDrop?() != false,
            !fileURLs(from: sender).isEmpty
        else {
            return []
        }
        onFileDragEntered?()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard onFileDrop != nil, canAcceptFileDrop?() != false,
            !fileURLs(from: sender).isEmpty
        else {
            return []
        }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(from: sender)
        defer { resetCachedDrag() }
        guard !urls.isEmpty, let onFileDrop else { return false }
        return onFileDrop(urls)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        resetCachedDrag()
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        resetCachedDrag()
    }

    private func fileURLs(from sender: NSDraggingInfo) -> [URL] {
        let sequenceNumber = sender.draggingSequenceNumber
        if cachedDragSequenceNumber == sequenceNumber {
            return cachedDragURLs
        }
        cachedDragSequenceNumber = sequenceNumber
        cachedDragURLs = NativeFileDrop.fileURLs(from: sender.draggingPasteboard)
        return cachedDragURLs
    }

    private func resetCachedDrag() {
        cachedDragSequenceNumber = nil
        cachedDragURLs = []
    }
}

private extension NSToolbarItem.Identifier {
    static let lumeCopy = NSToolbarItem.Identifier("ai.cua.lume.native.copy")
    static let lumePaste = NSToolbarItem.Identifier("ai.cua.lume.native.paste")
    static let lumeShareFolder = NSToolbarItem.Identifier("ai.cua.lume.native.share-folder")
    static let lumeCaptureKeys = NSToolbarItem.Identifier("ai.cua.lume.native.capture-keys")
}

/// The viewer's window. Borderless while it covers the whole screen, when
/// it must still take the keyboard, and its frame must not be pushed below
/// the menu bar or the camera housing.
@MainActor
private final class NativeViewerWindow: NSWindow {
    var coversScreen = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        coversScreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

/// An in-process AppKit window attached to the VZVirtualMachine owned by Lume.
/// Closing this window only detaches the view; it never stops the guest.
@MainActor
final class NativeVMDisplayPresenter: NSObject, VMDisplayPresenter, NSWindowDelegate,
    NSApplicationDelegate, NSToolbarDelegate, NSMenuItemValidation
{
    private var window: NSWindow?
    private var machineView: NativeVirtualMachineView?
    private weak var virtualMachine: VZVirtualMachine?
    private var overlayView: NSVisualEffectView?
    private var overlayLabel: NSTextField?
    private var overlayTask: Task<Void, Never>?
    /// The guest display's size now, in pixels.
    private var resolution = CGSize(width: 1024, height: 768)
    private var guestDisplay: GuestDisplayController?
    private var vmName = "Lume VM"
    private var copyFromGuestAction: (@MainActor () async throws -> Void)?
    private var pasteIntoGuestAction: (@MainActor () async throws -> Void)?
    private var hostClipboardNeedsPushAction: (@MainActor () -> Bool)?
    private var addSharedFolderAction: (@MainActor (URL, Bool) async throws -> Void)?
    private var copyFilesToGuestDesktopAction: (@MainActor ([URL]) async throws -> Void)?
    private var fileDropTask: Task<Void, Never>?
    private var fileDropInProgress = false
    private var clipboardActionTask: Task<Void, Never>?
    private var clipboardActionInProgress = false
    private var clipboardToolbarItems: [NSToolbarItem] = []
    private var captureSystemKeysItem: NSMenuItem?
    private var captureSystemKeysToolbarItem: NSToolbarItem?
    private var showWindowItem: NSMenuItem?
    private var ownsApplicationRunLoop = false
    private var wholeScreen = NativeViewerWholeScreen()
    /// Counts closes: a wait for the window to show ends when one comes.
    private var closeCount = 0
    private var observesScreenParameters = false

    /// How long showing the window full screen waits for it to come out of
    /// the Dock and forward: within the 15 s a control request is given, and
    /// below `SharedDirectoryControlService.stuckAfter`.
    static let fullScreenTimeout: TimeInterval = 10.5
    /// The window's backing scale when the current machine view was
    /// attached to the VM; nil before any was.
    private var attachedScale: Double?
    /// The guest's display changed its size since then.
    private var guestChangedSinceAttach = false
    /// The check of the scale, a moment after the last change.
    private var scaleCheck: DispatchWorkItem?
    /// A check that found the window in the Dock: taking it out runs it.
    private var scaleCheckPending = false
    /// How long after a change of the window's scale it is checked: a move
    /// across screens rebuilds the view once.
    static let scaleCheckDelay: TimeInterval = 0.3

    func show(context: VMDisplayContext) async throws {
        guard let virtualMachine = context.virtualMachine else {
            throw VMDisplayPresenterError.virtualMachineUnavailable
        }

        self.virtualMachine = virtualMachine
        guestDisplay = context.guestDisplay
        guestDisplay?.onChange = { [weak self] size in
            self?.guestDisplayChanged(to: CGSize(width: size.width, height: size.height))
        }
        resolution =
            context.guestDisplay.map { CGSize(width: $0.current.width, height: $0.current.height) }
            ?? CGSize(width: context.resolution.width, height: context.resolution.height)
        vmName = context.vmName
        copyFromGuestAction = context.copyFromGuest
        pasteIntoGuestAction = context.pasteIntoGuest
        hostClipboardNeedsPushAction = context.hostClipboardNeedsPush
        addSharedFolderAction = context.addSharedFolder
        copyFilesToGuestDesktopAction = context.copyFilesToGuestDesktop

        NativeApplicationLoop.registerAppKitDefaults()
        let application = NSApplication.shared
        if application.activationPolicy() != .regular {
            guard application.setActivationPolicy(.regular) else {
                throw VMDisplayPresenterError.applicationSetupFailed
            }
        }
        application.delegate = self
        application.dockTile.badgeLabel = vmName
        application.dockTile.display()
        if !application.isRunning && !NativeApplicationLoop.isActive {
            application.finishLaunching()
        }

        installMenu(in: application)
        createWindowIfNeeded()
        layOutForGuestDisplay()
        if !observesScreenParameters {
            NotificationCenter.default.addObserver(
                self, selector: #selector(screenParametersDidChange(_:)),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            observesScreenParameters = true
        }
        attachAndShow()
        NativeApplicationLoop.nativeWindowDidOpen()
    }

    /// Shows the window, which `show(context:)` brought up, full screen:
    /// covering the whole screen it is on (`NativeViewerWholeScreen`).
    /// Already so, it is only brought forward. Throws when the window did
    /// not come out of the Dock and forward within `fullScreenTimeout`.
    func enterFullScreen() async throws {
        // the activation policy `show` changed takes effect on a later turn
        // of the run loop
        await Self.nextRunLoopTurn()
        let deadline = Date().addingTimeInterval(Self.fullScreenTimeout)
        guard let window else { throw VMDisplayPresenterError.windowNotShown }
        if wholeScreen.isActive {
            attachAndShow()
            return
        }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        if !window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        let closes = closeCount
        let shown = await Self.waitUntil(deadline) { [weak self] in
            // closed or replaced meanwhile: no need to wait
            guard let self, self.window === window, self.closeCount == closes else { return true }
            return window.isVisible && !window.isMiniaturized
        }
        guard self.window === window, closeCount == closes else {
            throw VMDisplayPresenterError.closedBeforeFullScreen
        }
        guard shown else { throw VMDisplayPresenterError.windowNotShown }
        try enterWholeScreen()
    }

    /// Takes the window out of full screen (`lume attach --exit-fullscreen`),
    /// as the View menu's Exit Full Screen does: it stays open, with its
    /// frame and title bar back, where it is; nothing is brought forward.
    /// A window that is not full screen is left as it is.
    func exitFullScreen() {
        leaveWholeScreen()
    }

    /// Whether the open viewer is full screen (covers the whole screen).
    var isViewerFullScreen: Bool {
        isViewerOpen && wholeScreen.isActive
    }

    /// Covers the screen the window is on, borderless, the menu bar and the
    /// Dock hidden until the pointer reaches them. The picture stays in the
    /// guest display's proportions (the container letterboxes it).
    private func enterWholeScreen() throws {
        guard let window = window as? NativeViewerWindow,
            let screen = window.screen ?? NSScreen.main
        else { throw VMDisplayPresenterError.windowNotShown }
        let current = NativeViewerSavedWindow(
            styleMask: window.styleMask,
            frame: window.frame,
            toolbarVisible: window.toolbar?.isVisible ?? false,
            hasShadow: window.hasShadow)
        guard wholeScreen.enter(saving: current) else {
            attachAndShow()
            return
        }
        NSApplication.shared.presentationOptions = [.autoHideMenuBar, .autoHideDock]
        window.toolbar?.isVisible = false
        window.styleMask = [.borderless]
        window.hasShadow = false
        window.coversScreen = true
        window.setFrame(screen.frame, display: true, animate: false)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(machineView)
        NSApplication.shared.activate(ignoringOtherApps: true)
        logWholeScreenGeometry()
        checkScaleAfterChange(reason: "covered the whole screen")
        matchGuestDisplay()
    }

    /// While the window covers a screen the guest's display has that
    /// screen's size, so the picture fills it; otherwise the configured one.
    /// Asked for once per change (`GuestDisplayController`).
    private func matchGuestDisplay() {
        guard wholeScreen.isActive, let screen = window?.screen ?? NSScreen.main else {
            guestDisplay?.restore()
            return
        }
        guestDisplay?.cover(
            points: screen.frame.size, scale: screen.backingScaleFactor,
            retinaElsewhere: NSScreen.screens.contains { $0.backingScaleFactor >= 2 })
    }

    /// Pictures of another size arrive from the guest: they are laid out in
    /// their proportions, by a fresh view (the old one keeps the mapping it
    /// was attached with, `NativeViewerScaleCheck`).
    private func guestDisplayChanged(to size: CGSize) {
        resolution = size
        layOutForGuestDisplay()
        guestChangedSinceAttach = true
        runScaleCheck(reason: "the guest display changed")
    }

    private func layOutForGuestDisplay() {
        guard let window, let container = window.contentView as? NativeDisplayContainerView,
            container.contentSize != resolution
        else { return }
        container.contentSize = resolution
        window.contentAspectRatio = resolution
    }

    /// Gives the window back what it was before it covered the screen.
    private func leaveWholeScreen() {
        guard let saved = wholeScreen.leave() else { return }
        NSApplication.shared.presentationOptions = []
        guard let window = window as? NativeViewerWindow else { return }
        window.coversScreen = false
        window.styleMask = saved.styleMask
        window.hasShadow = saved.hasShadow
        window.toolbar?.isVisible = saved.toolbarVisible
        // the screen it was saved on may be gone, or smaller now
        let frame = NativeViewerWholeScreen.restoredFrame(
            saved.frame,
            screens: NSScreen.screens.map(\.frame),
            visible: (window.screen ?? NSScreen.main)?.visibleFrame)
        window.setFrame(frame, display: true, animate: false)
        window.makeFirstResponder(machineView)
        checkScaleAfterChange(reason: "left the whole screen")
        matchGuestDisplay()
    }

    /// The window covers the whole screen: after a change of screens it
    /// covers its screen again; on none (its screen unplugged), the main
    /// one; it leaves only when there is no screen at all.
    private func refitWholeScreen() {
        guard let window = window as? NativeViewerWindow else { return }
        let screenFrame = (window.screen ?? NSScreen.main)?.frame
        switch wholeScreen.refit(screenFrame: screenFrame, windowFrame: window.frame) {
        case .none:
            break
        case .cover(let frame):
            window.setFrame(frame, display: true, animate: false)
            logWholeScreenGeometry()
            checkScaleAfterChange(reason: "the screen changed")
        case .leave:
            leaveWholeScreen()
        }
        // (also for a screen of the same size in points at another scale)
        if wholeScreen.isActive { matchGuestDisplay() }
    }

    @objc private func toggleWholeScreen(_ sender: Any?) {
        if wholeScreen.isActive {
            leaveWholeScreen()
        } else {
            try? enterWholeScreen()
        }
    }

    @objc private func screenParametersDidChange(_ notification: Notification) {
        refitWholeScreen()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(toggleWholeScreen(_:)) else { return true }
        menuItem.title = wholeScreen.isActive ? "Exit Full Screen" : "Enter Full Screen"
        return window?.isVisible == true
    }

    private static func nextRunLoopTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// Polls `condition` on the main actor, letting the run loop turn in
    /// between, until it holds (true) or `deadline` passes (false).
    private static func waitUntil(
        _ deadline: Date,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        while !condition() {
            guard Date() < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    func virtualMachineDidStart() {
        guard !NativeApplicationLoop.isActive else { return }

        // Fallback for callers that invoke Run directly instead of using Lume.main.
        if !NSApplication.shared.isRunning {
            ownsApplicationRunLoop = true
            DispatchQueue.main.async { [weak self] in
                guard self?.ownsApplicationRunLoop == true else { return }
                NSApplication.shared.run()
            }
        }
    }

    func hide() {
        overlayTask?.cancel()
        overlayTask = nil
        fileDropTask?.cancel()
        clipboardActionTask?.cancel()
        scaleCheck?.cancel()
        scaleCheck = nil
        scaleCheckPending = false
        attachedScale = nil
        if let machineView { retire(machineView) }
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
        if wholeScreen.isActive {
            NSApplication.shared.presentationOptions = []
        }
        wholeScreen = NativeViewerWholeScreen()
        if observesScreenParameters {
            NotificationCenter.default.removeObserver(
                self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
            observesScreenParameters = false
        }
        machineView = nil
        overlayView = nil
        overlayLabel = nil
        virtualMachine = nil
        guestDisplay?.onChange = nil
        guestDisplay = nil
        copyFromGuestAction = nil
        pasteIntoGuestAction = nil
        hostClipboardNeedsPushAction = nil
        addSharedFolderAction = nil
        copyFilesToGuestDesktopAction = nil
        if fileDropTask == nil {
            fileDropInProgress = false
        }
        if clipboardActionTask == nil {
            clipboardActionInProgress = false
        }
        clipboardToolbarItems.removeAll()
        captureSystemKeysItem = nil
        captureSystemKeysToolbarItem = nil
        showWindowItem = nil

        let application = NSApplication.shared
        if application.delegate === self {
            application.delegate = nil
        }
        application.dockTile.badgeLabel = nil
        application.dockTile.display()
        if ownsApplicationRunLoop {
            ownsApplicationRunLoop = false
            if application.isRunning {
                application.stop(nil)
                if let wakeEvent = NSEvent.otherEvent(
                    with: .applicationDefined,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    subtype: 0,
                    data1: 0,
                    data2: 0
                ) {
                    application.postEvent(wakeEvent, atStart: false)
                }
            }
        }
    }

    private func createWindowIfNeeded() {
        guard window == nil else { return }

        let initialSize = initialWindowSize(for: resolution)
        let container = NativeDisplayContainerView(frame: NSRect(origin: .zero, size: initialSize))
        container.contentSize = resolution

        let view = makeMachineView(frame: container.bounds)
        container.addSubview(view)
        container.machineView = view

        let overlayView = NSVisualEffectView()
        overlayView.translatesAutoresizingMaskIntoConstraints = false
        overlayView.material = .hudWindow
        overlayView.blendingMode = .withinWindow
        overlayView.state = .active
        overlayView.isHidden = true
        overlayView.wantsLayer = true
        overlayView.layer?.cornerRadius = 10
        overlayView.layer?.masksToBounds = true

        let overlayLabel = NSTextField(labelWithString: "")
        overlayLabel.translatesAutoresizingMaskIntoConstraints = false
        overlayLabel.alignment = .center
        overlayLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        overlayLabel.textColor = .white
        overlayLabel.isBezeled = false
        overlayLabel.isEditable = false
        overlayLabel.isSelectable = false
        overlayView.addSubview(overlayLabel)
        container.addSubview(overlayView)
        NSLayoutConstraint.activate([
            overlayView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            overlayView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            overlayView.widthAnchor.constraint(equalToConstant: 360),
            overlayView.heightAnchor.constraint(equalToConstant: 48),
            overlayLabel.leadingAnchor.constraint(equalTo: overlayView.leadingAnchor, constant: 16),
            overlayLabel.trailingAnchor.constraint(equalTo: overlayView.trailingAnchor, constant: -16),
            overlayLabel.centerYAnchor.constraint(equalTo: overlayView.centerYAnchor),
        ])

        let window = NativeViewerWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Lume — \(vmName)"
        window.subtitle = "System keys remain with host"
        window.contentView = container
        window.contentAspectRatio = resolution
        window.isReleasedWhenClosed = false
        window.delegate = self
        // full screen is the viewer's own (covering the whole screen): the
        // green button zooms
        window.collectionBehavior.insert(.fullScreenNone)
        // black wherever the content does not reach, as around the picture
        window.backgroundColor = .black
        // no tab items of AppKit's in the View menu
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        window.toolbar = makeToolbar()
        window.center()

        self.machineView = view
        self.overlayView = overlayView
        self.overlayLabel = overlayLabel
        self.window = window
    }

    /// A machine view with the viewer's settings and callbacks, not yet
    /// attached to the VM.
    private func makeMachineView(frame: NSRect) -> NativeVirtualMachineView {
        let view = NativeVirtualMachineView(frame: frame)
        // laid out by its container (NativeDisplayContainerView), not resized with it
        view.autoresizingMask = []
        // Keep fixed scaling until native/VNC dynamic-resolution coexistence is validated.
        view.automaticallyReconfiguresDisplay = false
        view.capturesSystemKeys = false
        view.onPasteShortcut = { [weak self] in
            guard let self else { return false }
            // A transfer is under way (it may be a paste that ends in its own
            // Command-V): this press is dropped rather than raced with it.
            if clipboardActionInProgress { return true }
            // Nothing new on this Mac, or no way to bring it: the guest
            // pastes its own clipboard, from the key as typed.
            guard pasteIntoGuestAction != nil, hostClipboardNeedsPushAction?() == true else {
                return false
            }
            requestPasteIntoGuest()
            return true
        }
        view.onFileDragEntered = { [weak self] in
            self?.showOverlay("Drop to copy to the VM Desktop")
        }
        view.canAcceptFileDrop = { [weak self] in
            guard let self else { return false }
            return copyFilesToGuestDesktopAction != nil && !fileDropInProgress
        }
        view.onFileDrop = { [weak self] urls in
            guard let self, copyFilesToGuestDesktopAction != nil, !fileDropInProgress else {
                return false
            }
            requestFileDrop(urls)
            return true
        }
        return view
    }

    /// Detaches a machine view from the VM and drops its callbacks.
    private func retire(_ view: NativeVirtualMachineView) {
        view.virtualMachine = nil
        view.onPasteShortcut = nil
        view.onFileDragEntered = nil
        view.canAcceptFileDrop = nil
        view.onFileDrop = nil
    }

    /// Replaces the machine view by a fresh one, not yet attached to the VM.
    /// Keyboard capture and focus carry over; the overlay stays above it.
    private func swapInFreshMachineView() {
        guard let window, let old = machineView, let container = old.superview else { return }
        let captures = old.capturesSystemKeys
        let wasFirstResponder = window.firstResponder === old
        retire(old)
        old.removeFromSuperview()

        let view = makeMachineView(frame: container.bounds)
        view.capturesSystemKeys = captures
        if let overlayView, overlayView.superview === container {
            container.addSubview(view, positioned: .below, relativeTo: overlayView)
        } else {
            container.addSubview(view)
        }
        (container as? NativeDisplayContainerView)?.machineView = view
        machineView = view
        if wasFirstResponder {
            window.makeFirstResponder(view)
        }
    }

    /// Attaches the machine view to the VM and records the window's scale
    /// it maps the guest display for. Called with the window on screen.
    private func attachMachineView(reason: String) {
        guard let window, let machineView, let virtualMachine else { return }
        // laid out first: the bounds logged are the ones it shows at
        machineView.superview?.layoutSubtreeIfNeeded()
        let oldScale = attachedScale
        machineView.virtualMachine = virtualMachine
        attachedScale = Double(window.backingScaleFactor)
        guestChangedSinceAttach = false
        Logger.info(
            "Attached the native display view",
            metadata: [
                "vm": vmName,
                "reason": reason,
                "oldScale": oldScale.map { "\($0)" } ?? "none",
                "newScale": "\(window.backingScaleFactor)",
                "screen": window.screen?.localizedName ?? "none",
                "bounds": "\(Int(machineView.bounds.width))x\(Int(machineView.bounds.height))",
            ])
    }

    /// Replaces the machine view by a fresh one attached to the VM, so that
    /// it maps the guest display for the window's current backing scale
    /// (`NativeViewerScaleCheck`).
    private func rebuildMachineView(reason: String) {
        guard machineView?.virtualMachine != nil else { return }
        swapInFreshMachineView()
        attachMachineView(reason: reason)
    }

    /// Checks the window's scale a moment after the last change (one
    /// check for a burst of changes).
    private func scheduleScaleCheck(reason: String) {
        scaleCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.runScaleCheck(reason: reason)
            }
        }
        scaleCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scaleCheckDelay, execute: work)
    }

    private func runScaleCheck(reason: String) {
        // a direct call (attachAndShow) takes the place of a scheduled one
        scaleCheck?.cancel()
        scaleCheck = nil
        guard let window, let machineView else { return }
        let check = NativeViewerScaleCheck(
            attachedScale: attachedScale,
            currentScale: Double(window.backingScaleFactor),
            viewAttached: machineView.virtualMachine != nil,
            guestChanged: guestChangedSinceAttach,
            miniaturized: window.isMiniaturized,
            mouseDown: NSEvent.pressedMouseButtons != 0)
        switch check.decision {
        case .none:
            scaleCheckPending = false
        case .rebuildNow:
            scaleCheckPending = false
            rebuildMachineView(reason: reason)
        case .waitForEvent:
            scaleCheckPending = true
        case .retrySoon:
            scheduleScaleCheck(reason: reason)
        }
    }

    /// Runs a check that waited for the window (`waitForEvent`).
    private func runPendingScaleCheck() {
        guard scaleCheckPending else { return }
        scaleCheckPending = false
        scheduleScaleCheck(reason: "backing scale changed while the window was busy")
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        guard let window else { return }
        let oldScale = (notification.userInfo?[NSWindow.oldScaleFactorUserInfoKey] as? NSNumber)?
            .doubleValue
        // a change of colour space alone leaves the mapping as it is
        guard oldScale != Double(window.backingScaleFactor) else { return }
        scheduleScaleCheck(reason: "backing scale changed")
        if wholeScreen.isActive { matchGuestDisplay() }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        refitWholeScreen()
        guard let window else { return }
        Logger.debug(
            "The native display window moved to another screen",
            metadata: [
                "vm": vmName,
                "screen": window.screen?.localizedName ?? "none",
                "scale": "\(window.backingScaleFactor)",
            ])
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        runPendingScaleCheck()
    }

    private func makeToolbar() -> NSToolbar {
        let toolbar = NSToolbar(identifier: "ai.cua.lume.native.toolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        return toolbar
    }

    private func initialWindowSize(for requested: CGSize) -> NSSize {
        guard let visibleFrame = NSScreen.main?.visibleFrame else { return requested }

        let maxWidth = max(640, visibleFrame.width * 0.9)
        let maxHeight = max(480, visibleFrame.height * 0.9)
        let scale = min(1, maxWidth / requested.width, maxHeight / requested.height)
        return NSSize(width: requested.width * scale, height: requested.height * scale)
    }

    private func attachAndShow() {
        guard let window, let view = machineView, virtualMachine != nil else { return }
        let reopened = view.virtualMachine == nil && attachedScale != nil
        if reopened {
            // after a close: a fresh view, never the old mapping
            swapInFreshMachineView()
        }
        window.makeKeyAndOrderFront(nil)
        // attached once, on screen, for the scale it shows at
        if machineView?.virtualMachine == nil {
            attachMachineView(reason: reopened ? "reopened" : "opened")
        } else if attachedScale != Double(window.backingScaleFactor) {
            // shown, attached, on a screen of another scale: the check
            // decides, as for a move
            runScaleCheck(reason: "shown on a screen of another scale")
        }
        window.makeFirstResponder(machineView)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func installMenu(in application: NSApplication) {
        let mainMenu = NSMenu()

        let applicationItem = NSMenuItem()
        applicationItem.submenu = NSMenu(title: "Lume — \(vmName)")
        mainMenu.addItem(applicationItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let shareFolderItem = NSMenuItem(
            title: "Share Folder",
            action: #selector(shareFolder(_:)),
            keyEquivalent: ""
        )
        shareFolderItem.target = self
        fileMenu.addItem(shareFolderItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let copyItem = NSMenuItem(
            title: "Copy VM → Mac",
            action: #selector(copyFromGuest(_:)),
            // Not Command-C or Command-V: the menu would take those keys
            // before the VM view (VZVirtualMachineView has no
            // performKeyEquivalent of its own), so the guest would never get
            // them, and pasting what was copied in the guest would depend on
            // this transfer working. The view handles Command-V.
            keyEquivalent: ""
        )
        copyItem.toolTip = "Send Command-C to the VM, then copy the VM clipboard to this Mac"
        copyItem.target = self
        editMenu.addItem(copyItem)

        let pasteItem = NSMenuItem(
            title: "Paste Mac → VM",
            action: #selector(pasteIntoGuest(_:)),
            keyEquivalent: ""
        )
        pasteItem.toolTip = "Copy this Mac's clipboard into the VM, then send Command-V"
        pasteItem.target = self
        editMenu.addItem(pasteItem)

        // Enter / Exit Full Screen (covering the whole screen), titled by
        // validateMenuItem. No key equivalent: ⌃⌘F belongs to the guest. In
        // full screen the menu bar shows at the top of the screen.
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)
        let fullScreenItem = NSMenuItem(
            title: "Enter Full Screen",
            action: #selector(toggleWholeScreen(_:)),
            keyEquivalent: ""
        )
        fullScreenItem.target = self
        viewMenu.addItem(fullScreenItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        let showItem = NSMenuItem(
            title: "Show VM Window",
            action: #selector(showWindow(_:)),
            keyEquivalent: "0"
        )
        showItem.target = self
        windowMenu.addItem(showItem)
        showWindowItem = showItem

        windowMenu.addItem(.separator())
        let captureItem = NSMenuItem(
            title: "Capture System Keys",
            action: #selector(toggleSystemKeyCapture(_:)),
            keyEquivalent: "k"
        )
        captureItem.keyEquivalentModifierMask = [.command, .shift]
        captureItem.target = self
        captureItem.state = .off
        windowMenu.addItem(captureItem)
        captureSystemKeysItem = captureItem

        application.mainMenu = mainMenu
        application.windowsMenu = windowMenu
    }

    @objc private func showWindow(_ sender: Any?) {
        createWindowIfNeeded()
        attachAndShow()
    }

    @objc private func copyFromGuest(_ sender: Any?) {
        requestCopyFromGuest()
    }

    @objc private func pasteIntoGuest(_ sender: Any?) {
        requestPasteIntoGuest()
    }

    @objc private func shareFolder(_ sender: Any?) {
        guard let window, let addSharedFolderAction else {
            showOverlay("Folder sharing unavailable")
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Share a Folder with \(vmName)"
        panel.prompt = "Share"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 28))
        let readOnlyButton = NSButton(
            checkboxWithTitle: "Share as read-only",
            target: nil,
            action: nil
        )
        readOnlyButton.frame = accessory.bounds
        accessory.addSubview(readOnlyButton)
        panel.accessoryView = accessory

        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let readOnly = readOnlyButton.state == .on
            Task { @MainActor [weak self] in
                self?.showOverlay("Sharing \(url.lastPathComponent)…")
                do {
                    try await addSharedFolderAction(url, readOnly)
                    self?.showOverlay("Shared in /Volumes/My Shared Files")
                } catch {
                    Logger.error(
                        "Native shared-folder action failed",
                        metadata: [
                            "vm": self?.vmName ?? "unknown",
                            "error": error.localizedDescription,
                        ])
                    self?.showOverlay("Share failed — \(error.localizedDescription)")
                }
            }
        }
    }

    private func requestFileDrop(_ urls: [URL]) {
        guard let copyFilesToGuestDesktopAction, !fileDropInProgress else {
            showOverlay("File transfer unavailable")
            return
        }

        fileDropInProgress = true
        let itemDescription = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        showOverlay("Copying \(itemDescription) to Desktop…", automaticallyHides: false)
        let scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }

        fileDropTask = Task { @MainActor [weak self] in
            defer {
                for url in scopedURLs {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            guard let self else { return }
            defer {
                self.fileDropInProgress = false
                self.fileDropTask = nil
            }

            do {
                try await copyFilesToGuestDesktopAction(urls)
                self.showOverlay("Copied to VM Desktop")
            } catch is CancellationError {
                Logger.info(
                    "Native file drop cancelled",
                    metadata: ["vm": self.vmName, "count": "\(urls.count)"]
                )
            } catch {
                Logger.error(
                    "Native file drop failed",
                    metadata: [
                        "vm": self.vmName,
                        "count": "\(urls.count)",
                        "error": error.localizedDescription,
                    ])
                self.showOverlay("File copy failed — \(error.localizedDescription)")
            }
        }
    }

    private func requestCopyFromGuest() {
        guard let copyFromGuestAction else {
            showOverlay("Copy VM → Mac unavailable")
            return
        }
        guard beginClipboardAction() else { return }
        showOverlay("Copy VM → Mac: sending ⌘C…", automaticallyHides: false)
        clipboardActionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.endClipboardAction()
                self.clipboardActionTask = nil
            }
            do {
                try await copyFromGuestAction()
                self.showOverlay("Copied VM clipboard to Mac")
            } catch is CancellationError {
                Logger.info("Native clipboard copy cancelled", metadata: ["vm": self.vmName])
            } catch {
                Logger.error(
                    "Native clipboard copy failed",
                    metadata: [
                        "vm": self.vmName,
                        "error": error.localizedDescription,
                    ])
                self.showOverlay("Copy VM → Mac failed — \(error.localizedDescription)")
            }
        }
    }

    private func requestPasteIntoGuest() {
        guard let pasteIntoGuestAction else {
            showOverlay("Paste Mac → VM unavailable")
            return
        }
        guard beginClipboardAction() else { return }
        showOverlay("Paste Mac → VM: syncing clipboard…", automaticallyHides: false)
        clipboardActionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.endClipboardAction()
                self.clipboardActionTask = nil
            }
            do {
                try await pasteIntoGuestAction()
                self.showOverlay("Pasted Mac clipboard into VM")
            } catch is CancellationError {
                Logger.info("Native clipboard paste cancelled", metadata: ["vm": self.vmName])
            } catch {
                Logger.error(
                    "Native clipboard paste failed",
                    metadata: [
                        "vm": self.vmName,
                        "error": error.localizedDescription,
                    ])
                self.showOverlay("Paste Mac → VM failed — \(error.localizedDescription)")
            }
        }
    }

    private func beginClipboardAction() -> Bool {
        guard !clipboardActionInProgress else {
            showOverlay("Clipboard transfer already in progress")
            return false
        }
        clipboardActionInProgress = true
        clipboardToolbarItems.forEach { $0.isEnabled = false }
        return true
    }

    private func endClipboardAction() {
        clipboardActionInProgress = false
        clipboardToolbarItems.forEach { $0.isEnabled = true }
        window?.makeFirstResponder(machineView)
    }

    private func showOverlay(_ message: String, automaticallyHides: Bool = true) {
        guard let overlayView, let overlayLabel else { return }
        overlayTask?.cancel()
        overlayTask = nil
        overlayLabel.stringValue = message
        overlayView.alphaValue = 1
        overlayView.isHidden = false

        guard automaticallyHides else { return }
        overlayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self, let overlayView = self.overlayView else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                overlayView.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    overlayView.isHidden = true
                    overlayView.alphaValue = 1
                }
            }
        }
    }

    @objc private func toggleSystemKeyCapture(_ sender: Any?) {
        let shouldCapture = !(machineView?.capturesSystemKeys ?? false)
        setSystemKeyCapture(shouldCapture)
        showOverlay(shouldCapture ? "Keyboard capture enabled" : "Keyboard capture disabled")
        window?.makeFirstResponder(machineView)
    }

    /// Sets system-key capture on the view and says so in the menu item,
    /// the toolbar item and the window's subtitle.
    private func setSystemKeyCapture(_ capture: Bool) {
        machineView?.capturesSystemKeys = capture
        captureSystemKeysItem?.state = capture ? .on : .off
        captureSystemKeysToolbarItem?.label = capture ? "Release Keys" : "Capture Keys"
        captureSystemKeysToolbarItem?.toolTip = capture
            ? "Return system shortcuts to the host (⇧⌘K)"
            : "Send system shortcuts to the VM (⇧⌘K)"
        window?.subtitle = capture
            ? "System keys captured — ⇧⌘K to release"
            : "System keys remain with host"
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.lumeCopy, .lumePaste, .lumeShareFolder, .flexibleSpace, .lumeCaptureKeys]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.lumeCopy, .lumePaste, .lumeShareFolder, .flexibleSpace, .lumeCaptureKeys]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case .lumeCopy:
            item.label = "Copy VM → Mac"
            item.paletteLabel = "Copy VM to Mac"
            item.toolTip = "Send Command-C to the VM, then copy the VM clipboard to this Mac"
            item.image = NSImage(
                systemSymbolName: "arrow.left.doc.on.clipboard",
                accessibilityDescription: "Copy VM clipboard to Mac"
            ) ?? NSImage(systemSymbolName: "arrow.left", accessibilityDescription: "VM to Mac")
            item.target = self
            item.action = #selector(copyFromGuest(_:))
            clipboardToolbarItems.append(item)
        case .lumePaste:
            item.label = "Paste Mac → VM"
            item.paletteLabel = "Paste Mac into VM"
            item.toolTip = "Copy this Mac's clipboard into the VM, then send Command-V"
            item.image = NSImage(
                systemSymbolName: "arrow.right.doc.on.clipboard",
                accessibilityDescription: "Paste Mac clipboard into VM"
            ) ?? NSImage(systemSymbolName: "arrow.right", accessibilityDescription: "Mac to VM")
            item.target = self
            item.action = #selector(pasteIntoGuest(_:))
            clipboardToolbarItems.append(item)
        case .lumeShareFolder:
            item.label = "Share Folder"
            item.paletteLabel = "Share Folder"
            item.toolTip = "Expose a host folder to the running VM with VirtioFS"
            item.image = NSImage(
                systemSymbolName: "folder.badge.plus",
                accessibilityDescription: "Share Folder"
            )
            item.target = self
            item.action = #selector(shareFolder(_:))
        case .lumeCaptureKeys:
            item.label = "Capture Keys"
            item.paletteLabel = "Capture System Keys"
            item.toolTip = "Send system shortcuts to the VM (⇧⌘K)"
            item.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Capture Keys")
            item.target = self
            item.action = #selector(toggleSystemKeyCapture(_:))
            captureSystemKeysToolbarItem = item
        default:
            return nil
        }
        return item
    }

    /// The viewer's window is up: shown or minimised, not taken away by the
    /// close button (which only orders it out) or `--close`.
    var isViewerOpen: Bool {
        guard let window else { return false }
        return window.isVisible || window.isMiniaturized
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        closeViewer()
        return false
    }

    /// Takes the viewer away and leaves the guest running: the close button,
    /// Quit, and `lume attach <name> --close`. `lume attach` brings it back.
    /// A window that covers the screen is ordered out first, then given back
    /// its frame and title bar, so nothing of that is seen.
    func closeViewer() {
        if machineView?.capturesSystemKeys == true {
            setSystemKeyCapture(false)
        }
        window?.orderOut(nil)
        leaveWholeScreen()
        finishClosingViewer()
    }

    /// Orders the window out and detaches the view. A process that was
    /// started in the background became a regular application only to show
    /// this window. It goes back to being an accessory, so no Dock icon
    /// without a window is left behind.
    private func finishClosingViewer() {
        closeCount += 1
        // a closed viewer has no scale to keep up with: a reopen attaches afresh
        scaleCheck?.cancel()
        scaleCheck = nil
        scaleCheckPending = false
        NSApplication.shared.presentationOptions = []
        machineView?.virtualMachine = nil
        window?.orderOut(nil)
        let application = NSApplication.shared
        if NativeApplicationLoop.startedInBackground,
           application.activationPolicy() != .accessory {
            application.dockTile.badgeLabel = nil
            _ = application.setActivationPolicy(.accessory)
        }
    }

    /// Where everything is when the window covers the screen, for diagnosis
    /// (a picture that does not fill the screen).
    private func logWholeScreenGeometry() {
        guard let window else { return }
        // the frames logged are the laid-out ones
        window.contentView?.layoutSubtreeIfNeeded()
        func text(_ rect: NSRect?) -> String {
            guard let rect else { return "none" }
            return "\(Int(rect.origin.x)),\(Int(rect.origin.y)) \(Int(rect.width))x\(Int(rect.height))"
        }
        let insets = window.screen?.safeAreaInsets
        Logger.info(
            "The native display covers the whole screen",
            metadata: [
                "vm": vmName,
                "screenFrame": text(window.screen?.frame),
                "safeAreaInsets": insets.map {
                    "top \($0.top) left \($0.left) bottom \($0.bottom) right \($0.right)"
                } ?? "none",
                "windowFrame": text(window.frame),
                "contentFrame": text(window.contentView?.frame),
                "machineViewFrame": text(machineView?.frame),
                "backingScale": "\(window.backingScaleFactor)",
                "attachedScale": attachedScale.map { "\($0)" } ?? "none",
            ])
    }

    /// After the window covered or left the screen its scale is checked
    /// once against the one the view was attached at.
    private func checkScaleAfterChange(reason: String) {
        scaleCheckPending = false
        scheduleScaleCheck(reason: reason)
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if !flag {
            createWindowIfNeeded()
            attachAndShow()
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The guest lifecycle remains authoritative. A Dock Quit request hides the viewer.
        closeViewer()
        return .terminateCancel
    }
}

@MainActor
func defaultDisplayPresenter(mode: DisplayMode, vncService: VNCService) -> VMDisplayPresenter {
    switch mode {
    case .vnc:
        return VNCClientPresenter(vncService: vncService)
    case .native:
        return NativeVMDisplayPresenter()
    case .none:
        return NoDisplayPresenter()
    }
}
