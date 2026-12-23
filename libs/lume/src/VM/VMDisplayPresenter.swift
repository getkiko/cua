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
    case screenNotConnected
    case fullScreenFailed
    case fullScreenOnAnotherScreen
    case exitFullScreenFailed
    case fullScreenTimedOut

    var errorDescription: String? {
        switch self {
        case .virtualMachineUnavailable:
            return "The native display requires a Virtualization.framework virtual machine."
        case .applicationSetupFailed:
            return "Failed to initialize the native display application."
        case .windowNotShown:
            return "The native display window did not come to the front."
        case .closedBeforeFullScreen:
            return "The native display window was closed before it was full screen."
        case .screenNotConnected:
            return "The screen the native display was to be shown on is not connected."
        case .fullScreenFailed:
            return "macOS did not put the native display window in full screen."
        case .fullScreenOnAnotherScreen:
            return "macOS put the native display window in full screen on another screen."
        case .exitFullScreenFailed:
            return "macOS did not take the native display window out of full screen."
        case .fullScreenTimedOut:
            return "The native display window did not finish changing to or from full screen in time."
        }
    }
}

extension NSScreen {
    /// The number `lume attach --screen` names the screen by.
    var number: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    fileprivate static func numbered(_ number: CGDirectDisplayID) -> NSScreen? {
        screens.first { $0.number == number }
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
        /// Not now: a full-screen transition runs, the window is in the
        /// Dock, or it is closing. The event that ends that runs the check.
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
    var transitionRunning = false
    var miniaturized = false
    var closing = false
    var mouseDown = false

    var decision: Decision {
        guard viewAttached, let attachedScale, guestChanged || attachedScale != currentScale else {
            return .none
        }
        if transitionRunning || miniaturized || closing { return .waitForEvent }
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
/// in the guest display's proportions, with black around it (a guest that did
/// not take the size of its full-screen window, or not yet).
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
final class NativeVirtualMachineView: VZVirtualMachineView {
    /// Command-V was pressed; true when it was taken care of, and the guest
    /// must not get the key itself.
    var onPasteShortcut: (() -> Bool)?
    /// Shift-Command-K was pressed: the one shortcut the guest never gets.
    var onCaptureShortcut: (() -> Void)?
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
    /// Option- and Control-Command-V are the guest's. Shift-Command-K is the
    /// viewer's own (`onCaptureShortcut`): Virtualization hands every key to
    /// the view before AppKit looks for it in the menu.
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == [.command, .shift], let onCaptureShortcut,
            // (the K of this Mac's keyboard layout)
            event.characters(byApplyingModifiers: .command)?.lowercased() == "k" {
            if !event.isARepeat { onCaptureShortcut() }
            return
        }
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

/// An in-process AppKit window attached to the VZVirtualMachine owned by Lume.
/// Closing this window only detaches the view; it never stops the guest.
@MainActor
final class NativeVMDisplayPresenter: NSObject, VMDisplayPresenter, NSWindowDelegate,
    NSApplicationDelegate, NSToolbarDelegate
{
    private var window: NativeViewerWindow?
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
    private var keys = NativeViewerKeys()
    private var ownsApplicationRunLoop = false
    private lazy var fullScreen = NativeViewerFullScreen(
        isFullScreen: { [weak self] in self?.window?.styleMask.contains(.fullScreen) ?? false },
        toggle: { [weak self] in
            guard let window = self?.window else { return }
            // macOS only beeps while a sheet (Share Folder's) is open: it is
            // cancelled, and the driver toggles again once it is gone
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .cancel)
                return
            }
            window.toggleFullScreen(nil)
        })
    /// The window was shown and not closed since: it may be in the Dock,
    /// hidden, or in a Space that is not the one seen.
    private var windowUp = false
    /// Counts closes: a wait for the window ends when one comes.
    private var closeCount = 0
    /// A close that waits for the window to leave full screen.
    private var closing: Task<Void, Never>?
    /// The window's frame before it went full screen.
    private var frameBeforeFullScreen: NSRect?
    private var observesScreenParameters = false
    /// Gives the guest the size of the full-screen window, a moment after
    /// its last change.
    private var areaCheck: DispatchWorkItem?

    /// How long a request to show the window full screen, or to leave it,
    /// waits for all of its steps together (out of the Dock, out of full
    /// screen on another screen, into it), but for a transition that runs
    /// then (`NativeViewerFullScreen.grace`). Leaving alone may take AppKit
    /// 5 s when the desktop the window goes back to is not the one seen.
    /// Below `SharedDirectoryControlService.displayStuckAfter`.
    static let fullScreenTimeout: TimeInterval = 14
    /// How long a close has the window leave full screen (and `grace` more
    /// for a transition that runs then), before it is ordered out all the
    /// same.
    static let closeTimeout: TimeInterval = 10
    /// How long the window's Space may take to come to the front.
    static let spaceTimeout: TimeInterval = 2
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
        try prepare(context: context)
        attachAndShow()
    }

    /// Takes over the VM and makes the window, not shown yet: `show` does,
    /// and `enterFullScreen(on:)`, for which `screen` has to be connected.
    func prepare(context: VMDisplayContext, for screen: CGDirectDisplayID? = nil) throws {
        guard let virtualMachine = context.virtualMachine else {
            throw VMDisplayPresenterError.virtualMachineUnavailable
        }
        _ = try Self.connected(screen)
        // shown again: a close that waits for full screen to end is called off
        fullScreen.reopen()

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
    }

    /// Shows the window, which `prepare` made, full screen in a Space of its
    /// own on the screen numbered `screen` (nil: the one it is on), and
    /// returns once it is. Already so, it is only brought forward; full
    /// screen on another screen, it leaves that first. Throws when it is not
    /// there within `fullScreenTimeout`, all steps together. A window macOS
    /// puts on another screen than asked for stays there, and that is said.
    func enterFullScreen(on screen: CGDirectDisplayID? = nil) async throws {
        // the activation policy `prepare` changed takes effect on a later
        // turn of the run loop
        await Self.nextRunLoopTurn()
        let deadline = Date().addingTimeInterval(Self.fullScreenTimeout)
        guard let window else { throw VMDisplayPresenterError.windowNotShown }
        let closes = closeCount
        // whatever came of it, the guest gets the size that goes with it,
        // and the system's shortcuts or not
        defer {
            fullScreen.endMove()
            setSystemKeyCapture(fullScreen: isViewerFullScreen)
            matchGuestDisplay()
        }

        try await fullScreen.settle(until: deadline) { try checkStillOpen(window, closes: closes) }
        if fullScreen.isFullScreen {
            if try Self.connected(screen) == nil || window.screen?.number == screen {
                attachAndShow()
                return
            }
            // (not brought forward first: macOS refuses while Spaces slide)
            fullScreen.beginMove()
            try await fullScreen.set(false, until: deadline) {
                try checkStillOpen(window, closes: closes)
            }
        }

        // It goes full screen on the screen it is on: moved there before it
        // shows. A window in the Dock is taken out first.
        if window.isMiniaturized {
            window.deminiaturize(nil)
            try await wait(for: window, closes: closes, until: deadline, orThrow: .windowNotShown) {
                _ in !window.isMiniaturized
            }
        }
        if NSApplication.shared.isHidden { NSApplication.shared.unhide(nil) }
        let target = try Self.connected(screen)
        // on a desktop that is not seen it would stay there, and the Spaces
        // slide to it: taken off, it shows on the one that is
        if window.isVisible, !window.isOnActiveSpace { window.orderOut(nil) }
        if let target, window.screen?.number != screen { place(on: target) }
        attachAndShow()
        try await wait(for: window, closes: closes, until: deadline, orThrow: .windowNotShown) { _ in
            guard window.isVisible else { return false }
            guard let screen, NSScreen.numbered(screen) != nil else { return true }
            return window.screen?.number == screen
        }
        _ = try Self.connected(screen)
        try await waitForSpace(of: window, closes: closes, until: deadline)

        try await fullScreen.set(true, until: deadline) {
            try checkStillOpen(window, closes: closes)
        }
        window.makeFirstResponder(machineView)
        if let screen, window.screen?.number != screen {
            throw VMDisplayPresenterError.fullScreenOnAnotherScreen
        }
    }

    /// Takes the window out of full screen (`lume attach --exit-fullscreen`),
    /// as the View menu's Exit Full Screen does, and returns once it is: it
    /// stays open, as a window on the screen it was full screen on. A window
    /// that is not full screen, or none, is left as it is.
    func exitFullScreen() async throws {
        guard let window, isViewerOpen else { return }
        let closes = closeCount
        do {
            try await fullScreen.set(
                false, until: Date().addingTimeInterval(Self.fullScreenTimeout)
            ) { try checkStillOpen(window, closes: closes) }
        } catch VMDisplayPresenterError.closedBeforeFullScreen {
            // closed meanwhile: out of full screen as well
        }
    }

    /// Whether the open viewer is full screen, in a Space of its own.
    var isViewerFullScreen: Bool {
        isViewerOpen && fullScreen.isFullScreen
    }

    /// The screen numbered `screen`, nil for nil; throws when it is not
    /// connected (any more).
    private static func connected(_ screen: CGDirectDisplayID?) throws -> NSScreen? {
        guard let screen else { return nil }
        guard let found = NSScreen.numbered(screen) else {
            throw VMDisplayPresenterError.screenNotConnected
        }
        return found
    }

    /// Throws when the viewer was closed, is closing, or has another window.
    private func checkStillOpen(_ window: NSWindow, closes: Int) throws {
        guard self.window === window, closeCount == closes, !fullScreen.closing else {
            throw VMDisplayPresenterError.closedBeforeFullScreen
        }
    }

    /// Waits until `condition` holds. Throws when the viewer is closed
    /// meanwhile, and when `deadline` passes.
    private func wait(
        for window: NSWindow, closes: Int, until deadline: Date,
        orThrow late: VMDisplayPresenterError = .fullScreenTimedOut,
        _ condition: @MainActor (NativeVMDisplayPresenter) -> Bool
    ) async throws {
        while true {
            try checkStillOpen(window, closes: closes)
            if condition(self) { return }
            guard Date() < deadline, !Task.isCancelled else { throw late }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// A window brought forward from another desktop has the Spaces slide,
    /// while which macOS refuses full screen: waits for that, not for long
    /// (`NativeViewerFullScreen.set` tries again).
    private func waitForSpace(of window: NSWindow, closes: Int, until limit: Date) async throws {
        guard !window.isOnActiveSpace else { return }
        let deadline = min(limit, Date().addingTimeInterval(Self.spaceTimeout))
        while !window.isOnActiveSpace, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            try checkStillOpen(window, closes: closes)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        try checkStillOpen(window, closes: closes)
    }

    /// Puts the window, not full screen, in the middle of `screen`.
    private func place(on screen: NSScreen) {
        guard let window, !fullScreen.busy, !fullScreen.isFullScreen else { return }
        window.setFrame(
            NativeViewerPlacement.centred(
                window.frame.size, bar: barHeight(of: window), in: screen.visibleFrame),
            display: true)
    }

    /// The height of the window's title bar and toolbar.
    private func barHeight(of window: NSWindow) -> CGFloat {
        window.frame.height - window.contentRect(forFrameRect: window.frame).height
    }

    /// While the window is full screen the guest's display has the size of
    /// its content, so the picture fills it (the whole screen, or what is
    /// below the camera housing where macOS lets no window beside it);
    /// otherwise the configured one. Asked for
    /// once per change (`GuestDisplayController`). Not during a transition,
    /// nor between two screens: the end of that asks.
    private func matchGuestDisplay() {
        areaCheck?.cancel()
        areaCheck = nil
        guard fullScreen.transition == nil, !fullScreen.moving else { return }
        guard isViewerFullScreen, let window, let content = window.contentView else {
            guestDisplay?.restore()
            return
        }
        guestDisplay?.cover(
            points: content.bounds.size, scale: window.backingScaleFactor,
            retinaElsewhere: NSScreen.screens.contains { $0.backingScaleFactor >= 2 })
    }

    /// The full-screen window has another size, screen or scale (its Space
    /// was dragged to another screen in Mission Control, its screen was
    /// unplugged or got another resolution): once for a burst of changes.
    private func scheduleGuestDisplayMatch() {
        guard isViewerFullScreen, fullScreen.transition == nil else { return }
        areaCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.window?.settled()
                self?.matchGuestDisplay()
            }
        }
        areaCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scaleCheckDelay, execute: work)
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
        // (full screen the window has its screen's proportions, see
        // `shapeForFullScreen`)
        if !fullScreen.isFullScreen, fullScreen.transition == nil {
            window.contentAspectRatio = resolution
        }
    }

