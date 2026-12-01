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

    init(
        virtualMachine: VZVirtualMachine?,
        vncURL: String?,
        resolution: VMDisplayResolution,
        vmName: String = "Lume VM",
        copyFromGuest: (@MainActor () async throws -> Void)? = nil,
        pasteIntoGuest: (@MainActor () async throws -> Void)? = nil,
        hostClipboardNeedsPush: (@MainActor () -> Bool)? = nil,
        addSharedFolder: (@MainActor (URL, Bool) async throws -> Void)? = nil,
        copyFilesToGuestDesktop: (@MainActor ([URL]) async throws -> Void)? = nil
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
    case fullScreenFailed
    case fullScreenTimedOut
    case closedWhileEnteringFullScreen

    var errorDescription: String? {
        switch self {
        case .virtualMachineUnavailable:
            return "The native display requires a Virtualization.framework virtual machine."
        case .applicationSetupFailed:
            return "Failed to initialize the native display application."
        case .windowNotShown:
            return "The native display window did not come to the front."
        case .fullScreenFailed:
            return "macOS did not put the native display window in full screen."
        case .fullScreenTimedOut:
            return "The native display window did not finish entering full screen in time."
        case .closedWhileEnteringFullScreen:
            return "The native display window was closed while it entered full screen."
        }
    }
}

/// The full-screen side of the native viewer's window, apart from AppKit so
/// that it can be tested: which transition runs, and whether the viewer is
/// to close once the window has left full screen.
///
/// A window cannot be ordered out while it is full screen (it would leave an
/// empty Space behind), so closing one first leaves full screen and finishes
/// in `didExit`. A request to show it full screen waits for a transition
/// under way instead of toggling into it.
struct NativeViewerFullScreenState: Equatable {
    enum Transition: Equatable {
        case entering
        case exiting
    }

    /// What closing the viewer does now.
    enum CloseStep: Equatable {
        /// Order the window out now.
        case closeNow
        /// Leave full screen; the window is ordered out in `didExit`.
        case exitFullScreenFirst
        /// A transition runs; the window is closed once it ends.
        case waitForTransition
    }

    /// What a request for full screen does now.
    enum EnterStep: Equatable {
        /// Already full screen: bring it forward.
        case bringForward
        /// A transition runs: wait for it to end, then ask again.
        case waitForTransition
        /// Toggle into full screen and wait for `didEnter` or `didFailToEnter`.
        case toggle
    }

    private(set) var transition: Transition?
    private(set) var closeAfterExit = false
    /// The last attempt to enter full screen failed (`didFailToEnter`).
    private(set) var failedToEnter = false

    /// Whether the viewer counts as open: a window that is closing (it waits
    /// to leave full screen first) is already closed.
    func isOpen(windowUp: Bool) -> Bool {
        windowUp && !closeAfterExit
    }

    mutating func close(isFullScreen: Bool) -> CloseStep {
        if transition != nil {
            closeAfterExit = true
            return .waitForTransition
        }
        if isFullScreen {
            closeAfterExit = true
            return .exitFullScreenFirst
        }
        closeAfterExit = false
        return .closeNow
    }

    /// The viewer is shown again: a close that waited for full screen to end
    /// is called off.
    mutating func show() {
        closeAfterExit = false
    }

    mutating func enter(isFullScreen: Bool) -> EnterStep {
        if transition != nil { return .waitForTransition }
        if isFullScreen { return .bringForward }
        failedToEnter = false
        return .toggle
    }

    mutating func willEnter() {
        transition = .entering
        failedToEnter = false
    }

    /// Returns true when the window has to leave full screen again at once:
    /// it was closed while it entered.
    mutating func didEnter() -> Bool {
        transition = nil
        return closeAfterExit
    }

    mutating func didFailToEnter() {
        transition = nil
        failedToEnter = true
    }

    mutating func willExit() {
        transition = .exiting
    }

    /// Returns true when the window is to be ordered out now (it was closed
    /// while full screen). Also for `didFailToExit`: the close goes ahead.
    mutating func didExit() -> Bool {
        transition = nil
        defer { closeAfterExit = false }
        return closeAfterExit
    }

    /// A close waited too long for full screen to end (no `didExit`):
    /// returns true when one was waiting, which then goes ahead; the
    /// transition is taken as over.
    mutating func closeTimedOut() -> Bool {
        guard closeAfterExit else { return false }
        closeAfterExit = false
        transition = nil
        return true
    }

