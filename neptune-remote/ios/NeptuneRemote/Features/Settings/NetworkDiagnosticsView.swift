import SwiftUI

struct NetworkDiagnosticsView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var printer: PrinterStore

    @State private var diagnostics: PrinterStore.Diagnostics?
    @State private var isRunning = false

    var body: some View {
        List {
            Section {
                LinkStateRow(state: printer.linkState)
            }

            if let link = diagnostics?.piLink { PiLinkSection(report: link) }

            Section {
                InfoRow(titleKey: "settings.host", value: settings.host)
                InfoRow(
                    titleKey: "diagnostics.moonraker_url",
                    value: settings.connection.moonrakerBaseURL?.absoluteString ?? "--"
                )
                InfoRow(
                    titleKey: "diagnostics.backend_url",
                    value: settings.connection.backendBaseURL?.absoluteString ?? "--"
                )
            } header: {
                Text(localized: "diagnostics.endpoints")
            }

            Section {
                ConnectionTestPanel(diagnostics: diagnostics, isTesting: isRunning)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)

                resultRow("diagnostics.slicer_available", diagnostics?.slicerAvailable)

                Button {
                    Task { await run() }
                } label: {
                    HStack {
                        if isRunning { ProgressView().controlSize(.small) }
                        Text(localized: "diagnostics.run")
                    }
                }
            } header: {
                Text(localized: "diagnostics.checks")
            }

            Section {
                ForEach(1...5, id: \.self) { step in
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(step)")
                            .font(.caption.weight(.bold))
                            .frame(width: 20, height: 20)
                            .background(Theme.accent.opacity(0.18), in: Circle())
                        Text(localized: "diagnostics.tailscale.step\(step)")
                            .font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text(localized: "diagnostics.tailscale")
            } footer: {
                Text(localized: "diagnostics.tailscale.footer")
            }
        }
        .navigationTitle(L.t("diagnostics.title"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await run() }
    }

    private func resultRow(_ key: String, _ value: Bool?) -> some View {
        HStack {
            Text(localized: key)
            Spacer()
            if let value {
                Label(
                    L.t(value ? "status.ok" : "status.failed"),
                    systemImage: value ? "checkmark.circle.fill" : "xmark.circle.fill"
                )
                .font(.subheadline.weight(.medium))
                .foregroundStyle(value ? Theme.printing : Theme.danger)
            } else {
                Text("—").foregroundStyle(.secondary)
            }
        }
    }

    private func run() async {
        isRunning = true
        defer { isRunning = false }
        diagnostics = await printer.runDiagnostics()
    }
}

/// Where the chain phone -> Pi -> Moonraker -> Klipper is broken, and what to
/// do about that link.
struct LinkStateRow: View {
    let state: PrinterStore.LinkState

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: state == .ready ? "checkmark.seal.fill" : (state.isFault ? "exclamationmark.triangle.fill" : "hourglass"))
                .font(.title2)
                .foregroundStyle(state == .ready ? Theme.printing : (state.isFault ? Theme.danger : Theme.paused))
            VStack(alignment: .leading, spacing: 4) {
                Text(localized: state.localizationKey).font(.headline)
                Text(localized: state.hintKey)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}

/// What the Pi found when it checked its own side.
struct PiLinkSection: View {
    let report: ConnectionReport

    var body: some View {
        Section {
            Text(localized: report.verdictKey)
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            ForEach(report.steps) { step in
                HStack(spacing: 10) {
                    Image(systemName: icon(step.state)).foregroundStyle(tint(step.state))
                    Text(localized: "diagnose.step.\(step.id)")
                    Spacer()
                }
                .font(.subheadline)
            }
            InfoRow(titleKey: "diagnose.url", value: Readout.isolated(report.url))
        } header: {
            Text(localized: "diagnose.title")
        } footer: {
            // The one address that looks wrong and is not.
            if report.isLoopback { Text(localized: "diagnose.loopback") }
        }
    }

    private func icon(_ state: String) -> String {
        switch state {
        case "ok": return "checkmark.circle.fill"
        case "skipped", "": return "minus.circle"
        default: return "xmark.circle.fill"
        }
    }

    private func tint(_ state: String) -> Color {
        switch state {
        case "ok": return Theme.printing
        case "skipped", "": return .secondary
        default: return Theme.danger
        }
    }
}
