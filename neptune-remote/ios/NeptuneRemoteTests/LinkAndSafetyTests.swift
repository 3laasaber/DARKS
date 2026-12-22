import SwiftUI
import XCTest
@testable import NeptuneRemote

final class LinkStateTests: XCTestCase {

    private func state(
        auth: Bool = false, moonraker: Bool = false, backend: Bool = false,
        error: APIError? = nil, online: Bool = false, klippy: KlippyState = .unknown
    ) -> PrinterStore.LinkState {
        PrinterStore.linkState(
            authenticationFailed: auth, moonrakerConnected: moonraker, backendConnected: backend,
            linkError: error, isOnline: online, klippy: klippy
        )
    }

    func testEachBrokenLinkHasItsOwnState() {
        XCTAssertEqual(state(error: .offline), .noNetwork)
        XCTAssertEqual(state(error: .timedOut), .piUnreachable)
        XCTAssertEqual(state(error: .cannotConnect("pi")), .piUnreachable)
        XCTAssertEqual(state(backend: true, error: .timedOut), .moonrakerOffline)
        XCTAssertEqual(state(error: .server(status: 502, message: "")), .moonrakerOffline)
        XCTAssertEqual(state(auth: true, moonraker: true, klippy: .ready), .authenticationFailed)
        XCTAssertEqual(state(moonraker: true, klippy: .disconnected), .klipperDisconnected)
        XCTAssertEqual(state(moonraker: true, klippy: .shutdown), .klipperShutdown)
        XCTAssertEqual(state(moonraker: true, klippy: .error), .klipperError)
        XCTAssertEqual(state(moonraker: true, klippy: .startup), .klipperStarting)
        XCTAssertEqual(state(moonraker: true, klippy: .ready), .ready)
        XCTAssertEqual(state(), .connecting)
    }

    func testOnlyAReadyPrinterTakesCommands() {
        for state in PrinterStore.LinkState.allCases {
            XCTAssertEqual(state.acceptsCommands, state == .ready, state.rawValue)
            XCTAssertNotNil(L.optional(state.localizationKey), state.localizationKey)
            XCTAssertNotNil(L.optional(state.hintKey), state.hintKey)
        }
    }

    func testReconnectingBacksOffAndNeverPastTheCeiling() {
        let waits = (1...8).map { ReconnectBackoff.delay(attempt: $0, jitter: 0) }
        XCTAssertEqual(waits, [1, 2, 4, 8, 16, 30, 30, 30])
        for attempt in 1...50 {
            let wait = ReconnectBackoff.delay(attempt: attempt)
            XCTAssertGreaterThanOrEqual(wait, 0.5)
            XCTAssertLessThanOrEqual(wait, ReconnectBackoff.maximum)
        }
    }

    func testTheSocketIdentifiesWithTheKeyOnlyWhenThereIsOne() {
        XCTAssertEqual(MoonrakerSocket.identity(apiKey: "secret")["api_key"] as? String, "secret")
        XCTAssertNil(MoonrakerSocket.identity(apiKey: "")["api_key"])
    }
}

final class CommandOutcomeTests: XCTestCase {

    /// The reported bug: a G28 slower than the timeout was called "unreachable".
    func testACommandWithNoAnswerIsUnknownAndNotAFailure() {
        XCTAssertEqual(APIError.fromCommand(URLError(.timedOut)), .outcomeUnknown)
        XCTAssertEqual(APIError.fromCommand(URLError(.networkConnectionLost)), .outcomeUnknown)
        XCTAssertEqual(APIError.fromCommand(APIError.server(status: 504, message: "")), .outcomeUnknown)
        XCTAssertFalse(APIError.outcomeUnknown.isRetryable)
        XCTAssertFalse(APIError.outcomeUnknown.isTransportFailure)
    }

    /// Never connected means never sent, so that one really is a failure.
    func testACommandThatNeverLeftIsAFailure() {
        XCTAssertEqual(APIError.fromCommand(URLError(.cannotConnectToHost), host: "pi"), .cannotConnect("pi"))
        XCTAssertEqual(APIError.fromCommand(URLError(.notConnectedToInternet)), .offline)
    }

    func testAReadThatTimesOutIsJustATimeout() {
        XCTAssertEqual(APIError.from(URLError(.timedOut)), .timedOut)
    }

    func testARefusalKeepsItsKeyDetailAndValues() throws {
        let json = #"{"detail": {"key": "calib.below_min", "detail": "raw", "values": {"min": -2.0}}}"#
        let error = try XCTUnwrap(HTTPClient.extractKeyed(from: Data(json.utf8)))
        XCTAssertEqual(error, .keyed(key: "calib.below_min", detail: "raw", values: ["min": "-2"]))
        let sentence = try XCTUnwrap(error.errorDescription)
        XCTAssertTrue(sentence.contains("-2"))
        XCTAssertFalse(sentence.contains("{"))
    }

    func testAKeyFromANewerPiFallsBackToItsWords() {
        let error = APIError.keyed(key: "calib.invented_tomorrow", detail: "The bed is on fire.", values: [:])
        XCTAssertEqual(error.errorDescription, "The bed is on fire.")
    }

