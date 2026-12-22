import Foundation

/// A calibration in progress on the Pi, exactly as the Pi reports it.
///
/// The phone draws this and nothing else. It never works out for itself what
/// the printer must have done: the height, the finished screws and the saved
/// value all come back from Klipper's own status through here.
struct CalibrationSession: Decodable, Equatable, Identifiable {

    enum Kind: String, CaseIterable, Identifiable, Hashable {
        case screws
        case bedScrews = "bed_screws"
        case zOffset = "z_offset"
        case mesh
        /// The live Z offset on its way to becoming the saved one.
        case zApply = "z_apply"
        /// The heaters. Heats and moves nothing.
        case pid

        var id: String { rawValue }
        var titleKey: String { "calib.kind.\(rawValue)" }
        var subtitleKey: String { "calib.kind.\(rawValue).subtitle" }
        var icon: String {
            switch self {
            case .screws: return "dial.medium"
            case .bedScrews: return "doc.plaintext"
            case .zOffset, .zApply: return "ruler"
            case .mesh: return "square.grid.3x3.topleft.filled"
            case .pid: return "thermometer.medium"
            }
        }
    }

    struct Failure: Decodable, Equatable {
        let key: String
        let detail: String

        var error: APIError { .keyed(key: key, detail: detail, values: [:]) }

        enum CodingKeys: String, CodingKey { case key, detail }

        init(key: String, detail: String = "") {
            self.key = key
            self.detail = detail
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            key = try container.decodeIfPresent(String.self, forKey: .key) ?? ""
            detail = try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
        }
    }

    var id: String
    var kind: Kind
    /// prepare, homed, adjust, review, measured, done, aborted, failed
    var phase: String
    /// What the machine is doing right now; empty when it is standing still.
    var busy: String
    /// Quoted back with every action, so a tap on an old screen is refused.
    var revision: Int
    var supervised: Bool
    var finished: Bool
    var abortRequested: Bool
    var error: Failure?
    /// What may be done now. The buttons are drawn from this list, never from
    /// a guess about which step comes next.
    var actions: [String]
    var data: Payload
    var startedAt: Double

    var isBusy: Bool { !busy.isEmpty }
    func allows(_ action: String) -> Bool { actions.contains(action) }

    enum CodingKeys: String, CodingKey {
        case id, kind, phase, busy, revision, supervised, finished, error, actions, data
        case abortRequested = "abort_requested"
        case startedAt = "started_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        let rawKind = try container.decode(String.self, forKey: .kind)
        guard let kind = Kind(rawValue: rawKind) else {
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: container, debugDescription: "unknown session kind \(rawKind)"
            )
        }
        self.kind = kind
        phase = try container.decodeIfPresent(String.self, forKey: .phase) ?? "prepare"
        busy = try container.decodeIfPresent(String.self, forKey: .busy) ?? ""
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        supervised = try container.decodeIfPresent(Bool.self, forKey: .supervised) ?? false
        finished = try container.decodeIfPresent(Bool.self, forKey: .finished) ?? false
        abortRequested = try container.decodeIfPresent(Bool.self, forKey: .abortRequested) ?? false
        error = try container.decodeIfPresent(Failure.self, forKey: .error)
        actions = try container.decodeIfPresent([String].self, forKey: .actions) ?? []
        data = try container.decodeIfPresent(Payload.self, forKey: .data) ?? Payload()
        startedAt = try container.decodeIfPresent(Double.self, forKey: .startedAt) ?? 0
    }

    /// For demo mode and tests.
    init(id: String, kind: Kind, phase: String = "prepare", actions: [String], data: Payload = Payload()) {
        self.id = id
        self.kind = kind
        self.phase = phase
        busy = ""
        revision = 1
        supervised = false
        finished = false
        abortRequested = false
        self.actions = actions
        self.data = data
        startedAt = Date().timeIntervalSince1970
    }

    /// Whether `other` is newer news about the same thing.
    ///
    /// The socket and a reply to a request race each other. Without this the
    /// slower one would put the previous height back on screen.
    func isSuperseded(by other: CalibrationSession) -> Bool {
        if other.id == id { return other.revision >= revision }
        return other.startedAt >= startedAt
    }
}

// MARK: - Payload

