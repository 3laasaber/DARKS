import SwiftUI

/// Bed levelling by `SCREWS_TILT_CALCULATE`: measure, turn, measure again.
struct ScrewsPanel: View {
    let session: CalibrationSession
    let isReady: Bool
    let perform: (String, BedCalibrationStore.Parameters) -> Void

    @EnvironmentObject private var store: BedCalibrationStore
    @State private var selection: String?
    /// Ticked off by hand. A tick is a note to yourself, not a measurement,
    /// so it is forgotten the moment the bed is measured again.
    @State private var turned: Set<String> = []

    private var data: CalibrationSession.Payload { session.data }
    private var measurement: ScrewMeasurement? { data.measurement }

    var body: some View {
        VStack(spacing: Theme.spacing) {
            if let measurement {
                verdict(measurement)
                map
                if let screw = selected(in: measurement) { instruction(screw, in: measurement) }
                measureButton("screws.remeasure")
                if let comparison = data.comparison { comparisonCard(comparison, measurement) }
                readings(measurement)
                WizardButton(
                    titleKey: measurement.level ? "screws.finish" : "screws.finish_anyway", systemImage: "checkmark",
                    tint: Theme.printing, isProminent: measurement.level,
                    isEnabled: store.canAct && session.allows("finish")
                ) { perform("finish", .init()) }
            } else {
                map
                VStack(alignment: .leading, spacing: 10) {
                    Text(localized: "calib.what_happens").font(.headline)
                    ForEach(1...3, id: \.self) { index in
                        InstructionRow(systemImage: "\(index).circle.fill", textKey: "screws.measure.\(index)")
                    }
                }
                .card()
                measureButton("screws.measure")
            }
        }
        .onAppear { selectNext() }
        .onChange(of: measurement?.measuredAt) { _, _ in
            turned = []
            selection = nil
            selectNext()
            if measurement?.level == true { Haptics.success() }
        }
    }

    private func measureButton(_ titleKey: String) -> some View {
        WizardButton(
            titleKey: titleKey, systemImage: "scope",
            isProminent: measurement?.level != true,
            isEnabled: isReady && session.allows("measure"),
            isWorking: session.isBusy && !session.abortRequested
        ) { perform("measure", .init()) }
    }

    // MARK: - Map