    func testTheTwoKeysWithTheirOwnCasesAreMapped() {
        let unknown = Data(#"{"detail": {"key": "conn.outcome_unknown"}}"#.utf8)
        XCTAssertEqual(HTTPClient.extractKeyed(from: unknown), .outcomeUnknown)
        XCTAssertNil(HTTPClient.extractKeyed(from: Data(#"{"detail": "plain"}"#.utf8)))
    }
}

final class EmergencyStopTests: XCTestCase {

    private func report(_ json: String) throws -> EmergencyStopStatus {
        try JSONDecoder().decode(EmergencyStopReport.self, from: Data(json.utf8)).status
    }

    func testOnlyKlippersOwnWordMeansStopped() throws {
        XCTAssertEqual(try report(#"{"outcome": "stopped"}"#), .stopped)
        XCTAssertEqual(try report(#"{"outcome": "acknowledged"}"#), .acknowledged)
        XCTAssertEqual(try report(#"{"outcome": "failed"}"#), .failed(nil))
    }

    /// An answer this app cannot read must never look like a stopped printer.
    func testAnythingUnrecognisedIsAFailure() throws {
        XCTAssertEqual(try report(#"{"outcome": "ok"}"#), .failed(nil))
        XCTAssertEqual(try report("{}"), .failed(nil))
    }

    func testTheBetterProvenOfTwoRoadsWins() {
        XCTAssertEqual(EmergencyStopStatus.stronger(.failed(nil), .stopped), .stopped)
        XCTAssertEqual(EmergencyStopStatus.stronger(.stopped, .failed(.timedOut)), .stopped)
        XCTAssertEqual(EmergencyStopStatus.stronger(.failed(nil), .failed(.timedOut)), .failed(.timedOut))
        XCTAssertEqual(EmergencyStopStatus.stronger(.acknowledged, .stopped), .stopped)
    }

    func testEveryOutcomeHasWords() {
        let all: [EmergencyStopStatus] = [.sending, .failed(nil), .acknowledged, .stopped]
        for status in all {
            XCTAssertNotNil(L.optional(status.titleKey), status.titleKey)
            XCTAssertNotNil(L.optional(status.messageKey), status.messageKey)
        }
    }
}

final class ServerTextTests: XCTestCase {
    override func tearDown() {
        LocalizationManager.shared.apply(.system)
        super.tearDown()
    }

    func testTheSignatureIsTheWordsWithoutTheNumbers() {
        let load = ServerText.signature(of: "Load 0.93")
        XCTAssertEqual(load.key, "load")
        XCTAssertEqual(load.numbers, ["0.93"])
        let range = ServerText.signature(of: "-8.3 to 330 mm")
        XCTAssertEqual(range.key, "to_mm")
        XCTAssertEqual(range.numbers, ["-8.3", "330"])
    }

    func testAPiSentenceIsArabicInAnArabicApp() {
        LocalizationManager.shared.apply(.arabic)
        let text = ServerText.localized("Only 1.4 GB of disk space is left.")
        XCTAssertTrue(text.contains("1.4"))
        XCTAssertFalse(text.contains("disk"))
        XCTAssertFalse(text.contains("{"))
    }

    /// The Pi answers an Arabic app in Arabic. That text once came out as
    /// "{1}%", because only its digits reached the lookup.
    func testArabicFromThePiIsLeftAlone() {
        for language in [AppLanguage.arabic, .english] {
            LocalizationManager.shared.apply(language)
            for text in ["حاجة واحدة محتاجة مراجعة.", "التسارع 6000 والموصى بيه 3000.", "محور Z مش جاهز", "41%", "Saved"] {
                XCTAssertEqual(ServerText.localized(text), text)
            }
        }
    }

    @MainActor
    func testTheDemoMacrosAreReadable() {
        for language in [AppLanguage.arabic, .english] {
            LocalizationManager.shared.apply(language)
            XCTAssertEqual(CalibrationStore.demoMacros?.macros.map(\.name), ["PRINT_START", "PRINT_END"])
        }
    }

    func testAnUnknownSentenceStaysReadable() {
        LocalizationManager.shared.apply(.arabic)
        XCTAssertEqual(ServerText.localized("A brand new finding."), "A brand new finding.")
    }
}

@MainActor
final class SettingsPersistenceTests: XCTestCase {
    private let suite = "SettingsPersistenceTests"

    func testConnectionAndLanguageSurviveARestart() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            LocalizationManager.shared.apply(.system)
        }
        let first = AppSettings(defaults: defaults)
        first.host = "192.168.1.50"
        first.moonrakerPort = 7125
        first.language = .arabic

        let second = AppSettings(defaults: defaults)
        XCTAssertEqual(second.host, "192.168.1.50")
        XCTAssertEqual(second.moonrakerPort, 7125)
        XCTAssertEqual(second.language, .arabic)
        XCTAssertEqual(second.layoutDirection, .rightToLeft)
        second.language = .english
        XCTAssertEqual(second.layoutDirection, .leftToRight)
    }
}

final class PrinterThumbnailTests: XCTestCase {
    /// AsyncImage sent no header, so a Moonraker with a key answered 401.
    func testThumbnailsCarryTheMoonrakerKey() {
        let url = URL(string: "http://192.168.1.20:7125/server/files/gcodes/.thumbs/a.png")!
        XCTAssertEqual(
            PrinterThumbnailLoader.request(url, apiKey: "secret").value(forHTTPHeaderField: "X-Api-Key"), "secret"
        )
        XCTAssertNil(PrinterThumbnailLoader.request(url, apiKey: "").value(forHTTPHeaderField: "X-Api-Key"))
    }
}