extension CalibrationSession {
    /// Everything a session can carry. Each kind fills in its own part.
    struct Payload: Decodable, Equatable {
        // Z offset
        var probe: ProbeInfo?
        var zPosition: Double?
        var zStart: Double?
        var zMin: Double?
        var zLower: Double?
        var zUpper: Double?
        var travelDown: Double?
        var moves: [Double]?
        var lastMove: LastMove?
        var steps: [Step]?
        // Saving
        var review: Review?
        var confirmToken: String?
        var backupID: String?
        var loadedValue: Double?
        var saved: Bool?
        var verified: Bool?
        var leftPending: [String]?
        var connectionLost: Bool?
        var raised: Bool?
        var liveOffset: Double?
        // Screws
        var layout: [BedScrew]?
        var thread: ScrewThread?
        var measurement: ScrewMeasurement?
        var comparison: ScrewComparison?
        var history: [ScrewMeasurement]?
        var recheckZOffset: Bool?
        var bounds: BedBounds?
        var currentScrew: Int?
        var acceptedScrews: Int?
        var screwPass: String?
        // Mesh
        var mesh: MeshReading?
        var previous: MeshReading?
        var profile: String?
        // Heaters
        var heaters: [Heater]?
        /// The test running now; nil between tests.
        var tuning: Tuning?
        var tuned: [TunedHeater]?

        enum CodingKeys: String, CodingKey {
            case heaters, tuning, tuned
            case probe, moves, steps, review, saved, verified, raised, layout, thread
            case measurement, comparison, history, bounds, mesh, previous, profile
            case zPosition = "z_position"
            case zStart = "z_start"
            case zMin = "z_min"
            case zLower = "z_lower"
            case zUpper = "z_upper"
            case travelDown = "travel_down"
            case lastMove = "last_move"
            case confirmToken = "confirm_token"
            case backupID = "backup_id"
            case loadedValue = "loaded_value"
            case leftPending = "left_pending"
            case connectionLost = "connection_lost"
            case liveOffset = "live_offset"
            case recheckZOffset = "recheck_z_offset"
            case currentScrew = "current_screw"
            case acceptedScrews = "accepted_screws"
            case screwPass = "screw_pass"
        }
    }

    struct ProbeInfo: Decodable, Equatable {
        var section: String
        var xOffset: Double?
        var yOffset: Double?
        var zOffset: Double?

        enum CodingKeys: String, CodingKey {
            case section
            case xOffset = "x_offset"
            case yOffset = "y_offset"
            case zOffset = "z_offset"
        }
    }

    struct LastMove: Decodable, Equatable {
        var requested: Double
        var actual: Double
        var noChange: Bool

        enum CodingKeys: String, CodingKey {
            case requested, actual
            case noChange = "no_change"
        }
    }

    /// One step size, and whether the Pi would allow it from here.
    struct Step: Decodable, Equatable, Identifiable {
        var size: Double
        var approach: Bool
        var down: Bool
        var up: Bool
        var id: Double { size }
    }

    struct Review: Decodable, Equatable {
        var section: String
        var old: Double?
        var proposed: Double?
        var change: Double?
        var largeChange: Bool?
        var alsoSaved: [String]?

        enum CodingKeys: String, CodingKey {
            case section, old, proposed, change
            case largeChange = "large_change"
            case alsoSaved = "also_saved"
        }
    }
}

// MARK: - Heaters

struct PIDTerms: Decodable, Equatable {
    var kp: Double
    var ki: Double
    var kd: Double
}

/// A heater Klipper can tune, and what it may safely be tuned at.
struct Heater: Decodable, Equatable, Identifiable {
    var id: String
    /// "pid", or "watermark": simply on and off.
    var control: String
    var pid: PIDTerms?
    var minTarget: Double
    var maxTarget: Double
    var target: Double

    var titleKey: String { "calib.heater.\(id)" }

    enum CodingKeys: String, CodingKey {
        case id, control, pid, target
        case minTarget = "min_target"
        case maxTarget = "max_target"
    }
}

struct Tuning: Decodable, Equatable {
    var heater: String
    var target: Double
}

struct TunedHeater: Decodable, Equatable, Identifiable {
    var id: String
    var target: Double
    /// Nil when the heater was only switched on and off until now.
    var old: PIDTerms?
    var new: PIDTerms
    var seconds: Double?

    var titleKey: String { "calib.heater.\(id)" }
}

// MARK: - Bed geometry

struct BedBounds: Decodable, Equatable {
    var minX: Double?
    var maxX: Double?
    var minY: Double?
    var maxY: Double?
    var minZ: Double?
    var maxZ: Double?

    enum CodingKeys: String, CodingKey {
        case minX = "min_x", maxX = "max_x", minY = "min_y"
        case maxY = "max_y", minZ = "min_z", maxZ = "max_z"
    }
}

