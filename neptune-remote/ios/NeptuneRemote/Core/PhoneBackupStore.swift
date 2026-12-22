import Foundation

/// How the Pi's own daily copy is doing.
struct DailyBackupStatus: Decodable, Equatable {
    var enabled = true
    var lastOkAt: Double = 0
    var errorKey = ""
    var errorDetail = ""
    var latest: LibraryBackupInfo?
    var mirrorConfigured = false
    var mirrorOkAt: Double = 0
    var mirrorErrorKey = ""

    enum CodingKeys: String, CodingKey {
        case enabled, latest
        case lastOkAt = "last_ok_at"
        case errorKey = "error_key"
        case errorDetail = "error_detail"
        case mirrorConfigured = "mirror_configured"
        case mirrorOkAt = "mirror_ok_at"
        case mirrorErrorKey = "mirror_error_key"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        lastOkAt = try container.decodeIfPresent(Double.self, forKey: .lastOkAt) ?? 0
        errorKey = try container.decodeIfPresent(String.self, forKey: .errorKey) ?? ""
        errorDetail = try container.decodeIfPresent(String.self, forKey: .errorDetail) ?? ""
        latest = try container.decodeIfPresent(LibraryBackupInfo.self, forKey: .latest)
        mirrorConfigured = try container.decodeIfPresent(Bool.self, forKey: .mirrorConfigured) ?? false
        mirrorOkAt = try container.decodeIfPresent(Double.self, forKey: .mirrorOkAt) ?? 0
        mirrorErrorKey = try container.decodeIfPresent(String.self, forKey: .mirrorErrorKey) ?? ""
    }
}

/// Keeps the Pi's daily copy on the phone as well.
///
/// A copy on the card it protects is lost with the card. The phone is the one
/// other disk that is always around, so opening the app is enough: the newest
/// copy is fetched if it is not here yet. The files are in the Files app under
/// this app's name, where they can be saved anywhere else.
@MainActor
final class PhoneBackupStore: ObservableObject {
    struct Copy: Identifiable, Equatable {
        let url: URL
        let size: Int
        let date: Date
        var id: String { url.lastPathComponent }
    }

    static let keep = 14

    @Published private(set) var daily: DailyBackupStatus?
    @Published private(set) var copies: [Copy] = []
    @Published private(set) var isBusy = false
    /// Shown on the backup screen only: a missed copy retries by itself and
    /// must not put an error over whatever the person is doing.
    @Published private(set) var syncError: String?
    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey) }
    }

    private static let enabledKey = "backup.phone.enabled"
    private let settings: AppSettings
    private let printer: PrinterStore
    private let folder: URL

    init(settings: AppSettings, printer: PrinterStore, folder: URL? = nil) {
        self.settings = settings
        self.printer = printer
        self.folder = folder ?? FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Backups", isDirectory: true)
        isEnabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        copies = Self.copies(in: self.folder)
    }

    // MARK: - The Pi's copy

    func load() async {
        guard !settings.demoMode else {
            daily = Self.demoStatus
            return
        }
        do {
            daily = try await printer.backend.dailyBackup()
            syncError = nil
        } catch {
            syncError = APIError.from(error, host: settings.host).localizedDescription
        }
    }

    func setDaily(_ enabled: Bool) async {
        await change { try await self.printer.backend.setDailyBackup(enabled: enabled) }
    }

    func runNow() async {
        await change { try await self.printer.backend.runDailyBackup() }
        await fetchNewest()
    }

    private func change(_ request: () async throws -> DailyBackupStatus) async {
        guard !settings.demoMode, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            daily = try await request()
            syncError = nil
        } catch {
            syncError = APIError.from(error, host: settings.host).localizedDescription
        }
    }

    // MARK: - The phone's copies

    /// Called when the app opens. Does nothing when the newest is already here.
    func sync() async {
        guard !settings.demoMode, isEnabled else { return }
        await load()
        await fetchNewest()
    }

    /// The backup screen: how the Pi is doing is shown whether or not the phone
    /// keeps copies of its own.
    func open() async {
        await load()
        await fetchNewest()
    }

    private func fetchNewest() async {
        guard !settings.demoMode, isEnabled, !isBusy, let latest = daily?.latest,
              !copies.contains(where: { $0.id == latest.filename }) else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let data = try await printer.backend.downloadLibraryBackup(filename: latest.filename)
            try Self.store(data, as: latest, in: folder)
            copies = Self.copies(in: folder)
            syncError = nil
        } catch {
            syncError = APIError.from(error, host: settings.host).localizedDescription
        }
    }

    func delete(_ copy: Copy) {
        try? FileManager.default.removeItem(at: copy.url)
        copies = Self.copies(in: folder)
    }

    /// Hands a copy back to the Pi. It is only stored there; restoring it is a
    /// separate choice, asked for on the same screen.
    func sendToPi(_ copy: Copy) async -> LibraryBackupInfo? {
        guard !settings.demoMode, !isBusy else { return nil }
        isBusy = true
        defer { isBusy = false }
        do {
            let data = try Data(contentsOf: copy.url)
            let stored = try await printer.backend.uploadLibraryBackup(filename: copy.id, data: data)
            syncError = nil
            return stored
        } catch {
            syncError = APIError.from(error, host: settings.host).localizedDescription
            return nil
        }
    }

    // MARK: - Files

    /// A download that stopped half way is not a copy, so it is never written.
    static func store(_ data: Data, as info: LibraryBackupInfo, in folder: URL) throws {
        guard data.starts(with: [0x1F, 0x8B]), data.count == info.size else {
            throw APIError.decoding(L.t("backup.phone.incomplete"))
        }
        // The name comes from the Pi; only its last part is ever a file here.
        let name = URL(fileURLWithPath: info.filename).lastPathComponent
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(
            to: folder.appendingPathComponent(name),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        for old in copies(in: folder).dropFirst(keep) {
            try? FileManager.default.removeItem(at: old.url)
        }
    }

    /// Newest first. The names carry the date, so they sort by themselves.
    static func copies(in folder: URL) -> [Copy] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys)
        )) ?? []
        return files
            .filter { $0.lastPathComponent.hasSuffix(".tar.gz") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { url in
                let values = try? url.resourceValues(forKeys: keys)
                return Copy(
                    url: url,
                    size: values?.fileSize ?? 0,
                    date: values?.contentModificationDate ?? .distantPast
                )
            }
    }

    static var demoStatus: DailyBackupStatus {
        var status = DailyBackupStatus()
        status.lastOkAt = Date().addingTimeInterval(-6 * 3600).timeIntervalSince1970
        status.latest = LibraryBackupInfo(
            filename: "neptune-data-demo.tar.gz", size: 412_000, createdAt: status.lastOkAt
        )
        return status
    }
}
