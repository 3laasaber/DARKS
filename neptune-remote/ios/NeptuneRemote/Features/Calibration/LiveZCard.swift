import SwiftUI

/// The temporary Z adjustment, kept visibly apart from the saved one.
///
/// Two numbers move the first layer and they are constantly confused. This one
/// lives in Klipper's memory: it works immediately, mid-print included, and a
/// restart forgets it.
struct LiveZCard: View {
    @EnvironmentObject private var store: BedCalibrationStore
    @EnvironmentObject private var printer: PrinterStore

    @State private var step = 0.025
    @State private var openReview = false

    private var isEnabled: Bool {
        store.liveZ?.homed == true && !store.isSending && printer.linkState.acceptsCommands
            && store.activeSession == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.and.down.text.horizontal").foregroundStyle(Theme.accent)
                Text(localized: "livez.title").font(.headline)
                Spacer()
                Text(localized: "livez.temporary")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .foregroundStyle(Theme.paused)
                    .background(Theme.paused.opacity(0.15), in: Capsule())
            }
            Text(localized: "livez.explain")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let live = store.liveZ {
                InfoRow(titleKey: "livez.offset", value: Readout.mm(live.offset, signed: true))
                InfoRow(titleKey: "livez.saved", value: Readout.mm(live.probeOffset))
                if live.homed {
                    controls(live)
                } else {
                    Label(L.t("calib.not_homed"), systemImage: "house")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Text(localized: "livez.unavailable").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Button(L.t("common.retry")) { Task { await store.loadLiveZ() } }
                }
            }
        }
        .card()
        .task(id: printer.linkState) { await store.loadLiveZ() }
        .navigationDestination(isPresented: $openReview) { CalibrationWizardView(kind: .zApply) }
    }

    @ViewBuilder
    private func controls(_ live: LiveZ) -> some View {
        Picker(L.t("calib.z.step"), selection: $step) {
            ForEach(live.steps, id: \.self) { Text(Readout.step($0)).tag($0) }
        }
        .pickerStyle(.segmented)
        HStack(spacing: 10) {
            WizardButton(
                titleKey: "livez.up", systemImage: "arrow.up", isProminent: false,
                isEnabled: isEnabled && (live.offset ?? 0) + step <= live.limit + 0.0001
            ) { nudge(step) }
            WizardButton(
                titleKey: "livez.down", systemImage: "arrow.down", tint: Theme.nozzle, isProminent: false,
                isEnabled: isEnabled && (live.offset ?? 0) - step >= -live.limit - 0.0001
            ) { nudge(-step) }
        }
        if abs(live.offset ?? 0) > 0.0005 {
            Button {
                Task { openReview = await store.makeLiveZPermanent() }
            } label: {
                Label(L.t("livez.make_permanent"), systemImage: "square.and.arrow.down")
                    .font(.subheadline.weight(.medium))
            }
            .disabled(!isEnabled || live.printing || live.probeOffset == nil)
            if live.printing {
                Text(localized: "livez.permanent_after_print").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func nudge(_ delta: Double) {
        Haptics.impact(.light)
        Task { await store.adjustLiveZ(delta) }
    }
}
