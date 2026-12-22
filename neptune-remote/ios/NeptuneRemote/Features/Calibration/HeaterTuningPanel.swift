import SwiftUI

/// Klipper's PID test for one heater at a time.
///
/// It heats and moves nothing. Klipper answers only when the test is over and
/// takes no order in between, so while it runs this shows the real temperature
/// and says plainly what the one way to stop it is.
struct HeaterTuningPanel: View {
    let session: CalibrationSession
    let isReady: Bool
    let perform: (String, BedCalibrationStore.Parameters) -> Void

    @EnvironmentObject private var store: BedCalibrationStore
    @EnvironmentObject private var printer: PrinterStore

    @State private var heaterID: String?
    @State private var target = 0.0
    @State private var confirming = false

    private var heaters: [Heater] { session.data.heaters ?? [] }
    private var tuned: [TunedHeater] { session.data.tuned ?? [] }
    private var heater: Heater? { heaters.first { $0.id == heaterID } ?? heaters.first }

    var body: some View {
        VStack(spacing: Theme.spacing) {
            if let tuning = session.data.tuning {
                running(tuning)
            } else {
                ForEach(tuned) { result($0) }
                if !tuned.isEmpty { saving }
                if session.allows("tune") { chooser }
                if session.allows("discard") {
                    WizardButton(
                        titleKey: "calib.discard", tint: .secondary, isProminent: false,
                        isEnabled: store.canAct
                    ) { perform("discard", .init()) }
                }
            }
        }
        .onAppear { selectNext() }
        .onChange(of: tuned.count) { _, _ in selectNext() }
        .confirmationDialog(
            L.t("calib.pid.save.confirm"), isPresented: $confirming, titleVisibility: .visible
        ) {
            Button(L.t("calib.save.yes")) {
                perform("save", .init(confirm: true, expected: session.data.confirmToken))
            }
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: {
            Text(localized: "calib.save.restarts")
        }
    }

    /// The heater not done yet, at the temperature the Pi suggests for it.
    private func selectNext() {
        let next = heaters.first { heater in !tuned.contains { $0.id == heater.id } } ?? heaters.first
        heaterID = next?.id
        target = next?.target ?? 0
    }

    private func current(_ id: String) -> Double {
        id == "heater_bed" ? printer.snapshot.bedActual : printer.snapshot.nozzleActual
    }

    private func color(_ id: String) -> Color { id == "heater_bed" ? Theme.bed : Theme.nozzle }

    // MARK: - Choosing

    @ViewBuilder
    private var chooser: some View {
        if let heater {
            VStack(alignment: .leading, spacing: 14) {
                Text(localized: tuned.isEmpty ? "calib.pid.choose" : "calib.pid.another").font(.headline)
                if heaters.count > 1 {
                    Picker(L.t("calib.pid.choose"), selection: Binding(
                        get: { heater.id },
                        set: { id in
                            heaterID = id
                            target = heaters.first { $0.id == id }?.target ?? target
                        }
                    )) {
                        ForEach(heaters) { Text(localized: $0.titleKey).tag($0.id) }
                    }
                    .pickerStyle(.segmented)
                }
                HStack {
                    Text(localized: "calib.pid.target").font(.subheadline)
                    Spacer()
                    Text(Readout.isolated(Format.temperatureShort(target)))
                        .font(.title.weight(.heavy).monospacedDigit())
                        .foregroundStyle(color(heater.id))
                }
                Slider(value: $target, in: heater.minTarget...max(heater.maxTarget, heater.minTarget + 1), step: 1) {
                    Text(localized: "calib.pid.target")
                }
                .tint(color(heater.id))
                Text(localized: "calib.pid.target.note.\(heater.id)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if heater.control != "pid" {
                    InstructionRow(systemImage: "info.circle", textKey: "calib.pid.was_on_off")
                }
            }
            .card()
            WizardButton(
                titleKey: tuned.contains { $0.id == heater.id } ? "calib.pid.repeat" : "calib.pid.start",
                systemImage: "flame", isProminent: tuned.isEmpty,
                isEnabled: isReady && session.allows("tune")
            ) { perform("tune", .init(heater: heater.id, target: target.rounded())) }
        }
    }

    // MARK: - Running

    private func running(_ tuning: Tuning) -> some View {
        VStack(spacing: 14) {
            Text(localized: "calib.heater.\(tuning.heater)").font(.headline)
            Text(Readout.isolated(Format.temperature(current(tuning.heater))))
                .font(.system(size: 56, weight: .heavy, design: .rounded).monospacedDigit())
                .foregroundStyle(color(tuning.heater))
                .contentTransition(.numericText())
                .animation(.neptune, value: current(tuning.heater))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(L.t("calib.pid.around", Readout.isolated(Format.temperatureShort(tuning.target))))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Divider()
            InstructionRow(systemImage: "waveform.path.ecg", textKey: "calib.pid.running.1")
            InstructionRow(systemImage: "clock", textKey: "calib.pid.running.2")
            InstructionRow(
                systemImage: "exclamationmark.octagon", textKey: "calib.pid.running.3", tint: Theme.danger
            )
        }
        .frame(maxWidth: .infinity)
        .card(tint: color(tuning.heater))
    }

    // MARK: - Results

    private func result(_ row: TunedHeater) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L.t(row.titleKey), systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(color(row.id))
                Spacer()
                Text(Readout.isolated(Format.temperatureShort(row.target)))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text(verbatim: "")
                    Text(localized: "calib.review.old").foregroundStyle(.secondary)
                    Text(localized: "calib.review.new").foregroundStyle(.secondary)
                }
                .font(.caption)
                term("Kp", row.old?.kp, row.new.kp)
                term("Ki", row.old?.ki, row.new.ki)
                term("Kd", row.old?.kd, row.new.kd)
            }
            .frame(maxWidth: .infinity)
            Text(localized: "calib.pid.result.note")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .card()
    }

    private func term(_ name: String, _ old: Double?, _ new: Double) -> some View {
        GridRow {
            Text(verbatim: name).font(.subheadline.monospaced()).foregroundStyle(.secondary)
            Text(verbatim: old.map { String(format: "%.3f", $0) } ?? "—")
                .foregroundStyle(.secondary)
            Text(verbatim: String(format: "%.3f", new)).fontWeight(.bold)
        }
        .font(.subheadline.monospacedDigit())
    }

    @ViewBuilder
    private var saving: some View {
        SaveWarnings(alsoSaved: session.data.review?.alsoSaved ?? [])
        WizardButton(
            titleKey: "calib.pid.save", systemImage: "square.and.arrow.down", tint: Theme.printing,
            isEnabled: store.canAct && session.allows("save"),
            isWorking: ["saving", "restarting", "verifying"].contains(session.busy)
        ) { confirming = true }
    }
}
