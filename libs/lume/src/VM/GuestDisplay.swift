import CoreGraphics
import Foundation

/// A size of the guest's display: its pixels and their density, from which a
/// macOS guest takes whether it draws at 2x.
struct GuestDisplaySize: Equatable, Sendable, CustomStringConvertible {
    /// The density every macOS VM is configured with
    /// (`DarwinVirtualizationService.createConfiguration`): the guest draws
    /// at 2x.
    static let retinaPixelsPerInch = 220
    /// A density at which a macOS guest draws at 1x.
    static let plainPixelsPerInch = 72

    var width: Int
    var height: Int
    var pixelsPerInch: Int

    var description: String { "\(width)x\(height) at \(pixelsPerInch) ppi" }

    /// The display as the VM's configuration has it.
    static func configured(_ resolution: VMDisplayResolution, macOS: Bool) -> GuestDisplaySize {
        GuestDisplaySize(
            width: resolution.width, height: resolution.height,
            pixelsPerInch: macOS ? retinaPixelsPerInch : plainPixelsPerInch)
    }

    /// The most pixels a guest draws at 2x for a screen that is 1x itself.
    static let mostRetinaPixels: CGFloat = 5120 * 2880

    /// The guest display that fills an area of `points` (a full-screen
    /// window's content) on a screen of backing `scale`:
    /// a macOS guest at the screen's own scale. While the Mac has a Retina
    /// screen besides (`retinaElsewhere`) a 1x screen is covered at 2x too,
    /// scaled down by the view: the guest has this one display, and its apps
    /// that are projected on the Retina screen would turn blurry at 1x. Not
    /// past `mostRetinaPixels`. Another guest is not told a density, so it
    /// gets the screen's points as pixels: at a Retina screen's pixels
    /// everything in it would be half as large. Nil for a size that makes no
    /// sense.
    static func covering(
        points: CGSize, scale: CGFloat, retinaElsewhere: Bool = false, macOS: Bool
    ) -> GuestDisplaySize? {
        guard points.width.isFinite, points.height.isFinite, scale.isFinite,
            points.width >= 1, points.height >= 1, scale > 0
        else { return nil }
        let keepsRetina =
            retinaElsewhere && points.width * points.height * 4 <= mostRetinaPixels
        let retina = macOS && (scale >= 2 || keepsRetina)
        let factor = retina ? max(scale, 2) : 1
        return GuestDisplaySize(
            width: Int((points.width * factor).rounded()),
            height: Int((points.height * factor).rounded()),
            pixelsPerInch: retina ? retinaPixelsPerInch : plainPixelsPerInch)
    }
}

/// Changes the running guest's display (Virtualization.framework gives a
/// guest one display at most, so it is that one that takes a screen's size)
/// and says which size its pictures have.
///
/// The framework hands a new size to the guest, which may ignore it without
/// an error; it says when pictures of the size asked for last arrive
/// (`arrived`). Without them within `timeout` the guest is given back the
/// size it had. The next request is made all the same: a guest that is
/// still starting, or whose display sleeps, answers later.
@MainActor
final class GuestDisplayController {
    /// The size the VM was configured with.
    let base: GuestDisplaySize
    let macOS: Bool
    /// The size of the pictures that arrive.
    private(set) var current: GuestDisplaySize
    /// A request's pictures are still to come.
    private(set) var waiting = false
    /// Pictures of another size arrive.
    var onChange: ((GuestDisplaySize) -> Void)?

    private let name: String
    private let timeout: TimeInterval
    private let reconfigure: @MainActor (GuestDisplaySize) async throws -> Void
    /// The size asked for last.
    private var asked: GuestDisplaySize
    /// The size the viewer wants, asked for unless the VM is being saved.
    private var wanted: GuestDisplaySize
    private var saving = false
    private var stopped = false
    /// Counts what was asked: an answer or a time limit is that of the last.
    private var generation = 0
    /// The requests, one after another in the order they were made.
    private var sending: Task<Void, Never>?
    private var limit: Task<Void, Never>?