    private var map: some View {
        VStack(alignment: .leading, spacing: 10) {
            BedMapView(pins: pins, bounds: data.bounds, selection: $selection)
            if let thread = data.thread {
                Text(L.t("screws.thread", Readout.isolated(thread.size), Readout.step(thread.pitchMM)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .card()
    }

    private var pins: [BedMapView.Pin] {
        if let measurement {
            return measurement.screws.map { screw in
                let isDone = !screw.needsTurn || turned.contains(screw.id)
                return .init(
                    id: screw.id, index: screw.index, label: label(screw), x: screw.bedX, y: screw.bedY,
                    isBase: screw.isBase, direction: screw.needsTurn ? screw.direction : "",
                    caption: screw.isBase ? L.t("screws.base") : (screw.needsTurn ? Self.clock(screw) : ""),
                    tint: screw.isBase ? Theme.accent : (isDone ? Theme.printing : Self.tint(screw)),
                    isDone: isDone
                )
            }
        }
        return (data.layout ?? []).map { screw in
            .init(
                id: screw.id, index: screw.index,
                label: ScrewNaming.label(
                    name: screw.name, named: screw.named, x: screw.bedX, y: screw.bedY, bounds: data.bounds
                ),
                x: screw.bedX, y: screw.bedY, caption: "", tint: Theme.accent
            )
        }
    }

    private func label(_ screw: ScrewReading) -> String {
        ScrewNaming.label(
            name: screw.name, named: screw.named, x: screw.bedX, y: screw.bedY, bounds: data.bounds
        )
    }

    /// Klipper's own notation, 01:15 - a turn and fifteen minutes of a clock.
    static func clock(_ screw: ScrewReading) -> String {
        String(format: "%02d:%02d", screw.fullTurns, screw.minutes)
    }

    static func tint(_ screw: ScrewReading) -> Color {
        screw.totalMinutes >= 30 ? Theme.danger : Theme.paused
    }

    // MARK: - One screw at a time

    private func selected(in measurement: ScrewMeasurement) -> ScrewReading? {
        measurement.screws.first { $0.id == selection }
    }

    /// The furthest out first: it moves its neighbours the most.
    private func selectNext() {
        guard let measurement else { return }
        selection = measurement.screws
            .filter { $0.needsTurn && !turned.contains($0.id) }
            .max { $0.totalMinutes < $1.totalMinutes }?.id
            ?? selection ?? measurement.screws.first { $0.isBase }?.id
    }

    private func instruction(_ screw: ScrewReading, in measurement: ScrewMeasurement) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                if screw.needsTurn {
                    Image(systemName: screw.isClockwise ? "arrow.clockwise.circle.fill" : "arrow.counterclockwise.circle.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(Self.tint(screw))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(label(screw)).font(.title3.weight(.bold))
                    Text(sentence(screw))
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if let delta = screw.deltaMM, !screw.isBase {
                InfoRow(titleKey: "screws.height_vs_base", value: Readout.mm(delta, signed: true))
            }
            if screw.needsTurn {
                if screw.isHigh {
                    Text(localized: "screws.direction_note")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(localized: "screws.tight_note")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WizardButton(
                    titleKey: turned.contains(screw.id) ? "screws.turned.undo" : "screws.turned",
                    systemImage: turned.contains(screw.id) ? "arrow.uturn.backward" : "checkmark",
                    tint: Theme.printing, isProminent: !turned.contains(screw.id)
                ) {
                    Haptics.impact(.light)
                    if turned.remove(screw.id) == nil {
                        turned.insert(screw.id)
                        selectNext()
                    }
                }
                if measurement.screws.allSatisfy({ !$0.needsTurn || turned.contains($0.id) }) {
                    Label(L.t("screws.all_turned"), systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .card(tint: screw.needsTurn ? Self.tint(screw) : Theme.printing)
    }

    private func sentence(_ screw: ScrewReading) -> String {
        if screw.isBase { return L.t("screws.base.explain") }
        guard screw.needsTurn else { return L.t("screws.within_tolerance") }
        let turn = Readout.turn(full: screw.fullTurns, minutes: screw.minutes)
        return L.t(screw.isHigh ? "screws.tighten" : "screws.loosen", turn)
    }

    // MARK: - Results

    private func verdict(_ measurement: ScrewMeasurement) -> some View {
        HStack(spacing: 12) {
            Image(systemName: measurement.level ? "checkmark.seal.fill" : "dial.medium.fill")
                .font(.title)
                .foregroundStyle(measurement.level ? Theme.printing : Theme.paused)
            VStack(alignment: .leading, spacing: 3) {
                Text(measurement.level ? L.t("screws.level") : L.t("screws.pending", measurement.pending))
                    .font(.headline)
                Text(L.t("screws.spread", Readout.mm(measurement.spreadMM)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .card(tint: measurement.level ? Theme.printing : Theme.paused)
    }

    private func comparisonCard(_ comparison: ScrewComparison, _ measurement: ScrewMeasurement) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized: "screws.comparison").font(.headline)
            HStack {
                Text(Readout.mm(comparison.spreadBefore)).foregroundStyle(.secondary)
                Image(systemName: "arrow.forward").foregroundStyle(.secondary)
                Text(Readout.mm(comparison.spreadAfter)).fontWeight(.bold)
                Spacer()
            }
            .font(.title3.monospacedDigit())
            ForEach(comparison.screws) { row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: row.improved ? "arrow.down.right" : (row.afterMinutes > row.beforeMinutes ? "arrow.up.right" : "equal"))
                        .foregroundStyle(row.improved ? Theme.printing : (row.afterMinutes > row.beforeMinutes ? Theme.danger : .secondary))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(name(of: row.id, in: measurement)).font(.subheadline)
                        if row.reversed {
                            Text(localized: "screws.overshot").font(.caption).foregroundStyle(Theme.paused)
                        }
                    }
                    Spacer()
                    Text(L.t("screws.minutes_change", row.beforeMinutes, row.afterMinutes))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .card()
    }

    private func name(of id: String, in measurement: ScrewMeasurement) -> String {
        measurement.screws.first { $0.id == id }.map(label) ?? id
    }

    private func readings(_ measurement: ScrewMeasurement) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized: "screws.readings").font(.headline)
            ForEach(measurement.screws) { screw in
                Button {
                    selection = screw.id
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(label(screw)).font(.subheadline.weight(selection == screw.id ? .bold : .regular))
                            Text(Readout.point(x: screw.bedX, y: screw.bedY))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(Readout.mm(screw.z)).font(.subheadline.monospacedDigit())
                            Text(screw.isBase ? L.t("screws.base") : Self.clock(screw))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .card()
    }
}

/// Bed levelling with paper, for printers with `[bed_screws]` and no probe to
/// measure with. Klipper drives the nozzle from screw to screw.
struct PaperScrewsPanel: View {
    let session: CalibrationSession
    let isReady: Bool
    let perform: (String, BedCalibrationStore.Parameters) -> Void

    @EnvironmentObject private var store: BedCalibrationStore
    @State private var selection: String?
    @State private var trustsOffset = false

    private var layout: [BedScrew] { session.data.layout ?? [] }

    var body: some View {
        VStack(spacing: Theme.spacing) {
            BedMapView(pins: pins, bounds: session.data.bounds, selection: $selection).card()
            if session.phase == "adjust" { adjust } else { prepare }
        }
        .onChange(of: session.data.currentScrew, initial: true) { _, current in
            guard let current, layout.indices.contains(current) else { return }
            selection = layout[current].id
        }
    }

    private var pins: [BedMapView.Pin] {
        layout.enumerated().map { offset, screw in
            let isCurrent = session.phase == "adjust" && offset == session.data.currentScrew
            return .init(
                id: screw.id, index: screw.index, label: label(screw), x: screw.bedX, y: screw.bedY,
                caption: isCurrent ? L.t("paperscrews.here") : "",
                tint: isCurrent ? Theme.nozzle : Theme.accent
            )
        }
    }

    private func label(_ screw: BedScrew) -> String {
        ScrewNaming.label(
            name: screw.name, named: screw.named, x: screw.bedX, y: screw.bedY, bounds: session.data.bounds
        )
    }

    /// The nozzle goes to Z0 at every screw, so a wrong Z offset is a scratch
    /// at every screw. It is asked about here because nothing can check it.
    private var prepare: some View {
        VStack(spacing: Theme.spacing) {
            VStack(alignment: .leading, spacing: 12) {
                Label(L.t("paperscrews.offset.title"), systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(Theme.paused)
                Text(localized: "paperscrews.offset.body")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(isOn: $trustsOffset) {
                    Text(localized: "paperscrews.offset.toggle")
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .tint(Theme.printing)
            }
            .card(tint: Theme.paused)
            WizardButton(
                titleKey: "paperscrews.begin", systemImage: "house.fill",
                isEnabled: isReady && trustsOffset && session.allows("begin"), isWorking: session.isBusy
            ) { perform("begin", .init(offsetTrusted: true)) }
        }
    }

    private var adjust: some View {
        VStack(spacing: Theme.spacing) {
            VStack(alignment: .leading, spacing: 10) {
                if let current = session.data.currentScrew, layout.indices.contains(current) {
                    Text(label(layout[current])).font(.title3.weight(.bold))
                }
                Text(L.t("paperscrews.accepted", session.data.acceptedScrews ?? 0, layout.count))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                InstructionRow(systemImage: "doc.plaintext", textKey: "paperscrews.how")
                InstructionRow(systemImage: "arrow.triangle.2.circlepath", textKey: "paperscrews.repeat")
            }
            .card()
            WizardButton(
                titleKey: "paperscrews.ok", systemImage: "checkmark", tint: Theme.printing,
                isEnabled: isReady && session.allows("screw_ok"), isWorking: session.isBusy
            ) { perform("screw_ok", .init()) }
            WizardButton(
                titleKey: "paperscrews.adjusted", systemImage: "dial.medium", isProminent: false,
                isEnabled: isReady && session.allows("screw_adjusted")
            ) { perform("screw_adjusted", .init()) }
        }
    }
}