/// A bed screw from printer.cfg. `bedX`/`bedY` is where the screw itself is;
/// `x`/`y` is where the nozzle goes to put the probe over it.
struct BedScrew: Decodable, Equatable, Identifiable {
    var id: String
    var index: Int
    var name: String
    /// False when printer.cfg has no `screwN_name` and Klipper made one up.
    var named: Bool
    var x: Double
    var y: Double
    var bedX: Double
    var bedY: Double

    enum CodingKeys: String, CodingKey {
        case id, index, name, named, x, y
        case bedX = "bed_x"
        case bedY = "bed_y"
    }
}

struct ScrewThread: Decodable, Equatable {
    var name: String
    var size: String
    var pitchMM: Double
    var clockwiseRaisesBed: Bool

    enum CodingKeys: String, CodingKey {
        case name, size
        case pitchMM = "pitch_mm"
        case clockwiseRaisesBed = "clockwise_raises_bed"
    }
}

/// One screw's result from `SCREWS_TILT_CALCULATE`.
struct ScrewReading: Decodable, Equatable, Identifiable {
    var id: String
    var index: Int
    var name: String
    var named: Bool
    var bedX: Double
    var bedY: Double
    var z: Double?
    /// Positive when the bed is higher here than at the reference screw.
    var deltaMM: Double?
    var isBase: Bool
    /// "CW", "CCW", or empty when there is nothing to turn.
    var direction: String
    var fullTurns: Int
    var minutes: Int
    var totalMinutes: Int
    var degrees: Int
    var needsTurn: Bool

    var isClockwise: Bool { direction == "CW" }
    /// The bed stands higher here than at the reference, so the knob is
    /// tightened. Read from the height itself, not from the arrow.
    var isHigh: Bool { (deltaMM ?? 0) > 0 }

    enum CodingKeys: String, CodingKey {
        case id, index, name, named, z, direction, minutes, degrees
        case bedX = "bed_x"
        case bedY = "bed_y"
        case deltaMM = "delta_mm"
        case isBase = "is_base"
        case fullTurns = "full_turns"
        case totalMinutes = "total_minutes"
        case needsTurn = "needs_turn"
    }
}

struct ScrewMeasurement: Decodable, Equatable {
    var screws: [ScrewReading]
    var level: Bool
    var pending: Int
    var spreadMM: Double?
    var worstID: String?
    var maxMinutes: Int
    var toleranceMinutes: Int
    var measuredAt: Double?

    enum CodingKeys: String, CodingKey {
        case screws, level, pending
        case spreadMM = "spread_mm"
        case worstID = "worst_id"
        case maxMinutes = "max_minutes"
        case toleranceMinutes = "tolerance_minutes"
        case measuredAt = "measured_at"
    }
}

struct ScrewComparison: Decodable, Equatable {
    struct Row: Decodable, Equatable, Identifiable {
        var id: String
        var beforeMinutes: Int
        var afterMinutes: Int
        var improved: Bool
        /// Turned past level: the arrow now points the other way.
        var reversed: Bool

        enum CodingKeys: String, CodingKey {
            case id, improved, reversed
            case beforeMinutes = "before_minutes"
            case afterMinutes = "after_minutes"
        }
    }

    var spreadBefore: Double?
    var spreadAfter: Double?
    var screws: [Row]

    enum CodingKeys: String, CodingKey {
        case screws
        case spreadBefore = "spread_before"
        case spreadAfter = "spread_after"
    }
}

// MARK: - Mesh

/// Probed heights. Row 0 is the front of the bed, column 0 the left.
struct MeshReading: Decodable, Equatable {
    struct Extreme: Decodable, Equatable {
        var value: Double
        var x: Double
        var y: Double
    }

    var profile: String
    var points: [[Double]]
    var minX: Double
    var minY: Double
    var maxX: Double
    var maxY: Double
    var lowest: Extreme
    var highest: Extreme
    var rangeMM: Double
    var meanMM: Double
    var rmsMM: Double
    var measuredAt: Double?

    var rows: Int { points.count }
    var columns: Int { points.first?.count ?? 0 }

    /// Where a probed point is on the bed.
    func position(row: Int, column: Int) -> (x: Double, y: Double) {
        let stepX = columns > 1 ? (maxX - minX) / Double(columns - 1) : 0
        let stepY = rows > 1 ? (maxY - minY) / Double(rows - 1) : 0
        return (minX + Double(column) * stepX, minY + Double(row) * stepY)
    }

    /// 0 at the lowest point, 1 at the highest. A perfectly flat bed is 0.5
    /// everywhere rather than a division by zero.
    func fraction(_ value: Double) -> Double {
        let span = highest.value - lowest.value
        guard span > 0.0001 else { return 0.5 }
        return min(max((value - lowest.value) / span, 0), 1)
    }

