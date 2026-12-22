import Foundation

/// A pretend printer for the calibration screens, in demo mode only.
///
/// Reached through `settings.demoMode` and nowhere else, and every calibration
/// screen says "demo" while it is on: these numbers must never be mistaken for
/// a measurement.
@MainActor
final class DemoCalibration {

    private(set) var liveZ = LiveZ(
        offset: 0.05, probeOffset: 1.425, homed: true, printing: false,
        steps: [0.01, 0.025, 0.05, 0.1], limit: 1
    )
    private(set) var meshReport = MeshReport(
        configured: true, active: DemoBed.reading(scale: 1), profiles: [
            .init(name: "default", active: true, mesh: DemoBed.reading(scale: 1)),
            .init(name: "petg", active: false, mesh: DemoBed.reading(scale: 0.7, profile: "petg")),
        ], pending: []
    )
    private(set) var printMesh = PrintMeshReport(
        mode: "adaptive", online: true,
        options: ["off", "saved", "adaptive"].map { .init(mode: $0, problem: "") },
        profile: "default", rangeMM: DemoBed.reading(scale: 1).rangeMM,
        native: .init(klipper: true, excludeObject: true, line: "BED_MESH_CALIBRATE ADAPTIVE=1 ADAPTIVE_MARGIN=5")
    )
    private var screwRound = 0

    // MARK: - Session

    func start(_ kind: CalibrationSession.Kind) -> CalibrationSession {
        screwRound = 0
        var data = CalibrationSession.Payload()
        data.probe = .init(section: "probe", xOffset: -28.5, yOffset: 22, zOffset: 1.425)
        data.bounds = DemoBed.bounds
        switch kind {
        case .screws, .bedScrews:
            data.layout = DemoBed.layout
            data.thread = DemoBed.thread
        case .mesh:
            data.previous = DemoBed.reading(scale: 1.6)
        case .pid:
            data.heaters = DemoBed.heaters
        default: break
        }
        return CalibrationSession(
            id: "demo-\(UUID().uuidString.prefix(6))", kind: kind, actions: Self.actions(kind, "prepare"),
            data: data
        )
    }

    func abort(_ session: CalibrationSession) -> CalibrationSession {
        var next = session
        next.busy = ""
        next.phase = "aborted"
        next.finished = true
        next.actions = []
        next.revision += 1
        return next
    }

    /// Plays one action with a short, visible wait, the way the real one has.
    func act(
        _ action: String,
        _ parameters: BackendClient.CalibrationParameters,
        on session: CalibrationSession,
        show: (CalibrationSession) -> Void
    ) async throws -> CalibrationSession {
        var next = session
        next.supervised = true
        next.error = nil

        func work(_ busy: String, _ seconds: Double) async {
            next.busy = busy
            next.actions = ["abort"]
            next.revision += 1
            show(next)
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            next.busy = ""
            next.revision += 1
        }

        switch (session.kind, action) {
        case (.zOffset, "home"):
            await work("homing", 1.6)
            next.phase = "homed"
        case (.zOffset, "probe"):
            await work("probing", 1.6)
            next.data.zStart = 6.425
            next.data.zMin = -2
            next.data.moves = []
            Self.setHeight(&next, 6.425)
            next.phase = "adjust"
        case (.zOffset, "move"):
            let delta = parameters.delta ?? 0
            await work("moving", 0.35)
            let height = ((next.data.zPosition ?? 0) + delta)
            next.data.lastMove = .init(requested: delta, actual: delta, noChange: false)
            next.data.moves = (next.data.moves ?? []) + [height]
            Self.setHeight(&next, height)
        case (.zOffset, "accept"):
            await work("accepting", 0.6)
            next = Self.reviewing(next, proposed: 1.425 - (next.data.zPosition ?? 0))
        case (.zOffset, "raise"):
            await work("raising", 0.6)
            next.data.raised = true
        case (.screws, "measure"):
            await work("measuring", 2)
            let previous = next.data.measurement
            let measured = DemoBed.measurement(round: screwRound)
            screwRound += 1
            next.data.measurement = measured
            next.data.comparison = previous.map { DemoBed.compare($0, measured) }
            next.data.history = (next.data.history ?? []) + [measured]
            next.data.recheckZOffset = true
            next.phase = "measured"
        case (.bedScrews, "begin"):
            await work("moving", 1.2)
            next.data.currentScrew = 0
            next.data.acceptedScrews = 0
            next.data.screwPass = "adjust"
            next.phase = "adjust"
        case (.bedScrews, _) where action == "screw_ok" || action == "screw_adjusted":
            await work("moving", 0.8)
            let accepted = action == "screw_ok" ? (next.data.acceptedScrews ?? 0) + 1 : 0
            if accepted >= DemoBed.layout.count {
                next.phase = "done"
                next.finished = true
            } else {
                next.data.acceptedScrews = accepted
                next.data.currentScrew = ((next.data.currentScrew ?? 0) + 1) % DemoBed.layout.count
            }
        case (.mesh, "measure"):
            await work("measuring", 2)
            next.data.previous = next.data.mesh ?? next.data.previous
            next.data.mesh = DemoBed.reading(scale: 1)
            next.data.profile = parameters.profile ?? "default"
            next.data.confirmToken = "demo"
            next.phase = "measured"
        case (.pid, "tune"):
            guard let heater = DemoBed.heaters.first(where: { $0.id == parameters.heater }) else {
                throw APIError.keyed(key: "calib.bad_target", detail: "", values: [:])
            }
            next.data.tuning = .init(heater: heater.id, target: parameters.target ?? heater.target)
            await work("tuning", 3)
            next = Self.tuned(next, heater, target: next.data.tuning?.target ?? heater.target)
        case (_, "save"):
            await work("saving", 0.8)
            await work("restarting", 1.4)
            await work("verifying", 0.6)
            next.data.saved = true
            next.data.verified = true
            next.data.loadedValue = next.data.review?.proposed
            next.phase = "done"
            next.finished = true
        case (_, "discard"), (_, "finish"):
            next.phase = "done"
            next.finished = true
            next.data.saved = false
        default:
            throw APIError.keyed(key: "calib.not_now", detail: "", values: [:])
        }
        next.actions = next.finished ? [] : Self.actions(next.kind, next.phase)
        return next
    }

