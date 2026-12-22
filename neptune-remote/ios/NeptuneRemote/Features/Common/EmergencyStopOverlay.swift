import SwiftUI

/// The emergency stop, on every tab, always in the same place.
///
/// A tap asks first, because it is a big red button near a thumb. Holding it
/// does not ask: by the time someone is holding it down, they have decided.
struct EmergencyStopFloat: View {
    /// What a bar sharing the bottom corner has to leave free.
    static let clearance: CGFloat = 78
    private static let size: CGFloat = 56
    private static let holdSeconds = 0.6

    @EnvironmentObject private var printer: PrinterStore
    @State private var isConfirming = false
    @State private var isHolding = false

    /// The command may well not arrive. Said before the tap, not after it.
    private var isDoubtful: Bool {
        [.noNetwork, .piUnreachable, .moonrakerOffline, .authenticationFailed].contains(printer.linkState)
    }

    var body: some View {
        ZStack {
            Circle().fill(Theme.danger)
            Circle()
                .trim(from: 0, to: isHolding ? 1 : 0)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(3)
                .animation(isHolding ? .linear(duration: Self.holdSeconds) : .easeOut(duration: 0.15), value: isHolding)
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: Self.size, height: Self.size)
        .overlay(alignment: .topTrailing) {
            if isDoubtful {
                Image(systemName: "wifi.exclamationmark")
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(Color.black, in: Circle())
                    .offset(x: 4, y: -4)
            }
        }
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        .contentShape(Circle())
        .onTapGesture {
            Haptics.warning()
            isConfirming = true
        }
        .onLongPressGesture(minimumDuration: Self.holdSeconds) {
            stop()
        } onPressingChanged: { isHolding = $0 }
        .confirmationDialog(
            L.t("action.emergency_stop.confirm"), isPresented: $isConfirming, titleVisibility: .visible
        ) {
            Button(L.t("action.emergency_stop"), role: .destructive, action: stop)
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: {
            Text(localized: isDoubtful ? "estop.doubtful" : "action.emergency_stop.message")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L.t("action.emergency_stop"))
        .accessibilityHint(L.t(isDoubtful ? "estop.doubtful" : "estop.hold_hint"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { isConfirming = true }
    }

    private func stop() {
        Task { await printer.emergencyStop() }
    }
}

/// What came of it, over everything, until it is read.
struct EmergencyStopReportView: View {
    let status: EmergencyStopStatus

    @EnvironmentObject private var printer: PrinterStore
    @State private var isCuttingPower = false
    @State private var powerWasCut: Bool?

    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 16) {
                    icon
                    Text(localized: status.titleKey)
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                    Text(localized: status.messageKey)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if case .failed(let error?) = status {
                        Text(error.localizedDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if status != .sending { buttons }
                }
                .padding(24)
                .frame(maxWidth: 420)
                .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .padding(24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center)
        }
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder
    private var icon: some View {
        switch status {
        case .sending:
            ProgressView().controlSize(.large).tint(Theme.danger).frame(height: 60)
        case .stopped:
            Image(systemName: "checkmark.octagon.fill").font(.system(size: 56)).foregroundStyle(Theme.printing)
        case .acknowledged:
            Image(systemName: "questionmark.diamond.fill").font(.system(size: 56)).foregroundStyle(Theme.paused)
        case .failed:
            Image(systemName: "bolt.trianglebadge.exclamationmark.fill")
                .font(.system(size: 56)).foregroundStyle(Theme.danger)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        if status != .stopped {
            WizardButton(titleKey: "estop.retry", systemImage: "exclamationmark.octagon.fill", tint: Theme.danger) {
                Task { await printer.emergencyStop() }
            }
            // Only offered when something can actually switch the mains.
            if printer.power.available {
                WizardButton(
                    titleKey: "estop.cut_power", systemImage: "powerplug.fill", tint: Theme.danger,
                    isProminent: false, isWorking: isCuttingPower
                ) {
                    Task {
                        isCuttingPower = true
                        powerWasCut = await printer.powerOff(force: true)
                        isCuttingPower = false
                    }
                }
            }
            if let powerWasCut {
                Label(
                    L.t(powerWasCut ? "estop.power_cut" : "estop.power_not_cut"),
                    systemImage: powerWasCut ? "checkmark.circle.fill" : "xmark.octagon.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(powerWasCut ? Theme.printing : Theme.danger)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        WizardButton(titleKey: "estop.understood", isProminent: status == .stopped) {
            printer.emergencyStopStatus = nil
        }
    }
}
