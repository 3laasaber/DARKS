import XCTest
@testable import NeptuneRemote

/// Decoded from what the Pi's engine really sent. See `SessionFixtures`.
final class CalibrationSessionTests: XCTestCase {

    private func decode(_ json: String) throws -> CalibrationSession {
        try JSONDecoder().decode(CalibrationSession.self, from: Data(json.utf8))
    }

    // MARK: - Z offset

    func testAFreshSessionOffersHomingAndNothingFurther() throws {
        let session = try decode(SessionFixtures.zPrepare)
        XCTAssertEqual(session.kind, .zOffset)
        XCTAssertTrue(session.allows("home"))
        XCTAssertFalse(session.allows("probe"))
        XCTAssertFalse(session.allows("move"))
        XCTAssertFalse(session.supervised)
    }

    func testThePaperTestShowsTheHeightKlipperReported() throws {
        let session = try decode(SessionFixtures.zAdjust)
        XCTAssertEqual(session.phase, "adjust")
        XCTAssertEqual(try XCTUnwrap(session.data.zPosition), 7.05, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(session.data.lastMove).actual, -0.1, accuracy: 0.0001)
        let fine = try XCTUnwrap(session.data.steps).filter { !$0.approach }.map(\.size)
        XCTAssertEqual(fine, [0.01, 0.025, 0.05, 0.1])
    }

    func testBigStepsDownAreOffNearTheBedAndUpNeverIs() throws {
        let steps = try XCTUnwrap(try decode(SessionFixtures.zReview).data.steps)
        XCTAssertTrue(steps.filter(\.approach).allSatisfy { !$0.down })
        XCTAssertTrue(steps.allSatisfy(\.up))
    }

    func testTheReviewCarriesOldAndNewAndTheTokenThatSaves() throws {
        let session = try decode(SessionFixtures.zReview)
        let review = try XCTUnwrap(session.data.review)
        XCTAssertEqual(try XCTUnwrap(review.old), 2.15, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(review.proposed), 2.0, accuracy: 0.0001)
        XCTAssertEqual(session.data.confirmToken, "probe.z_offset=2.000")
        XCTAssertTrue(session.allows("save"))
        XCTAssertNotEqual(session.data.saved, true)
    }

    func testASavedSessionSaysItWasVerified() throws {
        let session = try decode(SessionFixtures.zSaved)
        XCTAssertTrue(session.finished)
        XCTAssertEqual(session.data.verified, true)
        XCTAssertEqual(try XCTUnwrap(session.data.loadedValue), 2.0, accuracy: 0.0001)
        XCTAssertNotNil(session.data.backupID)
    }

    /// A failed G28 keeps Klipper's own words and stays where it was.
    func testAHomingFailureKeepsKlippersReason() throws {
        let session = try decode(SessionFixtures.zHomingFailed)
        XCTAssertEqual(session.phase, "prepare")
        XCTAssertEqual(session.error?.key, "calib.homing_failed")
        XCTAssertEqual(session.error?.error.technicalDetail, "No trigger on probe after full movement")
        XCTAssertFalse(session.allows("probe"))
    }

    // MARK: - Screws

    func testScrewsDecodeWithDirectionTurnsAndMinutes() throws {
        let session = try decode(SessionFixtures.screwsMeasured)
        let measurement = try XCTUnwrap(session.data.measurement)
        XCTAssertEqual(measurement.screws.count, 6)
        XCTAssertEqual(measurement.screws.filter(\.isBase).map(\.id), ["screw2"])
        XCTAssertFalse(measurement.level)
        XCTAssertEqual(measurement.pending, 5)
        XCTAssertEqual(session.data.thread?.size, "M4")

        let first = try XCTUnwrap(session.data.history?.first)
        XCTAssertEqual(first.screws.first { $0.isBase }?.id, "screw3", "the lowest one is left alone")
        let high = try XCTUnwrap(first.screws.first { $0.id == "screw1" })
        XCTAssertFalse(high.isClockwise)
        XCTAssertEqual(high.fullTurns, 1)
        XCTAssertEqual(high.minutes, 15)
        // Loosening is how a knob comes off, so it is never asked for.
        XCTAssertTrue((first.screws + measurement.screws).filter(\.needsTurn).allSatisfy(\.isHigh))
    }

