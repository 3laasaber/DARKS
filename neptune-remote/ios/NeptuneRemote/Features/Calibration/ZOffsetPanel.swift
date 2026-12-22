import SwiftUI

/// The paper test, one confirmed nudge at a time.
struct ZOffsetPanel: View {
    let session: CalibrationSession
    let isReady: Bool
    let perform: (String, BedCalibrationStore.Parameters) -> Void

    @EnvironmentObject private var store: BedCalibrationStore
    @State private var step = 0.1
    @State private var confirmingAccept = false

    private var data: CalibrationSession.Payload { session.data }

    var body: some View {
        switch session.phase {
        case "homed": probePanel
        case "adjust": adjustPanel
        default: homePanel
        }
    }

    // MARK: - Home, then probe

    private var homePanel: some View {
        VStack(spacing: Theme.spacing) {
            whatHappens(["calib.z.home.1", "calib.z.home.2", "calib.z.home.3"])
            WizardButton(
                titleKey: "calib.z.home", systemImage: "house.fill",
                isEnabled: isReady && session.allows("home"), isWorking: session.busy == "homing"
            ) { perform("home", .init()) }
        }
    }

    private var probePanel: some View {
        VStack(spacing: Theme.spacing) {
            Label(L.t("calib.z.homed"), systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.printing)
                .frame(maxWidth: .infinity, alignment: .leading)
            whatHappens(["calib.z.probe.1", "calib.z.probe.2", "calib.z.probe.3"])
            WizardButton(
                titleKey: "calib.z.probe", systemImage: "arrow.down.to.line",
                isEnabled: isReady && session.allows("probe"),
                isWorking: ["probing", "homing"].contains(session.busy)
            ) { perform("probe", .init()) }
        }
    }