    /// The window's shape while it is full screen: its content reaches under
    /// the title bar and the toolbar, which hide with the menu bar (they
    /// would leave a strip at the top), and it is not held to the guest's
    /// proportions, which are not its screen's.
    private func shapeForFullScreen() {
        guard let window else { return }
        frameBeforeFullScreen = window.frame
        window.resizeIncrements = NSSize(width: 1, height: 1)  // (ends contentAspectRatio)
        window.styleMask.insert(.fullSizeContentView)
    }

    /// The window's shape again as before `shapeForFullScreen`, and its
    /// frame: a change of the style keeps the content's size and moves the
    /// frame's edge by the title bar, so what AppKit gives back may be off
    /// by that.
    private func shapeForWindow() {
        guard let window else { return }
        window.styleMask.remove(.fullSizeContentView)
        window.contentAspectRatio = resolution
        guard let before = frameBeforeFullScreen else { return }
        frameBeforeFullScreen = nil
        guard let screen = window.screen ?? NSScreen.main else { return }
        window.setFrame(
            NativeViewerPlacement.afterFullScreen(
                before, bar: barHeight(of: window), screen: screen.frame,
                visible: screen.visibleFrame),
            display: true)
    }

    @objc private func screenParametersDidChange(_ notification: Notification) {
        scheduleGuestDisplayMatch()
    }