    func testTheComparisonNoticesAScrewTurnedTooFar() throws {
        let rows = try XCTUnwrap(try decode(SessionFixtures.screwsMeasured).data.comparison).screws
        XCTAssertEqual(rows.first { $0.id == "screw2" }?.reversed, true)
        XCTAssertEqual(rows.first { $0.id == "screw4" }?.improved, true)
        XCTAssertEqual(rows.first { $0.id == "screw4" }?.reversed, false)
        XCTAssertNil(rows.first { $0.id == "screw3" }, "it was the reference")
    }

    func testTheDemoBedIsOnlyEverTightened() {
        for round in 0..<3 {
            let bed = DemoBed.measurement(round: round)
            XCTAssertTrue(bed.screws.filter(\.needsTurn).allSatisfy(\.isHigh))
            XCTAssertEqual(bed.level, round == 2)
        }
    }

    func testTurnsAreSpokenAsTurnsAndNotAsATime() {
        LocalizationManager.shared.apply(.english)
        defer { LocalizationManager.shared.apply(.system) }
        XCTAssertEqual(Readout.turn(full: 1, minutes: 15), "one full turn + a quarter turn")
        XCTAssertEqual(Readout.turn(full: 0, minutes: 21), "21 minutes on a clock face")
        XCTAssertEqual(Readout.turn(full: 0, minutes: 0), "no turn")
    }

    func testScrewsAreNamedFromTheConfigThenFromTheBed() {
        LocalizationManager.shared.apply(.english)
        defer { LocalizationManager.shared.apply(.system) }
        let bed = BedBounds(minX: 0, maxX: 330, minY: 0, maxY: 330)
        let known = ScrewNaming.label(name: "back right", named: true, x: 0, y: 0, bounds: bed)
        XCTAssertEqual(known, L.t("screw.right_rear"))
        XCTAssertEqual(ScrewNaming.label(name: "the wobbly one", named: true, x: 0, y: 0, bounds: bed), "the wobbly one")
        let invented = ScrewNaming.label(name: "screw at 30,30", named: false, x: 30, y: 30, bounds: bed)
        XCTAssertEqual(invented, L.t("screw.left_front"))
        XCTAssertNil(ScrewNaming.position(x: 165, y: 30, bounds: bed), "the middle has no side to name")
    }

    // MARK: - Mesh

    func testTheMeshPutsItsFirstRowAtTheFront() throws {
        let session = try decode(SessionFixtures.meshMeasured)
        let mesh = try XCTUnwrap(session.data.mesh)
        XCTAssertEqual(mesh.rows, 3)
        let front = mesh.position(row: 0, column: 0)
        XCTAssertEqual(front.x, 20, accuracy: 0.001)
        XCTAssertEqual(front.y, 20, accuracy: 0.001)
        XCTAssertEqual(mesh.highest.value - mesh.lowest.value, mesh.rangeMM, accuracy: 0.001)
        XCTAssertEqual(session.data.review?.section, "bed_mesh default")
    }

    func testAFlatMeshDoesNotDivideByZero() {
        let flat = DemoBed.summarise([[0.1, 0.1], [0.1, 0.1]], profile: "flat")
        XCTAssertEqual(flat.fraction(0.1), 0.5)
    }

    func testTheMeshVerdictUsesThePisLimits() {
        XCTAssertEqual(MeshExplorer.verdictKey(0.10), "bedmesh.verdict.excellent")
        XCTAssertEqual(MeshExplorer.verdictKey(0.25), "bedmesh.verdict.good")
        XCTAssertEqual(MeshExplorer.verdictKey(0.26), "bedmesh.verdict.needs_attention")
    }

