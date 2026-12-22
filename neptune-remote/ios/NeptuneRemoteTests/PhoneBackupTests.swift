import XCTest
@testable import NeptuneRemote

@MainActor
final class PhoneBackupTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("backups-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func archive(_ name: String, bytes: [UInt8] = [0x1F, 0x8B, 1, 2]) -> (Data, LibraryBackupInfo) {
        (Data(bytes), LibraryBackupInfo(filename: name, size: 4, createdAt: 0))
    }

    func testAnIncompleteDownloadIsNeverKept() {
        for bytes: [UInt8] in [[0x1F, 0x8B, 1], [0x3C, 0x68, 0x74, 0x6D], []] {
            let (data, info) = archive("neptune-data-1.tar.gz", bytes: bytes)
            XCTAssertThrowsError(try PhoneBackupStore.store(data, as: info, in: folder))
        }
        XCTAssertTrue(PhoneBackupStore.copies(in: folder).isEmpty)
    }

    func testTheNewestCopiesAreKept() throws {
        for day in 10..<(10 + PhoneBackupStore.keep + 3) {
            let (data, info) = archive("neptune-data-202601\(day).tar.gz")
            try PhoneBackupStore.store(data, as: info, in: folder)
        }
        let names = PhoneBackupStore.copies(in: folder).map(\.id)
        XCTAssertEqual(names.count, PhoneBackupStore.keep)
        XCTAssertEqual(names.first, "neptune-data-20260126.tar.gz")
        XCTAssertFalse(names.contains("neptune-data-20260110.tar.gz"))
    }

    func testANameFromThePiCannotLeaveTheFolder() throws {
        let (data, info) = archive("../../escape.tar.gz")
        try PhoneBackupStore.store(data, as: info, in: folder)
        XCTAssertEqual(PhoneBackupStore.copies(in: folder).map(\.id), ["escape.tar.gz"])
    }

    func testThePisReplyDecodes() throws {
        let json = """
        {"enabled": true, "last_ok_at": 5, "last_attempt_at": 5, "error_key": "", "error_detail": "",
         "mirror_ok_at": 0, "mirror_error_key": "backup.error.mirror_missing", "count": 1,
         "mirror_configured": true,
         "latest": {"filename": "neptune-data-1.tar.gz", "size": 9, "created_at": 5}}
        """
        let status = try JSONDecoder().decode(DailyBackupStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.latest?.kindKey, "backup.kind.data")
        XCTAssertEqual(status.mirrorErrorKey, "backup.error.mirror_missing")
        XCTAssertNil(try JSONDecoder().decode(DailyBackupStatus.self, from: Data("{\"latest\": null}".utf8)).latest)
    }

    /// Turning the phone's copies off must not hide how the Pi's are doing.
    func testThePisStatusShowsWithThePhoneCopiesOff() async {
        let suite = "PhoneBackupTests"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        settings.demoMode = true
        let printer = PrinterStore(settings: settings, notifications: NotificationManager())
        let store = PhoneBackupStore(settings: settings, printer: printer, folder: folder)
        let before = store.isEnabled
        defer { store.isEnabled = before }
        store.isEnabled = false
        await store.open()
        XCTAssertNotNil(store.daily?.latest)
        XCTAssertTrue(store.copies.isEmpty)
    }
}