    private static func actions(_ kind: CalibrationSession.Kind, _ phase: String) -> [String] {
        let table: [String: [String]]
        switch kind {
        case .zOffset: table = [
            "prepare": ["home"], "homed": ["probe", "home"],
            "adjust": ["move", "accept"], "review": ["save", "discard", "raise"],
        ]
        case .zApply: table = ["review": ["save", "discard"]]
        case .screws: table = ["prepare": ["measure"], "measured": ["measure", "finish"]]
        case .bedScrews: table = ["prepare": ["begin"], "adjust": ["screw_ok", "screw_adjusted"]]
        case .mesh: table = ["prepare": ["measure"], "measured": ["save", "measure", "discard"]]
        case .pid: table = ["prepare": ["tune"], "review": ["save", "tune", "discard"]]
        }
        return (table[phase] ?? []) + ["abort"]
    }

    private static func tuned(
        _ session: CalibrationSession, _ heater: Heater, target: Double
    ) -> CalibrationSession {
        var next = session
        let old = heater.pid ?? PIDTerms(kp: 20, ki: 1, kd: 100)
        let row = TunedHeater(
            id: heater.id, target: target, old: heater.pid,
            new: PIDTerms(kp: old.kp * 1.11, ki: old.ki * 0.94, kd: old.kd * 1.17), seconds: 214
        )
        next.data.tuning = nil
        next.data.tuned = (next.data.tuned ?? []).filter { $0.id != heater.id } + [row]
        next.data.review = .init(section: heater.id, alsoSaved: [])
        next.data.confirmToken = "demo"
        next.phase = "review"
        return next
    }

    private static func setHeight(_ session: inout CalibrationSession, _ value: Double) {
        let height = (value * 1000).rounded() / 1000
        session.data.zPosition = height
        let sizes: [(size: Double, floor: Double)] = [
            (0.01, -2), (0.025, -2), (0.05, -2), (0.1, -2), (0.5, 1.5), (1.0, 3),
        ]
        session.data.steps = sizes.map { step in
            CalibrationSession.Step(
                size: step.size, approach: step.size >= 0.5,
                down: height - step.size >= step.floor, up: true
            )
        }
    }

    private static func reviewing(_ session: CalibrationSession, proposed: Double) -> CalibrationSession {
        var next = session
        let old = 1.425
        next.data.review = .init(
            section: "probe", old: old, proposed: (proposed * 1000).rounded() / 1000,
            change: ((proposed - old) * 1000).rounded() / 1000,
            largeChange: abs(proposed - old) > 0.5, alsoSaved: []
        )
        next.data.confirmToken = "demo"
        next.phase = "review"
        return next
    }

