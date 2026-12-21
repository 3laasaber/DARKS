import Foundation

/// Direct Moonraker REST client.
///
/// Endpoints follow https://moonraker.readthedocs.io/en/latest/web_api/ exactly.
actor MoonrakerClient {
    private var config: ConnectionConfig
    private var apiKey: String
    private let http: HTTPClient
    /// For G-code. Moonraker answers when the script has *finished*, and a
    /// G28 or a mesh takes minutes: a short timeout here is what used to turn
    /// a moving printer into "unreachable".
    private let commandHTTP: HTTPClient
    /// Its own connections, so an emergency stop never waits behind a G28 or
    /// a file upload for a free slot.
    private let emergencyHTTP: HTTPClient

    static let commandTimeout: TimeInterval = 3600

    init(
        config: ConnectionConfig,
        apiKey: String = "",
        http: HTTPClient = HTTPClient(),
        commandHTTP: HTTPClient? = nil,
        emergencyHTTP: HTTPClient? = nil
    ) {
        self.config = config
        self.apiKey = apiKey
        self.http = http
        self.commandHTTP = commandHTTP
            ?? HTTPClient(timeout: Self.commandTimeout, resourceTimeout: Self.commandTimeout + 60)
        self.emergencyHTTP = emergencyHTTP ?? HTTPClient(timeout: 5, resourceTimeout: 6)
    }

    /// Whichever candidate answered last. Sticky, so the whole session does not
    /// pay the cost of probing the nginx vhost before every single request.
    private var resolvedBase: URL?

    func update(config: ConnectionConfig, apiKey: String) {
        self.config = config
        self.apiKey = apiKey
        resolvedBase = nil
    }

    /// The endpoint currently in use: the resolved one once something has
    /// answered, the configured one before that.
    var baseURL: URL? { resolvedBase ?? config.moonrakerBaseURL }

    /// `true` when requests are going to Moonraker's own port rather than
    /// through the nginx vhost. Surfaced in diagnostics so a broken proxy is
    /// visible rather than merely worked around.
    var isUsingDirectPort: Bool {
        guard let resolvedBase else { return false }
        return resolvedBase.port == ConnectionConfig.directMoonrakerPort
    }

    private var headers: [String: String] {
        apiKey.isEmpty ? [:] : ["X-Api-Key": apiKey]
    }

    private func url(_ path: String) throws -> URL {
        guard let base = baseURL else { throw APIError.notConfigured }
        return base.appendingPathComponent(path)
    }

    // MARK: - Endpoint resolution

    /// Probes the configured Moonraker endpoint and then the direct daemon port,
    /// returning the server info from whichever answers first.
    ///
    /// Only transport-level failures move on to the next candidate. An HTTP
    /// answer - including 401 - means we found Moonraker, and retrying on
    /// another port would just turn a precise error into a vague one.
    @discardableResult
    func resolveBase() async throws -> MoonrakerServerInfo {
        var firstError: Error?

        for candidate in config.moonrakerBaseURLCandidates {
            do {
                let info = try await http.decode(
                    MoonrakerEnvelope<MoonrakerServerInfo>.self,
                    from: HTTPClient.Request(
                        url: candidate.appendingPathComponent("server/info"),
                        headers: headers,
                        timeout: 8
                    )
                ).result
                resolvedBase = candidate
                return info
            } catch let error as APIError where error.isTransportFailure {
                firstError = firstError ?? error
                continue
            } catch {
                // Moonraker answered; this candidate is the right one.
                resolvedBase = candidate
                throw error
            }
        }

        resolvedBase = nil
        throw firstError ?? APIError.cannotConnect(config.host)
    }

    private func request(
        _ path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = nil,
        timeout: TimeInterval? = nil
    ) throws -> HTTPClient.Request {
        HTTPClient.Request(
            url: try url(path),
            method: method,
            query: query,
            headers: headers,
            body: body,
            contentType: contentType,
            timeout: timeout
        )
    }

    // MARK: - Server / printer info

    func serverInfo() async throws -> MoonrakerServerInfo {
        // Before anything has answered, and again after a transport failure
        // cleared the cache, this also picks the endpoint for every later call.
        guard resolvedBase != nil else { return try await resolveBase() }
        do {
            return try await http.decode(
                MoonrakerEnvelope<MoonrakerServerInfo>.self,
                from: try request("server/info")
            ).result
        } catch let error as APIError where error.isTransportFailure {
            // The endpoint that used to work has gone away - nginx restarted,
            // the Pi rebooted. Re-probe rather than failing for the session.
            resolvedBase = nil
            return try await resolveBase()
        }
    }

    func printerInfo() async throws -> MoonrakerPrinterInfo {
        try await http.decode(
            MoonrakerEnvelope<MoonrakerPrinterInfo>.self,
            from: try request("printer/info")
        ).result
    }

    func objectList() async throws -> [String] {
        struct Payload: Decodable { let objects: [String] }
        return try await http.decode(
            MoonrakerEnvelope<Payload>.self,
            from: try request("printer/objects/list")
        ).result.objects
    }

    // MARK: - Capability discovery

    /// Klipper's view of the loaded printer.cfg.
    ///
    /// `configfile.settings` is the parsed and normalised config - lowercased
    /// keys, numbers already typed - which is why it is preferred over reading
    /// the raw file. `save_config_pending` tells us there are tuning values
    /// Klipper has not written back yet.
    struct ConfigFile: Decodable {
        var settings: [String: ConfigValue] = [:]
        var config: [String: ConfigValue] = [:]
        var saveConfigPending: Bool = false

        enum CodingKeys: String, CodingKey {
            case settings, config
            case saveConfigPending = "save_config_pending"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            settings = try container.decodeIfPresent([String: ConfigValue].self, forKey: .settings) ?? [:]
            config = try container.decodeIfPresent([String: ConfigValue].self, forKey: .config) ?? [:]
            saveConfigPending = try container.decodeIfPresent(Bool.self, forKey: .saveConfigPending) ?? false
        }

        /// `settings` when Klipper provided it, falling back to the raw
        /// `config` section map on the older builds that only expose that.
        var effective: [String: ConfigValue] { settings.isEmpty ? config : settings }
    }

    func configFile() async throws -> ConfigFile {
        struct Status: Decodable { let configfile: ConfigFile }
        struct Payload: Decodable { let status: Status }
        return try await http.decode(
            MoonrakerEnvelope<Payload>.self,
            from: try request(
                "printer/objects/query",
                query: [URLQueryItem(name: "configfile", value: nil)],
                timeout: 20
            )
        ).result.status.configfile
    }

    /// Saved bed mesh profiles, which live in the runtime object rather than in
    /// the config sections.
    func bedMeshProfiles() async throws -> [String] {
        struct Mesh: Decodable {
            let profiles: [String: ConfigValue]?
            enum CodingKeys: String, CodingKey { case profiles }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                profiles = try container.decodeIfPresent([String: ConfigValue].self, forKey: .profiles)
            }
        }
        struct Status: Decodable {
            let bedMesh: Mesh?
            enum CodingKeys: String, CodingKey { case bedMesh = "bed_mesh" }
        }
        struct Payload: Decodable { let status: Status }
        let result = try await http.decode(
            MoonrakerEnvelope<Payload>.self,
            from: try request(
                "printer/objects/query",
                query: [URLQueryItem(name: "bed_mesh", value: nil)]
            )
        ).result
        guard let profiles = result.status.bedMesh?.profiles else { return [] }
        return Array(profiles.keys)
    }

    /// Reads everything needed to describe this printer and assembles it.
    func discoverCapabilities(homedAxes: String = "") async throws -> PrinterCapabilities {
        let objects = try await objectList()
        let configuration = try await configFile()
        // Only ask for mesh profiles when the module is actually loaded.
        let profiles = objects.contains("bed_mesh")
            ? ((try? await bedMeshProfiles()) ?? [])
            : []
        let version = (try? await printerInfo())?.softwareVersion ?? ""

        return CapabilityDiscovery.build(
            settings: configuration.effective,
            objects: objects,
            homedAxes: homedAxes,
            meshProfiles: profiles,
            klipperVersion: version
        )
    }

    // MARK: - Status

    func queryObjects(_ objects: [String] = PrinterObjects.queryObjects) async throws -> PrinterObjects {
        // Moonraker's GET form: /printer/objects/query?print_stats&toolhead&...
        let query = objects.map { URLQueryItem(name: $0, value: nil) }
        return try await http.decode(
            MoonrakerEnvelope<PrinterObjectsQueryResult>.self,
            from: try request("printer/objects/query", query: query)
        ).result.status
    }

    /// Raw status for objects that have no Swift type.
    ///
    /// `queryObjects` decodes the fixed set the dashboard renders. Anything
    /// discovered at runtime - an LED chain, an output pin - cannot be modelled
    /// in advance for the same reason printer.cfg cannot, so it is read as it
    /// came and interpreted by whoever knows what it is.
    func queryStatus(objects: [String]) async throws -> [String: ConfigValue] {
        guard !objects.isEmpty else { return [:] }
        struct Payload: Decodable {
            let status: [String: ConfigValue]
            enum CodingKeys: String, CodingKey { case status }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                status = try container.decodeIfPresent(
                    [String: ConfigValue].self, forKey: .status
                ) ?? [:]
            }
        }
        let query = objects.map { URLQueryItem(name: $0, value: nil) }
        return try await http.decode(
            MoonrakerEnvelope<Payload>.self,
            from: try request("printer/objects/query", query: query)
        ).result.status
    }

    /// Full snapshot: server info + objects, tolerant of a disconnected Klipper.
    func snapshot() async throws -> PrinterSnapshot {
        let info = try await serverInfo()
        guard info.klippyConnected else {
            var snapshot = PrinterSnapshot()
            snapshot.isOnline = true
            snapshot.klippy = KlippyState(raw: info.klippyState)
            // Not `.error`: that is print_stats saying a *print* failed.
            snapshot.state = .unknown
            snapshot.errorMessage = L.t("error.klipper_not_ready")
            snapshot.lastUpdate = Date()
            return snapshot
        }
        let objects = try await queryObjects()
        return PrinterSnapshot.make(objects: objects, serverInfo: info)
    }

    func isReachable() async -> Bool {
        (try? await serverInfo()) != nil
    }

    // MARK: - Print control

    /// Sends one script and waits for Klipper to finish it.
    ///
    /// Sent exactly once. When no answer comes back the error is
    /// `.outcomeUnknown`, and nothing in this app replays it.
    ///
    /// - Parameter preflight: ask Moonraker something harmless first, so an
    ///   unreachable printer is reported in seconds with nothing sent.
    @discardableResult
    func runGCode(_ script: String, preflight: Bool = false) async throws -> Bool {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw APIError.unknown(L.t("terminal.empty_command")) }
        try await command(
            "printer/gcode/script",
            query: [URLQueryItem(name: "script", value: trimmed)],
            preflight: preflight
        )
        return true
    }

    private func command(
        _ path: String,
        query: [URLQueryItem] = [],
        timeout: TimeInterval = MoonrakerClient.commandTimeout,
        preflight: Bool = false
    ) async throws {
        if preflight || resolvedBase == nil {
            let info = try await resolveBase()
            guard info.klippyConnected else { throw APIError.klippyDisconnected }
        }
        var request = try request(path, method: "POST", query: query, timeout: timeout)
        request.isCommand = true
        _ = try await commandHTTP.data(request)
    }

    func startPrint(filename: String) async throws {
        try await command(
            "printer/print/start", query: [URLQueryItem(name: "filename", value: filename)]
        )
    }

    func pausePrint() async throws { try await command("printer/print/pause") }

    func resumePrint() async throws { try await command("printer/print/resume") }

    func cancelPrint() async throws { try await command("printer/print/cancel") }

    /// Moonraker's dedicated endpoint, which bypasses the G-code queue.
    ///
    /// Tries every address this printer is known by, because the one time it
    /// matters is the time nginx might be the broken part. Returning means
    /// Moonraker answered; whether Klipper really stopped is
    /// `confirmShutdown()`'s job.
    func emergencyStop() async throws {
        var candidates = config.moonrakerBaseURLCandidates
        if let resolvedBase {
            candidates.removeAll { $0 == resolvedBase }
            candidates.insert(resolvedBase, at: 0)
        }
        var firstError: APIError?
        for base in candidates {
            do {
                _ = try await emergencyHTTP.data(
                    HTTPClient.Request(
                        url: base.appendingPathComponent("printer/emergency_stop"),
                        method: "POST", headers: headers, timeout: 4
                    )
                )
                return
            } catch {
                firstError = firstError ?? APIError.from(error, host: config.host)
            }
        }
        throw firstError ?? APIError.notConfigured
    }

    /// Whether Klipper now reports itself stopped. `nil` when nobody can say.
    func confirmShutdown() async -> Bool? {
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 400_000_000) }
            guard let base = baseURL else { return nil }
            let info = try? await emergencyHTTP.decode(
                MoonrakerEnvelope<MoonrakerServerInfo>.self,
                from: HTTPClient.Request(
                    url: base.appendingPathComponent("server/info"), headers: headers, timeout: 3
                )
            ).result
            guard let info else { continue }
            if info.klippyState == "shutdown" { return true }
            if attempt == 3 { return false }
        }
        return nil
    }

    /// `QUERY_PROBE`, then the reading itself from the `probe` object.
    /// `nil` when Klipper did not report one - which callers treat as unsafe.
    func readProbe(object: String) async throws -> Bool? {
        try await runGCode("QUERY_PROBE")
        let status = try await queryStatus(objects: [object])
        guard let value = status.section(object)?["last_query"] else { return nil }
        return value.boolValue ?? value.doubleValue.map { $0 != 0 }
    }

    func restartKlipper() async throws { try await command("printer/restart", timeout: 60) }

    func restartFirmware() async throws { try await command("printer/firmware_restart", timeout: 60) }

    func restartService(_ service: String) async throws {
        _ = try await http.data(
            try request(
                "machine/services/restart",
                method: "POST",
                query: [URLQueryItem(name: "service", value: service)],
                timeout: 30
            )
        )
    }

    // MARK: - Files

    func listGCodes() async throws -> [MoonrakerFile] {
        try await http.decode(
            MoonrakerEnvelope<[MoonrakerFile]>.self,
            from: try request(
                "server/files/list",
                query: [URLQueryItem(name: "root", value: "gcodes")],
                timeout: 30
            )
        ).result
    }

    func metadata(filename: String) async throws -> MoonrakerFile {
        try await http.decode(
            MoonrakerEnvelope<MoonrakerFile>.self,
            from: try request(
                "server/files/metadata",
                query: [URLQueryItem(name: "filename", value: filename)]
            )
        ).result
    }

    func deleteGCode(path: String) async throws {
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        _ = try await http.data(
            try request("server/files/gcodes/\(clean)", method: "DELETE", timeout: 30)
        )
    }

    func uploadGCode(filename: String, data: Data, startPrint: Bool = false) async throws -> String {
        // The address that answered, not the one that was typed: with nginx
        // down everything else already falls back to Moonraker's own port, and
        // an upload that did not was the one thing that still failed.
        if resolvedBase == nil { try await resolveBase() }
        guard let base = baseURL else { throw APIError.notConfigured }
        let (responseData, _) = try await commandHTTP.upload(
            url: base.appendingPathComponent("server/files/upload"),
            fieldName: "file",
            filename: filename,
            fileData: data,
            fields: ["root": "gcodes", "print": startPrint ? "true" : "false"],
            headers: headers
        )
        let result = try? JSONDecoder().decode(MoonrakerUploadResult.self, from: responseData)
        return result?.item?.path ?? filename
    }

    func downloadGCode(path: String) async throws -> Data {
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let (data, _) = try await http.data(
            try request("server/files/gcodes/\(clean)", timeout: 600)
        )
        return data
    }

    /// URL of an embedded thumbnail so SwiftUI's AsyncImage can load it directly.
    nonisolated static func thumbnailURL(for relativePath: String, base: URL) -> URL? {
        let encoded = relativePath
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relativePath
        return URL(string: "\(base.absoluteString)/server/files/gcodes/\(encoded)")
    }

    func thumbnailURL(for relativePath: String) -> URL? {
        guard let base = baseURL else { return nil }
        return Self.thumbnailURL(for: relativePath, base: base)
    }

    // MARK: - Power devices

    func powerDevices() async throws -> [MoonrakerPowerDevice] {
        try await http.decode(
            MoonrakerEnvelope<MoonrakerPowerDevices>.self,
            from: try request("machine/device_power/devices")
        ).result.devices
    }

    func powerDeviceStatus(_ device: String) async throws -> String? {
        let (data, _) = try await http.data(
            try request(
                "machine/device_power/device",
                query: [URLQueryItem(name: "device", value: device)]
            )
        )
        return Self.extractDeviceState(data: data, device: device)
    }

    func setPowerDevice(_ device: String, action: String) async throws -> String? {
        let (data, _) = try await http.data(
            try request(
                "machine/device_power/device",
                method: "POST",
                query: [
                    URLQueryItem(name: "device", value: device),
                    URLQueryItem(name: "action", value: action)
                ],
                timeout: 30
            )
        )
        return Self.extractDeviceState(data: data, device: device)
    }

    nonisolated static func extractDeviceState(data: Data, device: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = object["result"] as? [String: Any]
        else { return nil }
        return result[device] as? String
    }

    // MARK: - Machine

    func machineAction(_ action: String) async throws {
        guard ["shutdown", "reboot"].contains(action) else {
            throw APIError.unknown("Unsupported machine action")
        }
        _ = try await http.data(try request("machine/\(action)", method: "POST", timeout: 20))
    }
}
