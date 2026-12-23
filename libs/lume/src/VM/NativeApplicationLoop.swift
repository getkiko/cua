import AppKit
import Foundation

private final class NativeOperationBridge: @unchecked Sendable {
    var result: Result<Void, Error>?
}

/// Hosts direct `lume run` work inside a conventional AppKit application loop.
///
/// This must be entered synchronously from the process entry point, before any async
/// MainActor command task is active. It stays accessory-only for background runs but
/// keeps them ready for a later native attach. AppKit owns the main thread while
/// Virtualization.framework uses a dedicated serial queue for VM operations.
@MainActor
enum NativeApplicationLoop {
    private(set) static var isActive = false
    /// The process was started without a window (`lume run --no-display`,
    /// `--detach`): it shows in the Dock only while a viewer is attached.
    private(set) static var startedInBackground = false
    private static var startupWindow: NSWindow?

    /// AppKit settings of the viewer's application, in memory only, before
    /// AppKit finishes launching: no full-screen item of AppKit's own (the
    /// viewer's View menu has the one, without ⌃⌘F, which is the guest's),
    /// and no window tabs or their menu items.
    static func registerAppKitDefaults() {
        UserDefaults.standard.register(defaults: [
            "NSFullScreenMenuItemEverywhere": false,
            // no black shield beside the camera housing while the menu bar
            // is hidden (`NativeViewerWindow`)
            "NSApplicationAutomaticShieldSafeAreas": false,
        ])
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    /// "Scale to fit below built-in camera", ticked for the app that started
    /// this process, reaches it in the environment, where AppKit leaves it:
    /// full screen would be scaled down, with bars at all sides. Before the
    /// first use of `NSApplication.shared`, which reads it.
    static func leaveCameraCompatibilityMode() {
        unsetenv("APPLE_DISPLAY_SAFE_AREA_COMPATIBILITY_MODE")
        unsetenv("_NS_SAFE_APERTURE_COMPATIBILITY_MODES")
    }

    static func nativeWindowDidOpen() {
        startupWindow?.orderOut(nil)
        startupWindow?.close()
        startupWindow = nil
    }

    static func run(
        showsStartupWindow: Bool,
        operation: @escaping @MainActor @Sendable () async throws -> Void
    ) throws {
        precondition(!isActive, "The native AppKit loop is already running")

        leaveCameraCompatibilityMode()
        let application = NSApplication.shared
        let terminationReason = "Lume is running a virtual machine"
        ProcessInfo.processInfo.disableAutomaticTermination(terminationReason)
        ProcessInfo.processInfo.disableSuddenTermination()
        defer {
            ProcessInfo.processInfo.enableSuddenTermination()
            ProcessInfo.processInfo.enableAutomaticTermination(terminationReason)
        }

        let activationPolicy: NSApplication.ActivationPolicy =
            showsStartupWindow ? .regular : .accessory
        if application.activationPolicy() != activationPolicy {
            guard application.setActivationPolicy(activationPolicy) else {
                throw VMDisplayPresenterError.applicationSetupFailed
            }
        }
        registerAppKitDefaults()
        application.finishLaunching()
        startedInBackground = !showsStartupWindow

        if showsStartupWindow {
            let startupWindow = makeStartupWindow()
            self.startupWindow = startupWindow
            startupWindow.makeKeyAndOrderFront(nil)
            application.activate(ignoringOtherApps: true)
        }

        isActive = true
        defer {
            nativeWindowDidOpen()
            isActive = false
        }

        let bridge = NativeOperationBridge()
        DispatchQueue.main.async { @Sendable in
            Task { @MainActor in
                do {
                    try await operation()
                    bridge.result = .success(())
                } catch {
                    bridge.result = .failure(error)
                }

                let application = NSApplication.shared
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

        application.run()

        guard let result = bridge.result else {
            throw VMDisplayPresenterError.applicationSetupFailed
        }
        try result.get()
    }

    private static func makeStartupWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 150),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Starting Lume Native Display…"
        window.isReleasedWhenClosed = false

        let label = NSTextField(labelWithString: "Starting virtual machine…")
        label.font = .systemFont(ofSize: 18, weight: .medium)
        label.alignment = .center
        label.frame = NSRect(x: 20, y: 50, width: 420, height: 28)
        window.contentView?.addSubview(label)
        window.center()
        return window
    }
}
