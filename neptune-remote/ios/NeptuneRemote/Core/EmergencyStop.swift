import Foundation

/// What is actually known about an emergency stop, weakest claim first.
///
/// "Sent" is not on the list. A person deciding whether to run to the wall
/// switch needs to know whether the printer *stopped*, and the honest answers
/// to that are yes, probably, and no.
enum EmergencyStopStatus: Equatable {
    case sending
    /// Nobody acknowledged it. The power switch is the only stop left.
    case failed(APIError?)
    /// Moonraker accepted it, but Klipper was not seen stopping.
    case acknowledged
    /// Klipper itself reports that it is shut down.
    case stopped

    private var rank: Int {
        switch self {
        case .sending: return 0
        case .failed: return 1
        case .acknowledged: return 2
        case .stopped: return 3
        }
    }

    /// Two roads were tried; the better-proven answer is the true one.
    static func stronger(_ a: EmergencyStopStatus, _ b: EmergencyStopStatus) -> EmergencyStopStatus {
        if b.rank > a.rank { return b }
        // Of two failures, keep the one that can say why.
        if case .failed(nil) = a, b.rank == a.rank { return b }
        return a
    }

    var titleKey: String {
        switch self {
        case .sending: return "estop.sending"
        case .failed: return "estop.failed"
        case .acknowledged: return "estop.acknowledged"
        case .stopped: return "estop.stopped"
        }
    }

    var messageKey: String { titleKey + ".message" }
}

/// `POST /api/printer/emergency-stop`
struct EmergencyStopReport: Decodable, Equatable {
    let outcome: String
    let detail: String

    enum CodingKeys: String, CodingKey { case outcome, detail }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        outcome = try container.decodeIfPresent(String.self, forKey: .outcome) ?? ""
        detail = try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
    }

    /// Anything unrecognised counts as a failure: only a word this app knows
    /// may tell someone their printer has stopped.
    var status: EmergencyStopStatus {
        switch outcome {
        case "stopped": return .stopped
        case "acknowledged": return .acknowledged
        default: return .failed(detail.isEmpty ? nil : .moonraker(detail))
        }
    }
}