    mutating func reset() {
        self = NativeViewerFullScreenState()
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
    var transitionRunning = false
    var miniaturized = false
    var closing = false
    var mouseDown = false

    var decision: Decision {
        guard viewAttached, let attachedScale, attachedScale != currentScale else { return .none }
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

/// An in-process AppKit window attached to the VZVirtualMachine owned by Lume.
/// Closing this window only detaches the view; it never stops the guest.
@MainActor
final class NativeVMDisplayPresenter: NSObject, VMDisplayPresenter, NSWindowDelegate,
    NSApplicationDelegate, NSToolbarDelegate
{
    private var window: NSWindow?
    private var machineView: NativeVirtualMachineView?
    private weak var virtualMachine: VZVirtualMachine?
    private var overlayView: NSVisualEffectView?
    private var overlayLabel: NSTextField?
    private var overlayTask: Task<Void, Never>?
    private var resolution = VMDisplayResolution(string: "1024x768")!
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
    private var fullScreenState = NativeViewerFullScreenState()

    /// How long showing the window full screen waits, all steps together
    /// (out of the Dock, forward, a transition under way, the transition
    /// itself): within the 15 s a control request is given.
    static let fullScreenTimeout: TimeInterval = 10.5
    /// How long a close waits for the window to leave full screen before
    /// it orders the window out all the same.
    static let closeAfterExitTimeout: TimeInterval = 3
    /// Counts closes that wait for full screen to end: a safety timer acts
    /// only on its own.
    private var pendingClose = 0
    /// The window's backing scale when the current machine view was
    /// attached to the VM; nil before any was.
    private var attachedScale: Double?
    /// The check of the scale, a moment after the last change.
    private var scaleCheck: DispatchWorkItem?
    /// A check that found the window busy (full screen transition, Dock,
    /// closing): the event that ends that runs it.
    private var scaleCheckPending = false
    /// How long after a change of the window's scale it is checked: a move
    /// across screens rebuilds the view once.
    static let scaleCheckDelay: TimeInterval = 0.3

    func show(context: VMDisplayContext) async throws {
        guard let virtualMachine = context.virtualMachine else {
            throw VMDisplayPresenterError.virtualMachineUnavailable
        }

        self.virtualMachine = virtualMachine
        resolution = context.resolution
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
        attachAndShow()
        NativeApplicationLoop.nativeWindowDidOpen()
    }

    /// Shows the window, which `show(context:)` brought up, full screen in a
    /// Space of its own, and returns once it is. Already full screen (in
    /// whichever Space), it is only brought forward. Throws when macOS did
    /// not put it there within `fullScreenTimeout`, all steps together.
    func enterFullScreen() async throws {
        // the activation policy `show` changed takes effect on a later turn
        // of the run loop
        await Self.nextRunLoopTurn()
        let deadline = Date().addingTimeInterval(Self.fullScreenTimeout)
        guard let window else { throw VMDisplayPresenterError.windowNotShown }

        while true {
            guard self.window === window else { throw VMDisplayPresenterError.windowNotShown }
            // first what full screen is doing: a window full screen in
            // another Space is not "on screen" here, and needs no showing
            switch fullScreenState.enter(isFullScreen: window.styleMask.contains(.fullScreen)) {
            case .bringForward:
                attachAndShow()
                return
            case .waitForTransition:
                guard
                    await Self.waitUntil(deadline, { [weak self] in
                        self?.fullScreenState.transition == nil
                    })
                else { throw VMDisplayPresenterError.fullScreenTimedOut }
            case .toggle:
                // a window that is not shown cannot go full screen
                if window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                if !window.isVisible {
                    window.makeKeyAndOrderFront(nil)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                guard
                    await Self.waitUntil(deadline, {
                        window.isVisible && !window.isMiniaturized
                    })
                else { throw VMDisplayPresenterError.windowNotShown }
                // the wait let the run loop turn: a transition may have begun
                guard fullScreenState.transition == nil,
                    !window.styleMask.contains(.fullScreen)
                else { continue }

                window.toggleFullScreen(nil)
                let ended = await Self.waitUntil(deadline) { [weak self] in
                    guard let self else { return true }
                    // closed meanwhile (or the VM stopped): no need to wait
                    if self.window !== window || self.fullScreenState.closeAfterExit {
                        return true
                    }
                    return self.fullScreenState.transition == nil
                        && (self.fullScreenState.failedToEnter
                            || window.styleMask.contains(.fullScreen))
                }
                if fullScreenState.closeAfterExit || self.window !== window {
                    throw VMDisplayPresenterError.closedWhileEnteringFullScreen
                }
                guard ended else { throw VMDisplayPresenterError.fullScreenTimedOut }
                if fullScreenState.failedToEnter { throw VMDisplayPresenterError.fullScreenFailed }
                window.makeFirstResponder(machineView)
                return
            }
        }
    }

    /// Whether the open viewer is full screen, in a Space of its own.
    var isViewerFullScreen: Bool {
        guard isViewerOpen, let window else { return false }
        return window.styleMask.contains(.fullScreen)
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
        fullScreenState.reset()
        machineView = nil
        overlayView = nil
        overlayLabel = nil
        virtualMachine = nil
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
        container.contentSize = CGSize(width: resolution.width, height: resolution.height)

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

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Lume — \(vmName)"
        window.subtitle = "System keys remain with host"
        window.contentView = container
        window.contentAspectRatio = NSSize(width: resolution.width, height: resolution.height)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.collectionBehavior.insert(.fullScreenPrimary)
        // black wherever the content does not reach (the title bar's strip
        // in full screen), as around the picture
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
            transitionRunning: fullScreenState.transition != nil,
            miniaturized: window.isMiniaturized,
            closing: fullScreenState.closeAfterExit,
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
    }

    func windowDidChangeScreen(_ notification: Notification) {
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

    private func initialWindowSize(for resolution: VMDisplayResolution) -> NSSize {
        let requested = NSSize(width: resolution.width, height: resolution.height)
        guard let visibleFrame = NSScreen.main?.visibleFrame else { return requested }

        let maxWidth = max(640, visibleFrame.width * 0.9)
        let maxHeight = max(480, visibleFrame.height * 0.9)
        let scale = min(1, maxWidth / requested.width, maxHeight / requested.height)
        return NSSize(width: requested.width * scale, height: requested.height * scale)
    }

    private func attachAndShow() {
        guard let window, let view = machineView, virtualMachine != nil else { return }
        // shown again: a close that waits for full screen to end is called off
        fullScreenState.show()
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
    /// close button (which only orders it out) or `--close`. A window that
    /// is leaving full screen to close is closed already.
    var isViewerOpen: Bool {
        guard let window else { return false }
        return fullScreenState.isOpen(windowUp: window.isVisible || window.isMiniaturized)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        closeViewer()
        return false
    }

    /// Takes the viewer away and leaves the guest running: the close button,
    /// Quit, and `lume attach <name> --close`. `lume attach` brings it back.
    ///
    /// A full-screen window leaves full screen first and is ordered out once
    /// it has (`windowDidExitFullScreen`): ordered out at once, it would
    /// leave its Space behind, empty.
    func closeViewer() {
        if machineView?.capturesSystemKeys == true {
            setSystemKeyCapture(false)
        }
        guard let window else {
            finishClosingViewer()
            return
        }
        switch fullScreenState.close(isFullScreen: window.styleMask.contains(.fullScreen)) {
        case .closeNow:
            finishClosingViewer()
            return
        case .exitFullScreenFirst:
            window.toggleFullScreen(nil)
        case .waitForTransition:
            break
        }
        // windowDidExitFullScreen may never come: the window does not stay
        // up while the viewer says it is closed
        pendingClose += 1
        let close = pendingClose
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.closeAfterExitTimeout * 1_000_000_000))
            guard let self, self.pendingClose == close,
                self.fullScreenState.closeTimedOut()
            else { return }
            Logger.info(
                "The native display did not leave full screen in time; closing it anyway",
                metadata: ["vm": self.vmName])
            self.finishClosingViewer()
        }
    }

    /// Orders the window out and detaches the view. A process that was
    /// started in the background became a regular application only to show
    /// this window. It goes back to being an accessory, so no Dock icon
    /// without a window is left behind.
    private func finishClosingViewer() {
        // a closed viewer has no scale to keep up with: a reopen attaches afresh
        scaleCheck?.cancel()
        scaleCheck = nil
        scaleCheckPending = false
        machineView?.virtualMachine = nil
        window?.orderOut(nil)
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
        [.fullScreen, .autoHideMenuBar, .autoHideToolbar]
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        fullScreenState.willEnter()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        // closed while it entered: leave again, and close in didExit
        if fullScreenState.didEnter() {
            window?.toggleFullScreen(nil)
            return
        }
        logFullScreenGeometry()
        checkScaleAfterTransition(reason: "entered full screen")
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

    /// After a full-screen transition the window's scale is checked once
    /// against the one the view was attached at, waiting or not.
    private func checkScaleAfterTransition(reason: String) {
        scaleCheckPending = false
        scheduleScaleCheck(reason: reason)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        fullScreenState.didFailToEnter()
        if fullScreenState.closeAfterExit {
            _ = fullScreenState.didExit()
            finishClosingViewer()
            return
        }
        runPendingScaleCheck()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        fullScreenState.willExit()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if fullScreenState.didExit() {
            finishClosingViewer()
            return
        }
        checkScaleAfterTransition(reason: "left full screen")
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        if fullScreenState.didExit() {
            finishClosingViewer()
            return
        }
        runPendingScaleCheck()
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
