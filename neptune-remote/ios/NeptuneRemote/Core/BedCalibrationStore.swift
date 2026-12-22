import Foundation

/// The phone's end of a guided calibration.
///
/// The Pi owns the session: it checks, moves, waits and verifies. This store
/// sends one tap at a time and draws the answer, which is why locking the
/// phone or losing Wi-Fi in the middle of a paper test costs nothing - the
/// nozzle stays where it is and the session is still there on the way back.
@MainActor
final class BedCalibrationStore: ObservableObject {

    typealias Kind = CalibrationSession.Kind
    typealias Parameters = BackendClient.CalibrationParameters

    @Published private(set) var session: CalibrationSession?
    @Published private(set) var readiness: [Kind: CalibrationReadiness] = [:]
    @Published private(set) var liveZ: LiveZ?
    @Published private(set) var mesh: MeshReport?
    @Published private(set) var printMesh: PrintMeshReport?

    /// A tap is on its way to the Pi. Buttons are off until it is answered.
    @Published private(set) var isSending = false
    @Published private(set) var isChecking = false
    /// The Pi stopped answering while a session was open. The controls are
    /// off, because nobody can say what a tap would do.
    @Published private(set) var linkLost = false
    @Published var lastError: APIError?

    private let settings: AppSettings
    private let printer: PrinterStore
    private let demo = DemoCalibration()
    private var pollTask: Task<Void, Never>?

    init(settings: AppSettings, printer: PrinterStore) {
        self.settings = settings
        self.printer = printer
        printer.onCalibration = { [weak self] session in self?.apply(session) }
        printer.onBackendConnected = { [weak self] in
            Task { await self?.refresh() }
        }
    }

    /// A session that is still going, whatever screen is open.
    var activeSession: CalibrationSession? {
        guard let session, !session.finished else { return nil }
        return session
    }

    /// Whether the calibration controls may be pressed at all right now.
    var canAct: Bool {
        guard let session else { return !isSending }
        return !isSending && !linkLost && !session.isBusy
    }

    // MARK: - Session

    func refresh() async {
        guard !settings.demoMode else { return }
        do {
            let fresh = try await printer.backend.calibrationSession()
            linkLost = false
            if let fresh { apply(fresh) } else if session != nil { set(nil) }
        } catch {
            noteLoss(APIError.from(error, host: settings.host))
        }
    }

    func apply(_ fresh: CalibrationSession) {
        if let session, !session.isSuperseded(by: fresh) { return }
        linkLost = false
        set(fresh)
    }

    private func set(_ fresh: CalibrationSession?) {
        if session != fresh { session = fresh }
        printer.setCalibrationInProgress(fresh.map { !$0.finished } ?? false)
        watch()
    }

