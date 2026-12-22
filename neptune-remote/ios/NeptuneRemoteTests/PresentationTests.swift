import SwiftUI
import XCTest
@testable import NeptuneRemote

@MainActor
final class PresentationTests: XCTestCase {
    private final class Seen { var direction: LayoutDirection? }

    private struct Probe: View {
        let seen: Seen
        @Environment(\.layoutDirection) private var direction
        var body: some View {
            Color.red.onAppear { seen.direction = direction }
        }
    }

    private struct Host: View {
        let seen: Seen
        var body: some View {
            Color.blue.appSheet(isPresented: .constant(true)) { Probe(seen: seen) }
        }
    }

    /// The simulator is in English: a sheet that follows the phone fails here.
    func testASheetFollowsTheAppsLanguageNotThePhones() async throws {
        let environment = AppEnvironment()
        let settings = environment.settings
        let before = settings.language
        defer { settings.language = before }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)

        for (language, expected) in [(AppLanguage.arabic, LayoutDirection.rightToLeft), (.english, .leftToRight)] {
            settings.language = language
            let seen = Seen()
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(
                rootView: Host(seen: seen).stores(of: environment)
                    .environment(\.layoutDirection, settings.layoutDirection)
            )
            window.makeKeyAndVisible()
            for _ in 0..<60 where seen.direction == nil { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertEqual(seen.direction, expected)
            window.isHidden = true
        }
    }

    /// WCAG: 4.5 for text, 3 for the large labels on filled buttons.
    func testStatusColoursCanBeReadInBothThemes() {
        let colours: [(String, Color)] = [
            ("nozzle", Theme.nozzle), ("bed", Theme.bed), ("printing", Theme.printing), ("paused", Theme.paused)
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for (name, colour) in colours {
                XCTAssertGreaterThan(contrast(colour, Color(uiColor: .secondarySystemGroupedBackground), style), 4.5, name)
            }
            for (name, colour) in colours + [("accent", Theme.accent)] {
                XCTAssertGreaterThan(contrast(Theme.onAccent, colour, style), 3, name)
            }
        }
    }

    private func contrast(_ one: Color, _ other: Color, _ style: UIUserInterfaceStyle) -> Double {
        func luminance(_ colour: Color) -> Double {
            var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            UIColor(colour).resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
                .getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            func linear(_ value: CGFloat) -> Double {
                value <= 0.04045 ? Double(value) / 12.92 : pow((Double(value) + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }
        let (a, b) = (luminance(one), luminance(other))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}