    // MARK: - Readiness

    func testReadinessDecodesAndOnlyFailuresStop() throws {
        let readiness = try JSONDecoder().decode(
            CalibrationReadiness.self, from: Data(SessionFixtures.readiness.utf8)
        )
        XCTAssertTrue(readiness.ready)
        XCTAssertTrue(readiness.checks.contains { $0.state == "warn" })
        XCTAssertFalse(readiness.checks.contains(where: \.isFailure))
        XCTAssertEqual(readiness.screws?.count, 6)
        for check in readiness.checks {
            XCTAssertNotNil(L.optional("calib.check.\(check.id).title"), check.id)
        }
    }

    /// A check this version cannot read must count against starting.
    func testACheckWithNoStateIsAFailure() throws {
        let check = try JSONDecoder().decode(
            CalibrationReadiness.Check.self, from: Data(#"{"id": "new_check"}"#.utf8)
        )
        XCTAssertTrue(check.isFailure)
    }

    // MARK: - Heaters

    func testTheHeaterReviewCarriesBothHeatersOldAndNew() throws {
        let session = try decode(SessionFixtures.pidReview)
        XCTAssertEqual(session.kind, .pid)
        XCTAssertEqual(session.phase, "review")
        XCTAssertNil(session.data.tuning, "nothing is being tested any more")
        let tuned = try XCTUnwrap(session.data.tuned)
        XCTAssertEqual(tuned.map(\.id), ["extruder", "heater_bed"])
        XCTAssertNotEqual(try XCTUnwrap(tuned.first?.old), tuned.first?.new)
        // This bed was only switched on and off, so it has no old numbers.
        XCTAssertNil(try XCTUnwrap(tuned.last).old)
        XCTAssertTrue(tuned.allSatisfy { $0.new.kp > 0 })
        for heater in try XCTUnwrap(session.data.heaters) {
            XCTAssertTrue((heater.minTarget...heater.maxTarget).contains(heater.target))
        }
        XCTAssertTrue(session.allows("save") && session.allows("tune"))
        XCTAssertFalse(try XCTUnwrap(session.data.confirmToken).isEmpty)
    }

    func testTuningAHeaterNeedsNoProbe() throws {
        let readiness = try JSONDecoder().decode(
            CalibrationReadiness.self, from: Data(SessionFixtures.pidReadiness.utf8)
        )
        XCTAssertTrue(readiness.ready)
        XCTAssertFalse(readiness.checks.contains { $0.id.hasPrefix("probe") })
    }

    // MARK: - The mesh in prints

    func testAnOfflinePrinterStillSaysWhichMeshIsChosen() throws {
        let report = try JSONDecoder().decode(
            PrintMeshReport.self, from: Data(#"{"mode": "adaptive", "online": false, "options": []}"#.utf8)
        )
        XCTAssertEqual(report.mode, "adaptive")
        XCTAssertNil(report.native)
    }

    func testKlippersOwnAdaptiveMeshIsOnlyPromisedWhenItWouldWork() {
        func key(_ klipper: Bool, _ excludeObject: Bool) -> String {
            PrintMeshCard.nativeKey(.init(klipper: klipper, excludeObject: excludeObject, line: ""))
        }
        XCTAssertEqual(key(true, true), "print_mesh.native.ready")
        XCTAssertEqual(key(true, false), "print_mesh.native.no_exclude_object")
        XCTAssertEqual(key(false, true), "print_mesh.native.old_klipper")
    }

    func testASlicedFileSaysWhatItMeasuresAndWhyItDoesNot() throws {
        LocalizationManager.shared.apply(.english)
        defer { LocalizationManager.shared.apply(.system) }
        func outcome(_ json: String) throws -> String {
            try JSONDecoder().decode(PrintMeshOutcome.self, from: Data(json.utf8)).summary
                .filter { !"\u{2066}\u{2069}".contains($0) }
        }
        XCTAssertEqual(
            try outcome(#"{"mode": "adaptive", "applied": true, "reason": "", "area": [95, 115, 165, 205], "points": [3, 3]}"#),
            "Before printing, the probe measures 70 × 90 mm around the part (3 × 3 points)."
        )
        XCTAssertTrue(
            try outcome(#"{"mode": "adaptive", "applied": false, "reason": "macro_start", "area": null, "points": null}"#)
                .contains("macro")
        )
    }

    // MARK: - Ordering

    func testOldNewsDoesNotReplaceNewer() throws {
        var newer = try decode(SessionFixtures.zAdjust)
        var older = newer
        newer.revision = 9
        older.revision = 8
        XCTAssertFalse(newer.isSuperseded(by: older))
        XCTAssertTrue(older.isSuperseded(by: newer))
    }

    func testAnUnknownKindIsRefusedAndNotGuessed() {
        XCTAssertThrowsError(try decode(#"{"id": "a", "kind": "laser_alignment"}"#))
    }
}

/// The store, in demo mode: no printer and no network behind it.
@MainActor
final class BedCalibrationStoreTests: XCTestCase {
    private let suite = "BedCalibrationStoreTests"

    private func makeStore() -> (BedCalibrationStore, PrinterStore) {
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        settings.demoMode = true
        let printer = PrinterStore(settings: settings, notifications: NotificationManager())
        return (BedCalibrationStore(settings: settings, printer: printer), printer)
    }

    func testARunningSessionLocksEveryOtherWayOfMoving() async {
        let (store, printer) = makeStore()
        XCTAssertFalse(printer.calibrationInProgress)
        await store.start(.zOffset)
        XCTAssertTrue(printer.calibrationInProgress)
        await store.abort()
        XCTAssertFalse(printer.calibrationInProgress)
        XCTAssertEqual(store.session?.phase, "aborted")
    }

    func testRepeatedTapsMoveTheNozzleOnce() async {
        let (store, _) = makeStore()
        await store.start(.zOffset)
        await store.act("home")
        await store.act("probe")
        let before = store.session?.data.zPosition ?? 0
        let down = BackendClient.CalibrationParameters(supervised: true, delta: -0.1)
        async let first = store.act("move", down)
        async let second = store.act("move", down)
        async let third = store.act("move", down)
        let accepted = await [first, second, third].filter { $0 }.count
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(store.session?.data.zPosition ?? 0, before - 0.1, accuracy: 0.0001)
    }

    func testAnActionThePiDidNotOfferIsNotSent() async {
        let (store, _) = makeStore()
        await store.start(.zOffset)
        let sent = await store.act("accept")
        XCTAssertFalse(sent)
        XCTAssertEqual(store.session?.phase, "prepare")
    }

    func testTheOtherHeaterCanBeTunedBeforeOneSave() async throws {
        let (store, _) = makeStore()
        await store.start(.pid)
        await store.act("tune", .init(supervised: true, heater: "extruder", target: 215))
        XCTAssertEqual(store.session?.phase, "review")
        await store.act("tune", .init(supervised: true, heater: "heater_bed", target: 60))
        XCTAssertEqual(store.session?.data.tuned?.map(\.id), ["extruder", "heater_bed"])
        XCTAssertEqual(store.session?.data.tuned?.first?.target, 215)
        await store.act("save", .init(confirm: true, expected: store.session?.data.confirmToken))
        XCTAssertEqual(store.session?.data.saved, true)
    }

    func testAFinishedSessionCanBeClearedAndAnOpenOneCannot() async {
        let (store, _) = makeStore()
        await store.start(.screws)
        store.dismissFinished()
        XCTAssertNotNil(store.session)
        await store.abort()
        store.dismissFinished()
        XCTAssertNil(store.session)
    }
}
