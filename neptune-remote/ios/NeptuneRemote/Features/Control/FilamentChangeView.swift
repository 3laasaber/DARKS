import SwiftUI

/// Loading and unloading, one step at a time: heat, swap, clear the old colour.
///
/// Uses the printer's own LOAD_FILAMENT / UNLOAD_FILAMENT when printer.cfg has
/// them. Nothing here heats or moves until its own button is pressed.
struct FilamentChangeView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var printer: PrinterStore

    @State private var working: Job?

    private enum Job { case load, unload, purge }

    private var snapshot: PrinterSnapshot { printer.snapshot }
    private var minimum: Double { printer.minimumExtrusionTemperature }

    /// Hot enough to melt, and not still far below what was asked for.
    private var isHot: Bool {
        snapshot.nozzleActual >= max(minimum, snapshot.nozzleTarget - 5)
    }
    private var canPush: Bool { isHot && printer.canUseExtruder && working == nil && !printer.isBusy }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacing) {
                if snapshot.state == .printing {
                    notice("filament.change.printing", symbol: "printer.fill")
                } else if snapshot.state == .paused {
                    notice("filament.change.paused", symbol: "pause.circle.fill")
                }
                heatCard
                swapCard
                purgeCard
            }
            .padding(.horizontal)
            .padding(.bottom, 32)
        }
        .background(Theme.pageFill)
        .navigationTitle(L.t("filament.change.title"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func notice(_ key: String, symbol: String) -> some View {
        Label(L.t(key), systemImage: symbol)
            .font(.subheadline)
            .foregroundStyle(Theme.paused)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card(tint: Theme.paused)
    }

    // MARK: - 1. Heat

    private var heatCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("filament.change.heat", systemImage: "1.circle.fill")
            Text(localized: "filament.change.heat.explain")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .firstTextBaseline) {
                Text(Format.temperature(snapshot.nozzleActual))
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if snapshot.nozzleTarget > 0 {
                    Text(L.t("filament.change.target", Format.temperatureShort(snapshot.nozzleTarget)))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: isHot ? "checkmark.circle.fill" : "thermometer.medium")
                    .font(.title2)
                    .foregroundStyle(isHot ? Theme.printing : Theme.nozzle)
            }
            .accessibilityElement(children: .combine)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
                ForEach(settings.temperaturePresets) { preset in
                    Button {
                        Haptics.impact(.light)
                        Task { await printer.setNozzleTarget(preset.nozzle) }
                    } label: {
                        VStack(spacing: 2) {
                            Text(preset.name).font(.subheadline.weight(.semibold))
                            Text(Format.temperatureShort(preset.nozzle)).font(.caption)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(abs(snapshot.nozzleTarget - preset.nozzle) < 0.5 ? Theme.nozzle : Theme.accent)
                }
            }
            .disabled(!printer.canUseExtruder)

            if snapshot.nozzleTarget > 0, !snapshot.isActive {
                Button {
                    Task { await printer.setNozzleTarget(0) }
                } label: {
                    Label(L.t("filament.change.heater_off"), systemImage: "power")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
            }
        }
        .card()
    }

    // MARK: - 2. Swap

    private var swapCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("filament.change.swap", systemImage: "2.circle.fill")
            step("filament.change.unload", explain: "filament.change.unload.explain",
                 macro: "UNLOAD_FILAMENT", symbol: "arrow.up.circle.fill", job: .unload)
            Divider()
            step("filament.change.load", explain: "filament.change.load.explain",
                 macro: "LOAD_FILAMENT", symbol: "arrow.down.circle.fill", job: .load)
            if !isHot {
                Label(L.t("filament.change.wait_heat"), systemImage: "thermometer.snowflake")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .card()
    }

    private func step(_ title: String, explain: String, macro: String, symbol: String, job: Job) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(localized: explain)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            button(title, symbol: symbol, job: job)
            if printer.capabilities.macro(named: macro) != nil {
                Text(L.t("filament.change.uses_macro", macro))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 3. Purge

    private var purgeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("filament.change.purge", systemImage: "3.circle.fill")
            Text(localized: "filament.change.purge.explain")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            button("filament.change.purge.action", symbol: "drop.fill", job: .purge)
        }
        .card()
    }

    private func button(_ title: String, symbol: String, job: Job) -> some View {
        Button {
            Haptics.impact(.medium)
            Task { await run(job) }
        } label: {
            HStack(spacing: 8) {
                if working == job { ProgressView().controlSize(.small) } else { Image(systemName: symbol) }
                Text(localized: title)
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canPush)
    }

    private func run(_ job: Job) async {
        guard working == nil else { return }
        working = job
        defer { working = nil }
        switch job {
        case .load: await printer.loadFilament()
        case .unload: await printer.unloadFilament()
        case .purge: await printer.extrude(length: 20, speedMMPerSecond: 3)
        }
    }
}