    init(
        base: GuestDisplaySize, macOS: Bool, name: String, timeout: TimeInterval = 5,
        reconfigure: @escaping @MainActor (GuestDisplaySize) async throws -> Void
    ) {
        self.base = base
        self.macOS = macOS
        self.name = name
        self.timeout = timeout
        self.reconfigure = reconfigure
        current = base
        asked = base
        wanted = base
    }

    /// Has the guest's display fill an area of `points` at backing `scale`.
    func cover(points: CGSize, scale: CGFloat, retinaElsewhere: Bool = false) {
        guard let size = GuestDisplaySize.covering(
                points: points, scale: scale, retinaElsewhere: retinaElsewhere, macOS: macOS)
        else { return }
        want(size)
    }

    /// Gives the guest back the size it was configured with.
    func restore() {
        want(base)
    }

    /// (while the VM is being saved the guest keeps the configured size)
    private func want(_ size: GuestDisplaySize) {
        wanted = size
        if !saving { ask(size) }
    }

    /// Gives the configured size back and waits for its pictures, at most
    /// `timeout`; whether the guest has that size then. Before the VM's
    /// state is saved, which is restored into a VM of the configured size:
    /// the guest keeps it until `resume`, whatever the viewer wants.
    func restoreAndWait() async -> Bool {
        saving = true
        // (asked before, and not answered in time: asked again)
        if current != base, !waiting { asked = current }
        ask(base)
        // (the time limit of the request ends the wait)
        while waiting, !stopped, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return current == base && !waiting
    }

    /// The VM was not saved and goes on: the guest gets the size the viewer
    /// wants again.
    func resume() {
        guard saving else { return }
        saving = false
        ask(wanted)
    }

    /// Pictures of `pixels` arrive: the framework is done with a request.
    func arrived(_ pixels: CGSize) {
        // (an earlier request's: the one that counts is still to come)
        guard !stopped, Int(pixels.width) == asked.width, Int(pixels.height) == asked.height
        else { return }
        // (also of the size there was: a request in between was taken back,
        // and a view attached meanwhile may have been laid out for it)
        guard waiting || current != asked else { return }
        generation += 1
        limit?.cancel()
        limit = nil
        waiting = false
        current = asked
        Logger.info("The guest display changed", metadata: ["vm": name, "size": "\(current)"])
        onChange?(current)
    }

    /// The VM is going away: nothing is asked or reported any more.
    func stop() {
        generation += 1
        stopped = true
        waiting = false
        limit?.cancel()
        limit = nil
        sending?.cancel()
        sending = nil
        onChange = nil
    }

    private func ask(_ size: GuestDisplaySize) {
        guard !stopped, size != asked else { return }
        asked = size
        waiting = true
        generation += 1
        let mine = generation
        limit?.cancel()
        Logger.info(
            "Asking the guest for another display size",
            metadata: ["vm": name, "from": "\(current)", "to": "\(size)"])
        send(size) { [weak self] error in
            guard let self, self.generation == mine else { return }
            if let error {
                self.refused(size, why: error.localizedDescription)
                return
            }
            self.limit = Task { [weak self, timeout = self.timeout] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled, let self, self.generation == mine else { return }
                self.refused(size, why: "no picture of that size within \(timeout) s")
            }
        }
    }

    private func send(
        _ size: GuestDisplaySize, then done: @escaping @MainActor (Error?) -> Void
    ) {
        let before = sending
        sending = Task { [reconfigure] in
            await before?.value
            guard !Task.isCancelled else { return }
            do {
                try await reconfigure(size)
                done(nil)
            } catch {
                done(error)
            }
        }
    }

    /// The guest did not take `size`: back to the one its pictures have, so
    /// that asking for `size` again is a new request. The configured size is
    /// only logged: it is what the guest is to have.
    private func refused(_ size: GuestDisplaySize, why: String) {
        Logger.error(
            "The guest did not take the display size",
            metadata: ["vm": name, "size": "\(size)", "reason": why])
        waiting = false
        guard size != base else { return }
        asked = current
        generation += 1
        send(current) { _ in }
    }
}