    #if DEBUG
    /// A session frozen at one step, for screenshots and previews.
    static func moment(_ kind: CalibrationSession.Kind, _ phase: String) -> CalibrationSession {
        var session = CalibrationSession(id: "showcase", kind: kind, phase: phase, actions: actions(kind, phase))
        session.supervised = true
        session.data.bounds = DemoBed.bounds
        session.data.layout = DemoBed.layout
        session.data.thread = DemoBed.thread
        switch kind {
        case .zOffset, .zApply:
            session.data.zStart = 6.425
            session.data.moves = [6.425, 1.425, 0.425, 0.125]
            session.data.lastMove = .init(requested: -0.05, actual: -0.05, noChange: false)
            setHeight(&session, 0.125)
            if phase == "review" { return reviewing(session, proposed: 1.452) }
        case .screws, .bedScrews:
            let before = DemoBed.measurement(round: 0), after = DemoBed.measurement(round: 1)
            session.data.measurement = after
            session.data.comparison = DemoBed.compare(before, after)
        case .mesh:
            session.data.previous = DemoBed.reading(scale: 1.6)
            session.data.mesh = DemoBed.reading(scale: 1)
            session.data.profile = "default"
        case .pid:
            session.data.heaters = DemoBed.heaters
            if phase == "review" { return tuned(session, DemoBed.heaters[0], target: 210) }
        }
        return session
    }
    #endif

    // MARK: - Live Z and mesh

    func nudgeLiveZ(_ delta: Double) -> LiveZ {
        liveZ.offset = (((liveZ.offset ?? 0) + delta) * 1000).rounded() / 1000
        return liveZ
    }

    func applyLiveZ() -> CalibrationSession {
        var session = CalibrationSession(
            id: "demo-live", kind: .zApply, phase: "review", actions: ["save", "discard", "abort"]
        )
        session.data.liveOffset = liveZ.offset
        return Self.reviewing(session, proposed: 1.425 - (liveZ.offset ?? 0))
    }

    func setPrintMesh(_ mode: String) -> PrintMeshReport {
        printMesh.mode = mode
        return printMesh
    }

    func meshProfile(_ action: String, name: String) -> MeshReport {
        switch action {
        case "load":
            for index in meshReport.profiles.indices {
                meshReport.profiles[index].active = meshReport.profiles[index].name == name
            }
            meshReport.active = meshReport.profiles.first { $0.active }?.mesh
        case "remove":
            meshReport.profiles.removeAll { $0.name == name }
        default:
            meshReport.active = nil
            for index in meshReport.profiles.indices { meshReport.profiles[index].active = false }
        }
        return meshReport
    }
}

/// The sample bed the demo measures. No state and no printer.
enum DemoBed {
    static let bounds = BedBounds(minX: 0, maxX: 330, minY: 0, maxY: 330, minZ: -2, maxZ: 400)
    static let thread = ScrewThread(name: "CW-M4", size: "M4", pitchMM: 0.7, clockwiseRaisesBed: true)

    static let heaters = [
        Heater(
            id: "extruder", control: "pid", pid: PIDTerms(kp: 24.522, ki: 1.397, kd: 107.569),
            minTarget: 150, maxTarget: 260, target: 210
        ),
        Heater(
            id: "heater_bed", control: "pid", pid: PIDTerms(kp: 54.027, ki: 0.77, kd: 948.182),
            minTarget: 40, maxTarget: 100, target: 60
        ),
    ]

    private static let corners: [(String, Double, Double)] = [
        ("front left", 30, 30), ("middle left", 30, 165), ("rear left", 30, 300),
        ("rear right", 300, 300), ("middle right", 300, 165), ("front right", 300, 30),
    ]

    static let layout: [BedScrew] = corners.enumerated().map { index, item in
        BedScrew(
            id: "screw\(index + 1)", index: index + 1, name: item.0, named: true,
            x: item.1 + 28.5, y: item.2 - 22, bedX: item.1, bedY: item.2
        )
    }