    private static func nextRunLoopTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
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
        window?.leavesFullScreen()
        window?.orderOut(nil)
        window?.close()
        window = nil
        windowUp = false
        closing?.cancel()
        closing = nil
        fullScreen.reset()
        frameBeforeFullScreen = nil
        areaCheck?.cancel()
        areaCheck = nil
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
        keys.closed()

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
        // full screen has a Space of its own, for this window alone (no
        // Split View, which would halve the guest's display)
        window.collectionBehavior.insert([.fullScreenPrimary, .fullScreenDisallowsTiling])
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
        view.onCaptureShortcut = { [weak self] in
            self?.toggleSystemKeyCapture(nil)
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
        view.onCaptureShortcut = nil
        view.onFileDragEntered = nil
        view.canAcceptFileDrop = nil
        view.onFileDrop = nil
    }

    /// Replaces the machine view by a fresh one, not yet attached to the VM.
    /// Keyboard capture and focus carry over; the overlay stays above it.
    private func swapInFreshMachineView() {
        guard let window, let old = machineView, let container = old.superview else { return }
        let wasFirstResponder = window.firstResponder === old
        retire(old)
        old.removeFromSuperview()

        let view = makeMachineView(frame: container.bounds)
        view.capturesSystemKeys = keys.captured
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
            transitionRunning: fullScreen.transition != nil,
            miniaturized: window.isMiniaturized,
            closing: fullScreen.closing,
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
        scheduleGuestDisplayMatch()
    }