    enum CodingKeys: String, CodingKey {
        case profile, points, lowest, highest
        case minX = "min_x", minY = "min_y", maxX = "max_x", maxY = "max_y"
        case rangeMM = "range_mm"
        case meanMM = "mean_mm"
        case rmsMM = "rms_mm"
        case measuredAt = "measured_at"
    }
}

struct MeshReport: Decodable, Equatable {
    struct Profile: Decodable, Equatable, Identifiable {
        var name: String
        var active: Bool
        var mesh: MeshReading?
        var id: String { name }
    }

    var configured: Bool
    var active: MeshReading?
    var profiles: [Profile]
    /// Mesh sections changed in memory and not yet written by SAVE_CONFIG.
    var pending: [String]
}

/// Which mesh the files sliced on the Pi use, and what stands in the way of
/// each choice on this printer.
struct PrintMeshReport: Decodable, Equatable {
    struct Option: Decodable, Equatable, Identifiable {
        var mode: String
        /// Empty when the choice is possible.
        var problem: String
        var id: String { mode }
    }

    /// Klipper's own ADAPTIVE=1, for files sliced somewhere else.
    struct Native: Decodable, Equatable {
        var klipper: Bool
        var excludeObject: Bool
        var line: String

        enum CodingKeys: String, CodingKey {
            case klipper, line
            case excludeObject = "exclude_object"
        }
    }

    var mode: String
    /// False when Klipper could not be asked, and then the rest is missing.
    var online: Bool
    var options: [Option]
    var profile: String?
    var rangeMM: Double?
    var native: Native?

    func problem(for mode: String) -> String { options.first { $0.mode == mode }?.problem ?? "" }

    enum CodingKeys: String, CodingKey {
        case mode, online, options, profile, native
        case rangeMM = "range_mm"
    }
}

/// What happened to one sliced file.
struct PrintMeshOutcome: Decodable, Equatable {
    var mode: String
    var applied: Bool
    var reason: String
    /// Left, front, right, back.
    var area: [Double]?
    var points: [Int]?

    var summary: String {
        guard applied else { return L.t("print_mesh.\(reason)") }
        guard mode == "adaptive", let area, area.count == 4, let points, points.count == 2 else {
            return L.t("print_mesh.applied.saved")
        }
        return L.t(
            "print_mesh.applied.adaptive",
            Readout.isolated(String(format: "%.0f × %.0f", area[2] - area[0], area[3] - area[1])),
            Readout.isolated("\(points[0]) × \(points[1])")
        )
    }
}

// MARK: - Readiness, live Z, link

struct CalibrationReadiness: Decodable, Equatable {
    struct Check: Decodable, Equatable, Identifiable {
        var id: String
        /// ok, warn, fail. Only `fail` stops anything.
        var state: String
        var values: [String: ConfigValue]

        var isFailure: Bool { state == "fail" }

        init(id: String, state: String, values: [String: ConfigValue] = [:]) {
            self.id = id
            self.state = state
            self.values = values
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            state = try container.decodeIfPresent(String.self, forKey: .state) ?? "fail"
            values = try container.decodeIfPresent([String: ConfigValue].self, forKey: .values) ?? [:]
        }

        enum CodingKeys: String, CodingKey { case id, state, values }
    }

    var ready: Bool
    var checks: [Check]
    var probe: CalibrationSession.ProbeInfo?
    var screws: [BedScrew]?
    var thread: ScrewThread?
    var bounds: BedBounds?
}

/// The temporary Z adjustment, next to the saved one it is not.
struct LiveZ: Decodable, Equatable {
    var offset: Double?
    var probeOffset: Double?
    var homed: Bool
    var printing: Bool
    var steps: [Double]
    var limit: Double

    enum CodingKeys: String, CodingKey {
        case offset, homed, printing, steps, limit
        case probeOffset = "probe_offset"
    }
}

/// The Pi's walk along its own side of the chain, one link at a time.
struct ConnectionReport: Decodable, Equatable {
    struct Step: Decodable, Equatable, Identifiable {
        var id: String
        var state: String
        var values: [String: ConfigValue]

        var isOK: Bool { state == "ok" }
    }

    var verdict: String
    var ok: Bool
    var url: String
    /// The address is the Pi talking to itself, which is why a phone could
    /// never reach it and never has to.
    var isLoopback: Bool
    var hasAPIKey: Bool
    var steps: [Step]

    var verdictKey: String { "diagnose.\(verdict)" }

    enum CodingKeys: String, CodingKey {
        case verdict, ok, url, steps
        case isLoopback = "is_loopback"
        case hasAPIKey = "has_api_key"
    }
}