    private func whatHappens(_ keys: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized: "calib.what_happens").font(.headline)
            ForEach(Array(keys.enumerated()), id: \.offset) { index, key in
                InstructionRow(systemImage: "\(index + 1).circle.fill", textKey: key)
            }
        }
        .card()
    }

    // MARK: - Paper

    private var adjustPanel: some View {
        VStack(spacing: Theme.spacing) {
            VStack(spacing: 14) {
                PaperTestPicture(height: data.zPosition ?? 0)
                VStack(spacing: 2) {
                    Text(localized: "calib.z.position").font(.caption).foregroundStyle(.secondary)
                    Text(Readout.mm(data.zPosition))
                        .font(.system(size: 40, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(.neptune, value: data.zPosition)
                    lastMove
                }
            }
            .frame(maxWidth: .infinity)
            .card()

            stepPicker
            moveButtons
            paperGuide

            WizardButton(
                titleKey: "calib.z.accept", systemImage: "checkmark", tint: Theme.printing,
                isEnabled: store.canAct && session.allows("accept") && hasLowered,
                isWorking: session.busy == "accepting"
            ) { confirmingAccept = true }
            if !hasLowered {
                Text(localized: "calib.not_lowered")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: data.zPosition) { _, _ in Haptics.impact(.soft) }
        .confirmationDialog(
            L.t("calib.z.accept.confirm"), isPresented: $confirmingAccept, titleVisibility: .visible
        ) {
            Button(L.t("calib.z.accept.yes")) { perform("accept", .init()) }
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: {
            Text(localized: "calib.z.accept.message")
        }
    }

    private var hasLowered: Bool {
        guard let position = data.zPosition, let start = data.zStart else { return false }
        return position < start - 0.000001
    }

    @ViewBuilder
    private var lastMove: some View {
        if let move = data.lastMove {
            Text(move.noChange
                 ? L.t("calib.z.no_change")
                 : L.t("calib.z.moved", Readout.mm(move.actual, signed: true)))
                .font(.caption.weight(.medium))
                .foregroundStyle(move.noChange ? Theme.paused : .secondary)
        }
    }

    private var steps: [CalibrationSession.Step] {
        // The two approach steps exist only while there is room for them.
        (data.steps ?? []).filter { !$0.approach || $0.down }
    }

    private var selected: CalibrationSession.Step? {
        steps.first { abs($0.size - step) < 0.0001 } ?? steps.last { !$0.approach }
    }

    private var stepPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized: "calib.z.step").font(.subheadline.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], spacing: 8) {
                ForEach(steps) { item in
                    let isSelected = selected?.size == item.size
                    Button {
                        step = item.size
                        Haptics.selection()
                    } label: {
                        VStack(spacing: 1) {
                            Text(Readout.step(item.size)).font(.headline.monospacedDigit())
                            if item.approach {
                                Text(localized: "calib.z.approach").font(.caption2)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .foregroundStyle(isSelected ? Theme.onAccent : Color.primary)
                        .background(
                            isSelected ? Theme.accent : Color.primary.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .card()
    }

    private var moveButtons: some View {
        HStack(spacing: 12) {
            moveButton(
                "calib.z.up", "calib.z.up.hint", "arrow.up", tint: Theme.accent,
                allowed: selected?.up == true, sign: 1
            )
            moveButton(
                "calib.z.down", "calib.z.down.hint", "arrow.down", tint: Theme.nozzle,
                allowed: selected?.down == true, sign: -1
            )
        }
    }

    private func moveButton(
        _ title: String, _ hint: String, _ symbol: String, tint: Color, allowed: Bool, sign: Double
    ) -> some View {
        let enabled = isReady && allowed && session.allows("move")
        return Button {
            guard let size = selected?.size else { return }
            perform("move", .init(delta: sign * size))
        } label: {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 30, weight: .heavy))
                Text(localized: title).font(.title3.weight(.bold))
                Text(L.t(hint, Readout.step(selected?.size ?? step)))
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .opacity(0.9)
            }
            .frame(maxWidth: .infinity, minHeight: 124)
            .padding(8)
            .foregroundStyle(Theme.onAccent)
            .background(tint, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(L.t(title) + " " + L.t(hint, Readout.step(selected?.size ?? step)))
    }

    private var paperGuide: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized: "calib.z.paper").font(.headline)
            InstructionRow(systemImage: "arrow.down", textKey: "calib.z.paper.loose", tint: Theme.nozzle)
            InstructionRow(systemImage: "checkmark", textKey: "calib.z.paper.right", tint: Theme.printing)
            InstructionRow(systemImage: "arrow.up", textKey: "calib.z.paper.tight", tint: Theme.accent)
        }
        .card()
    }
}

/// Nozzle, paper, bed - with the gap drawn from the height Klipper reports.
///
/// The gap is logarithmic: the last tenth of a millimetre is the part that
/// matters, and at true scale it would be one pixel.
struct PaperTestPicture: View {
    let height: Double

    @State private var slide = false

    static func gap(_ height: Double) -> CGFloat {
        CGFloat(min(78, 11 * log2(1 + max(0, height) * 20)))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 6)
                .fill(LinearGradient(colors: [Color.gray.opacity(0.55), Color.gray.opacity(0.3)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(height: 18)
                .overlay {
                    Text(localized: "calib.z.bed").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                }

            // The sheet, sliding to and fro as a hand would move it.
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.white)
                .frame(width: 170, height: 5)
                .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                .overlay(alignment: .leading) {
                    Text(localized: "calib.z.sheet")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .offset(y: -13)
                }
                .offset(x: slide ? 14 : -14, y: -18)
                .animation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true), value: slide)

            NozzleShape()
                .fill(LinearGradient(colors: [Theme.emberWarm, Theme.emberHot],
                                     startPoint: .leading, endPoint: .trailing))
                .frame(width: 54, height: 58)
                .offset(y: -23 - Self.gap(height))
                .animation(.spring(duration: 0.35), value: height)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 166, alignment: .bottom)
        .environment(\.layoutDirection, .leftToRight)
        .onAppear { slide = true }
        .accessibilityHidden(true)
    }
}

struct NozzleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRoundedRect(
            in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height * 0.55),
            cornerSize: CGSize(width: 6, height: 6)
        )
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.minY + rect.height * 0.5))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.12, y: rect.minY + rect.height * 0.5))
        path.addLine(to: CGPoint(x: rect.midX + 5, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX - 5, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