    static func measurement(round: Int) -> ScrewMeasurement {
        let rounds: [[Int]] = [[0, -9, 24, 75, -14, 4], [0, 3, 7, 12, 2, 0], [0, 1, 2, 3, 1, 0]]
        let minutes = rounds[min(round, rounds.count - 1)]
        let screws = layout.enumerated().map { index, screw -> ScrewReading in
            let signed = minutes[index], size = abs(signed)
            let delta = -Double(signed) / 60 * thread.pitchMM
            return ScrewReading(
                id: screw.id, index: screw.index, name: screw.name, named: true,
                bedX: screw.bedX, bedY: screw.bedY,
                z: 1.42 + delta, deltaMM: delta, isBase: index == 0,
                direction: size == 0 ? "" : (signed > 0 ? "CW" : "CCW"),
                fullTurns: size / 60, minutes: size % 60, totalMinutes: size,
                degrees: size * 6, needsTurn: index != 0 && size >= 6
            )
        }
        let heights = screws.compactMap(\.z)
        let worst = screws.max { $0.totalMinutes < $1.totalMinutes }
        let pending = screws.filter(\.needsTurn).count
        return ScrewMeasurement(
            screws: screws, level: pending == 0, pending: pending,
            spreadMM: (heights.max() ?? 0) - (heights.min() ?? 0),
            worstID: worst?.needsTurn == true ? worst?.id : nil,
            maxMinutes: worst?.totalMinutes ?? 0, toleranceMinutes: 6,
            measuredAt: Date().timeIntervalSince1970
        )
    }

    static func compare(_ before: ScrewMeasurement, _ after: ScrewMeasurement) -> ScrewComparison {
        ScrewComparison(
            spreadBefore: before.spreadMM, spreadAfter: after.spreadMM,
            screws: zip(before.screws, after.screws).filter { !$0.0.isBase }.map { old, new in
                .init(
                    id: new.id, beforeMinutes: old.totalMinutes, afterMinutes: new.totalMinutes,
                    improved: new.totalMinutes < old.totalMinutes,
                    reversed: new.needsTurn && !old.direction.isEmpty && old.direction != new.direction
                )
            }
        )
    }

    /// A plausible bed: one corner high, a shallow dip in the middle.
    static func reading(scale: Double, profile: String = "default") -> MeshReading {
        let count = 7
        let points = (0..<count).map { row in
            (0..<count).map { column -> Double in
                let x = Double(column) / 6 - 0.5, y = Double(row) / 6 - 0.5
                let value = 0.16 * x + 0.1 * y + 0.34 * (x * x + y * y) - 0.06 + 0.05 * sin(x * 7 + y * 4)
                return (value * scale * 1000).rounded() / 1000
            }
        }
        return summarise(points, profile: profile)
    }

    static func summarise(_ points: [[Double]], profile: String) -> MeshReading {
        var low = MeshReading.Extreme(value: .infinity, x: 0, y: 0)
        var high = MeshReading.Extreme(value: -.infinity, x: 0, y: 0)
        let columns = points.first?.count ?? 1
        for (row, line) in points.enumerated() {
            for (column, value) in line.enumerated() {
                let x = 20 + 290 * Double(column) / Double(max(columns - 1, 1))
                let y = 20 + 290 * Double(row) / Double(max(points.count - 1, 1))
                if value < low.value { low = .init(value: value, x: x, y: y) }
                if value > high.value { high = .init(value: value, x: x, y: y) }
            }
        }
        let flat = points.flatMap { $0 }
        let mean = flat.reduce(0, +) / Double(max(flat.count, 1))
        let rms = (flat.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(max(flat.count, 1))).squareRoot()
        return MeshReading(
            profile: profile, points: points, minX: 20, minY: 20, maxX: 310, maxY: 310,
            lowest: low, highest: high, rangeMM: high.value - low.value, meanMM: mean, rmsMM: rms,
            measuredAt: Date().timeIntervalSince1970
        )
    }

    static func readiness(_ kind: CalibrationSession.Kind) -> CalibrationReadiness {
        var ids = ["moonraker", "klipper", "not_printing", "no_other_tool"]
        ids += kind == .pid ? ["heaters", "nozzle_clear"] : ["probe_configured", "probe_open"]
        if kind != .zOffset, kind != .pid { ids.append("section") }
        return CalibrationReadiness(
            ready: true, checks: ids.map { .init(id: $0, state: "ok") },
            probe: .init(section: "probe", xOffset: -28.5, yOffset: 22, zOffset: 1.425),
            screws: layout, thread: thread, bounds: bounds
        )
    }
}