    /// Asks again while a session is open. The socket normally gets there
    /// first; this is for when it does not.
    private func watch() {
        guard !settings.demoMode, activeSession != nil else {
            pollTask?.cancel()
            pollTask = nil
            return
        }
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Quick while the machine moves without a socket to say so,
                // slow when the poll is only a safety net.
                let quick = !self.printer.backendConnected || self.session?.isBusy == true
                try? await Task.sleep(nanoseconds: quick ? 1_500_000_000 : 6_000_000_000)
                guard !Task.isCancelled, self.activeSession != nil else { return }
                await self.refresh()
            }
        }
    }

    private func noteLoss(_ error: APIError) {
        guard activeSession != nil else { return }
        if error.isTransportFailure || error == .outcomeUnknown { linkLost = true }
    }

    @discardableResult
    func start(_ kind: Kind) async -> Bool {
        await deliver {
            if settings.demoMode {
                set(demo.start(kind))
                return
            }
            apply(try await printer.backend.startCalibration(kind))
        }
    }

    /// Sends one action, once.
    ///
    /// No answer is not "try again": the session is re-read instead, and what
    /// the printer did - or did not do - is on screen from its own mouth.
    @discardableResult
    func act(_ action: String, _ parameters: Parameters = Parameters()) async -> Bool {
        guard let session = activeSession, session.allows(action) else { return false }
        return await deliver {
            if settings.demoMode {
                set(try await demo.act(action, parameters, on: session) { self.set($0) })
                return
            }
            apply(try await printer.backend.calibrationAction(
                action, session: session, requestID: UUID().uuidString, parameters: parameters
            ))
        }
    }

    /// Abort goes past the "one at a time" gate: it is the one button that
    /// has to work while something else is running.
    func abort() async {
        guard let session = activeSession else { return }
        if settings.demoMode {
            set(demo.abort(session))
            return
        }
        do {
            apply(try await printer.backend.calibrationAction(
                "abort", session: session, requestID: UUID().uuidString, parameters: Parameters()
            ))
            lastError = nil
        } catch {
            await failed(error)
        }
    }

    /// Forgets a finished session, so the screen starts from the beginning.
    func dismissFinished() {
        guard session?.finished == true else { return }
        set(nil)
    }

    @discardableResult
    private func deliver(_ operation: () async throws -> Void) async -> Bool {
        guard !isSending else { return false }
        isSending = true
        defer { isSending = false }
        do {
            try await operation()
            lastError = nil
            return true
        } catch {
            await failed(error)
            return false
        }
    }

    private func failed(_ error: Error) async {
        let apiError = APIError.from(error, host: settings.host)
        lastError = apiError
        Haptics.warning()
        noteLoss(apiError)
        // A stale tap, a lost answer, a session closed from Mainsail: in every
        // case the cure is to look at the truth again.
        if !settings.demoMode { await refresh() }
    }

    // MARK: - Readiness

    func check(_ kind: Kind) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        if settings.demoMode {
            readiness[kind] = DemoBed.readiness(kind)
            return
        }
        do {
            readiness[kind] = try await printer.backend.calibrationReadiness(kind)
            lastError = nil
        } catch {
            readiness[kind] = nil
            lastError = APIError.from(error, host: settings.host)
        }
    }

    /// Closes a manual-probe helper left open by another client or a crash.
    func releaseHelper(then kind: Kind) async {
        guard !settings.demoMode else { return }
        if await deliver({ try await printer.backend.releaseCalibrationHelper() }) {
            await check(kind)
        }
    }

    // MARK: - Live Z

    func loadLiveZ() async {
        if settings.demoMode {
            liveZ = demo.liveZ
            return
        }
        do {
            liveZ = try await printer.backend.liveZ()
        } catch {
            liveZ = nil
            lastError = APIError.from(error, host: settings.host)
        }
    }

    func adjustLiveZ(_ delta: Double) async {
        await deliver {
            if settings.demoMode {
                liveZ = demo.nudgeLiveZ(delta)
                return
            }
            liveZ = try await printer.backend.adjustLiveZ(delta: delta, requestID: UUID().uuidString)
        }
    }

    /// Proposes the live offset as the saved one. Writes nothing by itself:
    /// it opens the same review the paper test ends in.
    @discardableResult
    func makeLiveZPermanent() async -> Bool {
        await deliver {
            if settings.demoMode {
                set(demo.applyLiveZ())
                return
            }
            apply(try await printer.backend.makeLiveZPermanent())
        }
    }

    // MARK: - Mesh

    func loadMesh() async {
        if settings.demoMode {
            mesh = demo.meshReport
            return
        }
        do {
            mesh = try await printer.backend.meshReport()
        } catch {
            mesh = nil
            lastError = APIError.from(error, host: settings.host)
        }
    }

    func meshProfile(_ action: String, name: String = "") async {
        await deliver {
            if settings.demoMode {
                mesh = demo.meshProfile(action, name: name)
                return
            }
            mesh = try await printer.backend.meshProfile(action, name: name)
        }
    }

    /// An older Pi has no such setting, so its absence hides the card and is
    /// not an error on a screen that otherwise works.
    func loadPrintMesh() async {
        if settings.demoMode {
            printMesh = demo.printMesh
            return
        }
        printMesh = try? await printer.backend.printMesh()
    }

    func setPrintMesh(_ mode: String) async {
        await deliver {
            if settings.demoMode {
                printMesh = demo.setPrintMesh(mode)
                return
            }
            printMesh = try await printer.backend.setPrintMesh(mode)
        }
    }

    #if DEBUG
    /// Screenshot mode: jump to a particular moment. See `Showcase`.
    func showcase(_ session: CalibrationSession) {
        guard settings.demoMode else { return }
        set(session)
    }
    #endif
}
