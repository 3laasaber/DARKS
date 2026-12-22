import Foundation

/// The guided calibrations.
///
/// Every movement is asked for by name ("move", "accept") and carries the
/// session's revision and an id of its own. The Pi refuses a tap that was
/// decided on an older screen and answers a repeated one without moving twice.
extension BackendClient {

    private struct SessionEnvelope: Decodable { let session: CalibrationSession? }

    func calibrationSession() async throws -> CalibrationSession? {
        try await decode(SessionEnvelope.self, path: "calibration/session").session
    }

    func calibrationReadiness(_ kind: CalibrationSession.Kind) async throws -> CalibrationReadiness {
        try await decode(
            CalibrationReadiness.self,
            path: "calibration/readiness",
            query: [URLQueryItem(name: "kind", value: kind.rawValue)],
            timeout: 25
        )
    }

    func startCalibration(_ kind: CalibrationSession.Kind) async throws -> CalibrationSession {
        struct Payload: Encodable { let kind: String }
        return try await session(
            path: "calibration/session",
            body: try await http.encodeBody(Payload(kind: kind.rawValue)),
            timeout: 30
        )
    }

    /// Parameters an action may carry. Only the ones set are sent.
    struct CalibrationParameters: Encodable, Equatable {
        var supervised: Bool?
        var delta: Double?
        var confirm: Bool?
        var expected: String?
        var profile: String?
        var offsetTrusted: Bool?
        var heater: String?
        var target: Double?

        enum CodingKeys: String, CodingKey {
            case supervised, delta, confirm, expected, profile, heater, target
            case offsetTrusted = "offset_trusted"
        }
    }

    func calibrationAction(
        _ action: String,
        session: CalibrationSession,
        requestID: String,
        parameters: CalibrationParameters
    ) async throws -> CalibrationSession {
        struct Payload: Encodable {
            let session_id: String
            let action: String
            let revision: Int
            let request_id: String
            let params: CalibrationParameters
        }
        return try await self.session(
            path: "calibration/session/action",
            body: try await http.encodeBody(Payload(
                session_id: session.id, action: action, revision: session.revision,
                request_id: requestID, params: parameters
            )),
            timeout: 30
        )
    }

    private func session(path: String, body: Data?, timeout: TimeInterval) async throws -> CalibrationSession {
        let envelope = try await decode(
            SessionEnvelope.self, path: path, method: "POST", body: body, timeout: timeout
        )
        guard let session = envelope.session else { throw APIError.decoding("session") }
        return session
    }

    /// ABORT a manual-probe helper that something else left open.
    func releaseCalibrationHelper() async throws {
        try await raw(path: "calibration/release", method: "POST", timeout: 30)
    }

    // MARK: - Live Z

    func liveZ() async throws -> LiveZ {
        try await decode(LiveZ.self, path: "calibration/live-z")
    }

    func adjustLiveZ(delta: Double, requestID: String) async throws -> LiveZ {
        struct Payload: Encodable { let delta: Double; let request_id: String }
        return try await decode(
            LiveZ.self, path: "calibration/live-z", method: "POST",
            body: try await http.encodeBody(Payload(delta: delta, request_id: requestID)),
            timeout: 60
        )
    }

    func makeLiveZPermanent() async throws -> CalibrationSession {
        try await session(path: "calibration/live-z/permanent", body: nil, timeout: 40)
    }

    // MARK: - Mesh

    func meshReport() async throws -> MeshReport {
        try await decode(MeshReport.self, path: "calibration/mesh")
    }

    func meshProfile(_ action: String, name: String) async throws -> MeshReport {
        struct Payload: Encodable { let action: String; let name: String }
        return try await decode(
            MeshReport.self, path: "calibration/mesh/profile", method: "POST",
            body: try await http.encodeBody(Payload(action: action, name: name)),
            timeout: 30
        )
    }

    func printMesh() async throws -> PrintMeshReport {
        try await decode(PrintMeshReport.self, path: "calibration/print-mesh", timeout: 25)
    }

    func setPrintMesh(_ mode: String) async throws -> PrintMeshReport {
        struct Payload: Encodable { let mode: String }
        return try await decode(
            PrintMeshReport.self, path: "calibration/print-mesh", method: "PUT",
            body: try await http.encodeBody(Payload(mode: mode)), timeout: 25
        )
    }

    // MARK: - Link

    func connectionReport() async throws -> ConnectionReport {
        try await decode(ConnectionReport.self, path: "connection/diagnose", timeout: 30)
    }
}
