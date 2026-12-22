import SwiftUI

/// Shows what the printer said back, from wherever you were standing.
///
/// Every command in this app records its outcome on `PrinterStore` - a failure
/// on `lastError`, a note on `lastMessage`. Three screens displayed the first
/// one and **nothing at all displayed the second**, so a command sent from the
/// temperature screen, the speed screen, a calibration screen or a card could
/// be rejected by Klipper and leave no trace anywhere.
///
/// That is how "I press print and nothing happens" happened, and fixing it one
/// screen at a time would only mean the next screen someone adds has the bug
/// again. So it is presented once, at the root, above every tab.
///
/// Errors stay until dismissed or until the next command succeeds, except a
/// request that simply got no answer, which fades - `send`
/// clears `lastError` on success, so the banner disappears the moment the
/// printer is answering again. Notes fade on their own: "started benchy.gcode"
/// does not need acknowledging.
struct PrinterFeedback: ViewModifier {
    @EnvironmentObject private var printer: PrinterStore
    /// Failures from every other store. PrinterStore reports here too, but its
    /// own property is read directly so the banner can be dismissed and so a
    /// successful command clears it.
    @EnvironmentObject private var errors: ErrorSink

    /// Long enough to read a clamped-temperature note in a second language,
    /// short enough not to sit over the tab bar.
    private static let noteSeconds: UInt64 = 5
    private static let tabBarHeight: CGFloat = 49
    /// Lets the last row of any list scroll clear of the emergency stop.
    private static let bottomClearance: CGFloat = 70

    @State private var showsDiagnostics = false

    func body(content: Content) -> some View {
        // The strip goes above the screen, not over it, so it never hides a
        // title or a back button. It cannot be dismissed, because it is a
        // condition rather than an event: while it is true, every number below
        // it is history. The bottom banners are for things that happened.
        VStack(spacing: 0) {
            linkStrip
            content.contentMargins(.bottom, Self.bottomClearance, for: .scrollContent)
        }
            .animation(.easeOut(duration: 0.25), value: strip)
            .overlay(alignment: .bottom) {
                VStack(spacing: 10) {
                    if let error = printer.lastError {
                        banner(
                            text: error.localizedDescription,
                            detail: error.technicalDetail,
                            symbol: "exclamationmark.triangle.fill",
                            tint: Theme.danger
                        ) {
                            printer.lastError = nil
                            errors.latest = nil
                        }
                        .task(id: error) {
                            guard await Self.outlives(error) else { return }
                            if printer.lastError == error { printer.lastError = nil }
                        }
                    } else if let error = errors.latest {
                        // Anything from the other stores - slicing, library,
                        // camera, inventory, the doctor. Fifteen screens ran
                        // commands and showed nothing when they failed.
                        banner(
                            text: error.localizedDescription,
                            detail: error.technicalDetail,
                            symbol: "exclamationmark.triangle.fill",
                            tint: Theme.danger
                        ) {
                            errors.latest = nil
                        }
                        .task(id: error) {
                            guard await Self.outlives(error) else { return }
                            if errors.latest == error { errors.latest = nil }
                        }
                    }
                    if let message = printer.lastMessage {
                        banner(
                            text: message,
                            symbol: "info.circle.fill",
                            tint: Theme.accent
                        ) {
                            printer.lastMessage = nil
                        }
                        .task(id: message) {
                            try? await Task.sleep(nanoseconds: Self.noteSeconds * 1_000_000_000)
                            guard !Task.isCancelled else { return }
                            // Only clear the note this task was started for; a
                            // newer one must get its own full time on screen.
                            if printer.lastMessage == message { printer.lastMessage = nil }
                        }
                    }
                    HStack {
                        Spacer()
                        EmergencyStopFloat()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, Self.tabBarHeight + 6)
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .animation(.easeOut(duration: 0.25), value: printer.lastError)
                .animation(.easeOut(duration: 0.25), value: errors.latest)
                .animation(.easeOut(duration: 0.25), value: printer.lastMessage)
            }
            .overlay {
                if let status = printer.emergencyStopStatus {
                    EmergencyStopReportView(status: status).transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: printer.emergencyStopStatus)
            .appSheet(isPresented: $showsDiagnostics) {
                NavigationStack {
                    NetworkDiagnosticsView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(L.t("common.close")) { showsDiagnostics = false }
                            }
                        }
                }
            }
    }

    /// One request that got no answer is an event, and the strip above says
    /// whether the link itself is down. Left up, "timed out" sat over a
    /// calibration that had long since carried on. A refusal stays until read.
    private static func outlives(_ error: APIError) async -> Bool {
        guard error.isTransportFailure else { return false }
        try? await Task.sleep(nanoseconds: 2 * noteSeconds * 1_000_000_000)
        return !Task.isCancelled
    }

    /// "These numbers are old." Shown whenever the last reading has aged past
    /// the point where presenting it as live would be a lie.
    ///
    /// The app used to keep the last temperatures it had on screen forever after
    /// the connection dropped, with nothing to distinguish a bed reading one
    /// second old from one three minutes old - and the difference between those
    /// two is whether it is safe to put your hand in the machine.
    ///
    /// A broken link outranks old numbers: it is the reason for them.
    private enum Strip: Equatable {
        case link(PrinterStore.LinkState)
        case stale
    }

    private var strip: Strip? {
        if printer.linkState.isFault { return .link(printer.linkState) }
        return printer.isSnapshotStale ? .stale : nil
    }

    @ViewBuilder
    private var linkStrip: some View {
        switch strip {
        case .link(let state):
            Button {
                showsDiagnostics = true
            } label: {
                stripLabel(
                    L.t(state.localizationKey), symbol: "exclamationmark.triangle.fill",
                    tint: Theme.danger, action: L.t("link.diagnose")
                )
            }
            .buttonStyle(.plain)
            .accessibilityHint(L.t(state.hintKey))
        case .stale:
            stripLabel(
                L.t("status.stale", Format.duration(printer.snapshot.age)),
                symbol: "clock.badge.exclamationmark", tint: Theme.paused
            )
        case nil:
            EmptyView()
        }
    }

    private func stripLabel(
        _ text: String, symbol: String, tint: Color, action: String? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text)
                .fontWeight(.medium)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let action { Text(action).fontWeight(.bold).foregroundStyle(Theme.accent) }
        }
        .font(.footnote)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 40)
        .background { tint.opacity(0.14).background(Theme.pageFill).ignoresSafeArea(edges: .top) }
        .contentShape(Rectangle())
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func banner(
        text: String,
        detail: String? = nil,
        symbol: String,
        tint: Color,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(text)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    // Klipper's own words, for searching and for support.
                    Text(detail)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .environment(\.layoutDirection, .leftToRight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L.t("common.dismiss"))
        }
        .padding(12)
        .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .stroke(tint.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

extension View {
    /// Presents printer errors and notes above everything else in the app.
    func printerFeedback() -> some View { modifier(PrinterFeedback()) }
}
