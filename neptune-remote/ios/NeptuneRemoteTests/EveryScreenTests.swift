import SwiftUI
import XCTest
@testable import NeptuneRemote

/// Opens every screen for real, in both languages, in light and dark, on the
/// smallest and the largest iPhone.
///
/// With demo data, so nothing here can reach a printer. What it proves is that
/// a screen builds, finds every store it needs, survives the language being
/// switched, and draws something.
@MainActor
final class EveryScreenTests: XCTestCase {
    private static let screens: [(String, () -> AnyView)] = [
        ("History", { AnyView(HistoryView()) }),
        ("Insights", { AnyView(InsightsView()) }),
        ("Files", { AnyView(FilesView()) }),
        ("Support", { AnyView(SupportView()) }),
        ("Troubleshooting", { AnyView(TroubleshootingListView()) }),
        ("ErrorTranslator", { AnyView(ErrorTranslatorView()) }),
        ("Diagnostics", { AnyView(DiagnosticsView()) }),
        ("Backups", { AnyView(BackupsView()) }),
        ("NewOrder", { AnyView(NewOrderView()) }),
        ("Orders", { AnyView(OrdersView()) }),
        ("Customers", { AnyView(CustomersView()) }),
        ("NewCustomer", { AnyView(NewCustomerView()) }),
        ("ProductionBoard", { AnyView(ProductionBoardView()) }),
        ("Accounts", { AnyView(AccountsView()) }),
        ("BusinessHome", { AnyView(BusinessHomeView()) }),
        ("Expenses", { AnyView(ExpensesView()) }),
        ("NewExpense", { AnyView(NewExpenseView()) }),
        ("Settings", { AnyView(SettingsView()) }),
        ("CameraSettings", { AnyView(CameraSettingsView()) }),
        ("DeveloperSettings", { AnyView(DeveloperSettingsView()) }),
        ("NetworkDiagnostics", { AnyView(NetworkDiagnosticsView()) }),
        ("LibraryBackup", { AnyView(LibraryBackupView()) }),
        ("PrinterCapabilities", { AnyView(PrinterCapabilitiesView()) }),
        ("AlertSetupGuide", { AnyView(AlertSetupGuideView()) }),
        ("AlertSettings", { AnyView(AlertSettingsView()) }),
        ("ProbeCheck", { AnyView(ProbeCheckView()) }),
        ("CalibrationPrints", { AnyView(CalibrationPrintsView()) }),
        ("CalibrationHub", { AnyView(CalibrationHubView()) }),
        ("ZOffset", { AnyView(CalibrationWizardView(kind: .zOffset)) }),
        ("Screws", { AnyView(CalibrationWizardView(kind: .screws)) }),
        ("Mesh", { AnyView(CalibrationWizardView(kind: .mesh)) }),
        ("HeaterTuning", { AnyView(CalibrationWizardView(kind: .pid)) }),
        ("BedMesh", { AnyView(BedMeshScreen()) }),
        ("ConfigVersions", { AnyView(ConfigVersionsView()) }),
        ("FixMyPrinter", { AnyView(FixMyPrinterView()) }),
        ("PrinterHealth", { AnyView(PrinterHealthView()) }),
        ("FirstLayerCheck", { AnyView(FirstLayerCheckView()) }),
        ("MacroSuggestions", { AnyView(MacroSuggestionsView()) }),
        ("Control", { AnyView(ControlView()) }),
        ("Jog", { AnyView(JogView()) }),
        ("Speed", { AnyView(SpeedView()) }),
        ("Temperature", { AnyView(TemperatureView()) }),
        ("Terminal", { AnyView(TerminalView()) }),
        ("FilamentChange", { AnyView(FilamentChangeView()) }),
        ("IdeaFinder", { AnyView(IdeaFinderView()) }),
        ("ImportLink", { AnyView(ImportLinkView()) }),
        ("Library", { AnyView(LibraryView()) }),
        ("Printing", { AnyView(PrintingView()) }),
        ("SimpleHome", { AnyView(SimpleHomeView(showingSettings: .constant(false))) }),
        ("Home", { AnyView(HomeView(showingSettings: .constant(false))) }),
        ("SystemInfo", { AnyView(SystemInfoView()) }),
        ("Camera", { AnyView(CameraView()) }),
        ("Slice", { AnyView(SliceView()) }),
        ("SliceAdvanced", { AnyView(SliceAdvancedView()) }),
        ("Vision", { AnyView(VisionView()) }),
        ("Videos", { AnyView(VideosView()) }),
        ("TimelapseSettings", { AnyView(TimelapseSettingsView()) }),
        ("SetupWizard", { AnyView(SetupWizardView()) }),
        ("Filament", { AnyView(FilamentView()) }),
        ("AddSpool", { AnyView(AddSpoolView()) }),
        ("Queue", { AnyView(QueueView()) }),
        ("Maintenance", { AnyView(MaintenanceView()) }),
        ("Products", { AnyView(ProductsView()) }),
        ("Cost", { AnyView(CostView()) }),
        ("CostSettings", { AnyView(CostSettingsView()) })
    ]

    private static let small = CGSize(width: 320, height: 568)
    private static let large = CGSize(width: 440, height: 956)

    func testArabicOnTheSmallestPhoneInDark() throws { try open(.arabic, .dark, Self.small) }
    func testArabicOnTheLargestPhoneInLight() throws { try open(.arabic, .light, Self.large) }
    func testEnglishOnTheSmallestPhoneInLight() throws { try open(.english, .light, Self.small) }
    func testEnglishOnTheLargestPhoneInDark() throws { try open(.english, .dark, Self.large) }

    private func open(_ language: AppLanguage, _ scheme: ColorScheme, _ size: CGSize) throws {
        let environment = AppEnvironment()
        let settings = environment.settings
        let before = (settings.demoMode, settings.language, settings.notificationsEnabled)
        defer {
            settings.demoMode = before.0
            settings.language = before.1
            settings.notificationsEnabled = before.2
        }
        settings.notificationsEnabled = false
        settings.demoMode = true
        settings.language = language
        XCTAssertEqual(settings.layoutDirection, language == .arabic ? .rightToLeft : .leftToRight)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        defer { window.isHidden = true }

        for (name, screen) in Self.screens {
            let root = NavigationStack { screen() }
                .stores(of: environment)
                .environment(\.locale, settings.locale)
                .environment(\.layoutDirection, settings.layoutDirection)
                .environment(\.colorScheme, scheme)
            let controller = UIHostingController(rootView: root)
            window.rootViewController = controller
            window.isHidden = false
            controller.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let picture = Self.picture(of: controller.view)
            XCTAssertGreaterThan(Self.colours(in: picture), 3, "\(name) drew nothing")
            // CI keeps these: nobody working on this app has a Mac to look with.
            if let folder = ProcessInfo.processInfo.environment["SCREENS_DIR"] {
                let file = "\(folder)/\(language.rawValue)-\(Int(size.width))-\(name).jpg"
                try picture.jpegData(compressionQuality: 0.8)?.write(to: URL(fileURLWithPath: file))
            }
        }
    }

    private static func picture(of view: UIView) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
    }

    /// How many different colours a screen has, sampled coarsely. A blank one
    /// has one, or two with a bar.
    private static func colours(in image: UIImage) -> Int {
        let width = 64, height = 128
        var pixels = [UInt32](repeating: 0, count: width * height)
        guard let picture = image.cgImage else { return 0 }
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return Set(pixels).count
    }
}