    func windowDidResize(_ notification: Notification) {
        window?.frameChanged()
        scheduleGuestDisplayMatch()
    }

    /// (macOS may move a full-screen window without resizing it)
    func windowDidMove(_ notification: Notification) {
        guard isViewerFullScreen else { return }
        window?.frameChanged()
        scheduleGuestDisplayMatch()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        window?.frameChanged()
        scheduleGuestDisplayMatch()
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
        // shown again: a close that waits for full screen to end is called off
        fullScreen.reopen()
        windowUp = true
        // (the end of a transition says it itself)
        if fullScreen.transition == nil {
            setSystemKeyCapture(fullScreen: isViewerFullScreen)
        }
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
        NativeApplicationLoop.nativeWindowDidOpen()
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
            // No key: they are the guest's. (Virtualization hands them to
            // the view before the menu sees them, on macOS 27.2 at least.)
            // The view handles Command-V.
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

        // Enter / Exit Full Screen: AppKit titles the item by the window's
        // state. No key equivalent: ⌃⌘F belongs to the guest. In full screen
        // the menu bar shows at the top of the screen.
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)
        let fullScreenItem = NSMenuItem(
            title: "Enter Full Screen",
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: ""
        )
        fullScreenItem.target = nil
        viewMenu.addItem(fullScreenItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        let showItem = NSMenuItem(
            title: "Show VM Window",
            action: #selector(showWindow(_:)),
            // (none: Command-0 is the guest's)
            keyEquivalent: ""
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
        captureItem.state = keys.captured ? .on : .off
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
        keys.toggle()
        applySystemKeyCapture()
        showOverlay(keys.captured ? "Keyboard capture enabled" : "Keyboard capture disabled")
        window?.makeFirstResponder(machineView)
    }

    /// The window becomes full screen, or is a window again. A move from one
    /// display to another is one stay, a window for a moment in between.
    private func setSystemKeyCapture(fullScreen on: Bool) {
        guard !fullScreen.moving else { return }
        keys.fullScreen(on)
        applySystemKeyCapture()
    }

    /// Sets system-key capture on the view and says so in the menu item,
    /// the toolbar item and the window's subtitle.
    private func applySystemKeyCapture() {
        let capture = keys.captured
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
    /// close button (which only orders it out) or `--close`. A window that
    /// is leaving full screen to close is closed already.
    var isViewerOpen: Bool {
        window != nil && windowUp && !fullScreen.closing
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        closeViewer()
        return false
    }

    /// Takes the viewer away and leaves the guest running: the close button,
    /// Quit, and `lume attach <name> --close`. `lume attach` brings it back.
    ///
    /// A full-screen window leaves full screen first and is ordered out once
    /// it has: ordered out at once, it would leave its Space behind, empty.
    /// So does one that is about to enter it.
    func closeViewer() {
        keys.closed()
        applySystemKeyCapture()
        guard let window else {
            finishClosingViewer()
            return
        }
        // (a second close waits with the first)
        guard !fullScreen.closing else { return }
        guard !fullScreen.close() else {
            finishClosingViewer()
            return
        }
        closing?.cancel()
        closing = Task { @MainActor [weak self] in
            guard let self else { return }
            // shown again, or gone: nothing to close any more
            @MainActor func wanted() throws {
                guard self.window === window, self.fullScreen.closing, !Task.isCancelled else {
                    throw VMDisplayPresenterError.closedBeforeFullScreen
                }
            }
            do {
                try await self.fullScreen.set(
                    false, until: Date().addingTimeInterval(Self.closeTimeout), while: wanted)
            } catch {
                guard (try? wanted()) != nil else { return }
                Logger.info(
                    "The native display did not leave full screen in time; closing it anyway",
                    metadata: ["vm": self.vmName, "reason": error.localizedDescription])
            }
            self.finishClosingViewer()
        }
    }

    /// Orders the window out and detaches the view. A process that was
    /// started in the background became a regular application only to show
    /// this window. It goes back to being an accessory, so no Dock icon
    /// without a window is left behind.
    private func finishClosingViewer() {
        closeCount += 1
        windowUp = false
        fullScreen.closed()
        // (turned on again while the close waited)
        keys.closed()
        applySystemKeyCapture()
        // a closed viewer has no scale to keep up with: a reopen attaches afresh
        scaleCheck?.cancel()
        scaleCheck = nil
        scaleCheckPending = false
        machineView?.virtualMachine = nil
        // (a sheet that has not ended stays, or comes back with the window)
        if let sheet = window?.attachedSheet { window?.endSheet(sheet, returnCode: .cancel) }
        window?.leavesFullScreen()
        window?.orderOut(nil)
        matchGuestDisplay()
        let application = NSApplication.shared
        if NativeApplicationLoop.startedInBackground,
           application.activationPolicy() != .accessory {
            application.dockTile.badgeLabel = nil
            _ = application.setActivationPolicy(.accessory)
        }
    }

    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        NativeViewerWindow.spaceOptions
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        fullScreen.willEnter()
        window?.willEnterFullScreen()
        setSystemKeyCapture(fullScreen: isViewerOpen)
        shapeForFullScreen()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        fullScreen.ended()
        // (from here on the window is where a request wanted it)
        fullScreen.endMove()
        // closed before macOS said so: it does not stay, black, in a Space
        guard windowUp else {
            closeViewer()
            return
        }
        window?.didEnterFullScreen()
        setSystemKeyCapture(fullScreen: isViewerOpen)
        logFullScreenGeometry()
        checkScaleAfterTransition(reason: "entered full screen")
        matchGuestDisplay()
        // (macOS may move the window once more)
        scheduleGuestDisplayMatch()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        fullScreen.ended(refused: true)
        self.window?.leavesFullScreen()
        setSystemKeyCapture(fullScreen: false)
        shapeForWindow()
        runPendingScaleCheck()
        matchGuestDisplay()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        fullScreen.willExit()
        window?.leavesFullScreen()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        fullScreen.ended()
        window?.leavesFullScreen()
        setSystemKeyCapture(fullScreen: false)
        shapeForWindow()
        checkScaleAfterTransition(reason: "left full screen")
        matchGuestDisplay()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        fullScreen.ended(refused: true)
        if fullScreen.isFullScreen { self.window?.didEnterFullScreen() }
        setSystemKeyCapture(fullScreen: isViewerFullScreen)
        runPendingScaleCheck()
        matchGuestDisplay()
    }

    /// Where everything is in full screen, for diagnosis (a picture that
    /// does not fill the screen).
    private func logFullScreenGeometry() {
        guard let window else { return }
        // the frames logged are the laid-out ones
        window.contentView?.layoutSubtreeIfNeeded()
        func text(_ rect: NSRect?) -> String {
            guard let rect else { return "none" }
            return "\(Int(rect.origin.x)),\(Int(rect.origin.y)) \(Int(rect.width))x\(Int(rect.height))"
        }
        let insets = window.screen?.safeAreaInsets
        Logger.info(
            "The native display entered full screen",
            metadata: [
                "vm": vmName,
                "screen": window.screen?.localizedName ?? "none",
                "screenFrame": text(window.screen?.frame),
                "safeAreaInsets": insets.map {
                    "top \($0.top) left \($0.left) bottom \($0.bottom) right \($0.right)"
                } ?? "none",
                "windowFrame": text(window.frame),
                "contentFrame": text(window.contentView?.frame),
                "contentLayoutRect": text(window.contentLayoutRect),
                "machineViewFrame": text(machineView?.frame),
                "backingScale": "\(window.backingScaleFactor)",
                "attachedScale": attachedScale.map { "\($0)" } ?? "none",
                "separateSpaces": "\(NSScreen.screensHaveSeparateSpaces)",
            ])
    }

    /// After a full-screen transition the window's scale is checked once
    /// against the one the view was attached at, waiting or not.
    private func checkScaleAfterTransition(reason: String) {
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
