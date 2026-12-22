import SwiftUI

/// One guided calibration, start to finish.
///
/// The screen is a picture of the session on the Pi: which phase it is in,
/// what the machine is doing, and which buttons exist all come from there.
/// Nothing here advances by itself or assumes a command worked.
struct CalibrationWizardView: View {
    let kind: CalibrationSession.Kind

    @EnvironmentObject private var store: BedCalibrationStore
    @EnvironmentObject private var printer: PrinterStore
    /// The home screen's card is read from printer.cfg, which a finished
    /// calibration has just changed.
    @EnvironmentObject private var calibration: CalibrationStore

    @State private var isPresent = false
    @State private var confirmingAbort = false

    private var session: CalibrationSession? {
        store.session.flatMap { $0.kind == kind ? $0 : nil }
    }

    private var other: CalibrationSession? {
        store.activeSession.flatMap { $0.kind == kind ? nil : $0 }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacing) {
                if printer.isDemo { DemoBadge() }
                if store.linkLost { linkLostCard }

                if let other {
                    otherSessionCard(other)
                } else if let session {
                    if let titles = Self.stepTitles(kind), !session.finished {
                        WizardSteps(titles: titles, current: Self.stepIndex(session))
                            .padding(.vertical, 4)
                    }
                    if let failure = session.error { CalibrationErrorCard(error: failure.error) }
                    if session.finished {
                        FinishedPanel(session: session) { store.dismissFinished() }
                    } else {
                        if needsPresence { PresenceCard(isPresent: $isPresent, messageKey: presenceKey) }
                        panel(session)
                    }
                } else {
                    ReadinessPanel(kind: kind)
                }
            }
            .padding(Theme.spacing)
            .animation(.neptuneContent, value: session?.phase)
        }
        .background(Theme.pageFill)
        .safeAreaInset(edge: .bottom) {
            if let session, !session.finished { statusBar(session) }
        }
        .navigationTitle(L.t(kind.titleKey))
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.refresh() }
        .onChange(of: session?.finished ?? false) { _, finished in
            guard finished else { return }
            isPresent = false
            session?.phase == "done" ? Haptics.success() : Haptics.warning()
            Task { await calibration.loadStatus() }
        }
        // Leaving the screen is not aborting: the session stays open on the
        // Pi, and the hub and the home card both offer the way back to it.
        .confirmationDialog(
            L.t("calib.abort.confirm"), isPresented: $confirmingAbort, titleVisibility: .visible
        ) {
            Button(L.t("calib.abort"), role: .destructive) { Task { await store.abort() } }
            Button(L.t("calib.abort.keep"), role: .cancel) {}
        } message: {
            Text(localized: abortMessageKey)
        }
    }

    // MARK: - Panels

    @ViewBuilder
    private func panel(_ session: CalibrationSession) -> some View {
        switch session.kind {
        case .zOffset:
            if session.phase == "review" {
                SaveReviewPanel(session: session, perform: perform)
            } else {
                ZOffsetPanel(session: session, isReady: isReady, perform: perform)
            }
        case .zApply:
            SaveReviewPanel(session: session, perform: perform)
        case .screws:
            ScrewsPanel(session: session, isReady: isReady, perform: perform)
        case .bedScrews:
            PaperScrewsPanel(session: session, isReady: isReady, perform: perform)
        case .mesh:
            MeshPanel(session: session, isReady: isReady, perform: perform)
        case .pid:
            HeaterTuningPanel(session: session, isReady: isReady, perform: perform)
        }
    }

    private var presenceKey: String { kind == .pid ? "calib.presence.body.pid" : "calib.presence.body" }

    /// Klipper cannot be talked out of a heater test once it has started, and
    /// somebody pressing Abort in a hurry has to know that before they press.
    private var abortMessageKey: String {
        guard kind == .pid else { return "calib.abort.message" }
        return session?.busy == "tuning" ? "calib.abort.message.tuning" : "calib.abort.message.pid"
    }

    private func busyKey(_ session: CalibrationSession) -> String {
        guard session.abortRequested else { return "calib.busy.\(session.busy)" }
        return session.kind == .pid ? "calib.busy.aborting.pid" : "calib.busy.aborting"
    }

    private var needsPresence: Bool {
        guard let session else { return false }
        return !session.supervised || store.lastError?.refusalKey == "calib.supervision_required"
    }

    /// Controls that move something: somebody is there, and nothing is running.
    private var isReady: Bool { store.canAct && (!needsPresence || isPresent) }

    private func perform(_ action: String, _ parameters: BedCalibrationStore.Parameters) {
        var parameters = parameters
        if isPresent { parameters.supervised = true }
        Haptics.impact(.light)
        Task { await store.act(action, parameters) }
    }

    // MARK: - Steps

    static func stepTitles(_ kind: CalibrationSession.Kind) -> [String]? {
        switch kind {
        case .zOffset:
            return ["calib.step.home", "calib.step.probe", "calib.step.paper", "calib.step.save"]
        case .screws: return ["calib.step.measure", "calib.step.turn"]
        case .bedScrews: return ["calib.step.home", "calib.step.paper"]
        case .mesh: return ["calib.step.measure", "calib.step.save"]
        case .pid: return ["calib.step.tune", "calib.step.save"]
        case .zApply: return nil
        }
    }

    static func stepIndex(_ session: CalibrationSession) -> Int {
        switch (session.kind, session.phase) {
        case (.zOffset, "homed"): return 1
        case (.zOffset, "adjust"): return 2
        case (.zOffset, "review"): return 3
        case (_, "measured"), (.bedScrews, "adjust"), (.pid, "review"): return 1
        default: return 0
        }
    }

    // MARK: - Fixed parts

    private func statusBar(_ session: CalibrationSession) -> some View {
        HStack(spacing: 12) {
            if session.isBusy {
                ProgressView()
                Text(localized: busyKey(session))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            } else {
                Image(systemName: "pause.circle").foregroundStyle(.secondary)
                Text(localized: "calib.waiting_for_you")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
            Button {
                confirmingAbort = true
            } label: {
                Text(localized: "calib.abort")
                    .font(.subheadline.weight(.bold))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .foregroundStyle(Theme.danger)
                    .background(Theme.danger.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 16)
        // Room for the emergency stop, which floats over this corner.
        .padding(.trailing, EmergencyStopFloat.clearance)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var linkLostCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L.t("calib.link_lost"), systemImage: "wifi.exclamationmark")
                .font(.headline)
                .foregroundStyle(Theme.danger)
            Text(localized: "calib.link_lost.body")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .card(tint: Theme.danger)
    }

    private func otherSessionCard(_ other: CalibrationSession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L.t("calib.other_open", L.t(other.kind.titleKey)), systemImage: "hourglass")
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            NavigationLink {
                CalibrationWizardView(kind: other.kind)
            } label: {
                Text(localized: "calib.other_open.go")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(Theme.onAccent)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .card(tint: Theme.paused)
    }
}

// MARK: - Before starting

/// Everything that has to be true first, checked against the live printer.
/// Checking moves nothing.
struct ReadinessPanel: View {
    let kind: CalibrationSession.Kind

    @EnvironmentObject private var store: BedCalibrationStore
    @EnvironmentObject private var printer: PrinterStore

    private var readiness: CalibrationReadiness? { store.readiness[kind] }

    var body: some View {
        VStack(spacing: Theme.spacing) {
            intro
            if let readiness {
                checks(readiness)
                if readiness.checks.contains(where: { $0.id == "section" && $0.isFailure }) {
                    missingConfiguration
                }
                WizardButton(
                    titleKey: "calib.start", systemImage: "play.fill",
                    isEnabled: readiness.ready, isWorking: store.isSending
                ) {
                    Task { await store.start(kind) }
                }
            } else if store.isChecking {
                ProgressView(L.t("calib.checking")).padding(.vertical, 40)
            } else {
                unavailable
            }
        }
        .task(id: printer.linkState) { await store.check(kind) }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: kind.icon)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
                    .background(Theme.accent.opacity(0.14), in: Circle())
                Text(localized: kind.subtitleKey)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Text(localized: "calib.before_you_start").font(.headline)
            ForEach(1...3, id: \.self) { index in
                InstructionRow(
                    systemImage: "\(index).circle.fill", textKey: "calib.prep.\(kind.rawValue).\(index)"
                )
            }
        }
        .card()
    }

    private func checks(_ readiness: CalibrationReadiness) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(localized: "calib.checks").font(.headline)
                Spacer()
                Button {
                    Task { await store.check(kind) }
                } label: {
                    if store.isChecking {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(L.t("calib.recheck"), systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.medium))
                    }
                }
                .disabled(store.isChecking)
            }
            ForEach(readiness.checks) { check in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: Self.symbol(check.state))
                        .foregroundStyle(Self.tint(check.state))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localized: "calib.check.\(check.id).title")
                            .font(.subheadline.weight(check.isFailure ? .semibold : .regular))
                        if check.state != "ok" {
                            Text(Self.explanation(check))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if check.id == "no_other_tool", check.isFailure {
                            Button(L.t("calib.release")) {
                                Task { await store.releaseHelper(then: kind) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.isSending)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .card()
    }

    static func explanation(_ check: CalibrationReadiness.Check) -> String {
        let detail = check.values["detail"]?.stringValue ?? ""
        let key = check.isFailure ? "calib.check.\(check.id)" : "calib.warn.\(check.id)"
        let text = APIError.message(
            key: key, detail: detail, values: check.values.compactMapValues(\.stringValue)
        )
        return detail.isEmpty || text == detail ? text : "\(text)\n\(Readout.isolated(detail))"
    }

    static func symbol(_ state: String) -> String {
        switch state {
        case "ok": return "checkmark.circle.fill"
        case "warn": return "exclamationmark.triangle.fill"
        default: return "xmark.octagon.fill"
        }
    }

    static func tint(_ state: String) -> Color {
        switch state {
        case "ok": return Theme.printing
        case "warn": return Theme.paused
        default: return Theme.danger
        }
    }

    /// What is missing from printer.cfg, and why this app will not guess it.
    private var missingConfiguration: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L.t("calib.missing.title"), systemImage: "doc.badge.gearshape")
                .font(.headline)
            Text(localized: "calib.missing.\(kind.rawValue)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if kind == .screws {
                NavigationLink {
                    CalibrationWizardView(kind: .bedScrews)
                } label: {
                    Label(L.t("calib.missing.try_paper"), systemImage: "arrow.uturn.forward")
                        .font(.subheadline.weight(.medium))
                }
            }
        }
        .card(tint: Theme.paused)
    }

    private var unavailable: some View {
        VStack(spacing: 14) {
            Label(L.t("calib.cannot_check"), systemImage: "wifi.slash")
                .font(.headline)
            Text(store.lastError?.localizedDescription ?? L.t(printer.linkState.hintKey))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            WizardButton(titleKey: "calib.recheck", systemImage: "arrow.clockwise") {
                Task { await store.check(kind) }
            }
            NavigationLink {
                NetworkDiagnosticsView()
            } label: {
                Text(localized: "link.diagnose").font(.subheadline.weight(.medium))
            }
        }
        .frame(maxWidth: .infinity)
        .card()
    }
}

// MARK: - Saving

/// The old number, the new number, and what pressing Save will do.
struct SaveReviewPanel: View {
    let session: CalibrationSession
    let perform: (String, BedCalibrationStore.Parameters) -> Void

    @EnvironmentObject private var store: BedCalibrationStore
    @State private var confirming = false

    private var review: CalibrationSession.Review? { session.data.review }

    var body: some View {
        VStack(spacing: Theme.spacing) {
            if let review {
                numbers(review)
                SaveWarnings(alsoSaved: review.alsoSaved ?? [])
            }
            WizardButton(
                titleKey: "calib.save", systemImage: "square.and.arrow.down",
                tint: Theme.printing, isEnabled: store.canAct && session.allows("save"),
                isWorking: ["saving", "restarting", "verifying"].contains(session.busy)
            ) {
                confirming = true
            }
            if session.allows("raise"), session.data.raised != true {
                WizardButton(
                    titleKey: "calib.raise", systemImage: "arrow.up.to.line",
                    isProminent: false, isEnabled: store.canAct
                ) { perform("raise", .init()) }
            }
            WizardButton(
                titleKey: "calib.discard", tint: .secondary, isProminent: false,
                isEnabled: store.canAct && session.allows("discard")
            ) { perform("discard", .init()) }
        }
        .confirmationDialog(
            L.t("calib.save.confirm"), isPresented: $confirming, titleVisibility: .visible
        ) {
            Button(L.t("calib.save.yes")) {
                perform("save", .init(confirm: true, expected: session.data.confirmToken))
            }
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: {
            Text(L.t("calib.save.message", Readout.mm(review?.old), Readout.mm(review?.proposed)))
        }
    }

    private func numbers(_ review: CalibrationSession.Review) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(localized: "calib.review.title").font(.headline)
            HStack(alignment: .center, spacing: 8) {
                number("calib.review.old", Readout.mm(review.old), tint: .secondary)
                Image(systemName: "arrow.forward").foregroundStyle(.secondary)
                number("calib.review.new", Readout.mm(review.proposed), tint: Theme.accent)
            }
            InfoRow(titleKey: "calib.review.change", value: Readout.mm(review.change, signed: true))
            Text(localized: (review.change ?? 0) >= 0 ? "calib.review.closer" : "calib.review.further")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if review.largeChange == true {
                Label(L.t("calib.review.large"), systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.paused)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .card()
    }

    private func number(_ key: String, _ value: String, tint: Color) -> some View {
        VStack(spacing: 4) {
            Text(localized: key).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.title2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity)
    }
}

/// What SAVE_CONFIG does besides the obvious.
struct SaveWarnings: View {
    let alsoSaved: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            InstructionRow(systemImage: "arrow.clockwise.circle", textKey: "calib.save.restarts")
            InstructionRow(systemImage: "doc.on.doc", textKey: "calib.save.backup")
            if !alsoSaved.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    InstructionRow(
                        systemImage: "exclamationmark.triangle.fill",
                        textKey: "calib.save.also", tint: Theme.paused
                    )
                    Text(Readout.isolated(alsoSaved.joined(separator: ", ")))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .card()
    }
}

// MARK: - Afterwards

struct FinishedPanel: View {
    let session: CalibrationSession
    let onAgain: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var succeeded: Bool { session.phase == "done" }

    var body: some View {
        VStack(spacing: Theme.spacing) {
            VStack(spacing: 12) {
                Image(systemName: succeeded ? "checkmark.seal.fill" : "hand.raised.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(succeeded ? Theme.printing : Theme.paused)
                Text(localized: titleKey)
                    .font(.title3.weight(.bold))
                    .multilineTextAlignment(.center)
                Text(localized: messageKey)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let loaded = session.data.loadedValue, session.data.verified == true {
                    InfoRow(titleKey: "calib.done.loaded", value: Readout.mm(loaded), tint: Theme.printing)
                }
            }
            .frame(maxWidth: .infinity)
            .card(tint: succeeded ? Theme.printing : Theme.paused)

            if session.data.saved == false, !(session.data.leftPending ?? []).isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    InstructionRow(
                        systemImage: "exclamationmark.triangle.fill",
                        textKey: "calib.done.left_pending", tint: Theme.paused
                    )
                    Text(Readout.isolated((session.data.leftPending ?? []).joined(separator: ", ")))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .card(tint: Theme.paused)
            }

            if succeeded, let next {
                NavigationLink {
                    CalibrationWizardView(kind: next)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(localized: "calib.next").font(.caption).foregroundStyle(.secondary)
                            Text(localized: next.titleKey).font(.headline)
                        }
                        Spacer()
                        Image(systemName: "chevron.forward")
                    }
                    .card(tint: Theme.accent)
                }
                .buttonStyle(.plain)
            }

            WizardButton(titleKey: "calib.again", systemImage: "arrow.counterclockwise", isProminent: false, action: onAgain)
            WizardButton(titleKey: "common.done", isProminent: succeeded) {
                onAgain()
                dismiss()
            }
        }
    }

    /// Screws move the bed, which moves the Z offset, which the mesh is
    /// measured against. That is the whole reason for the order.
    private var next: CalibrationSession.Kind? {
        switch session.kind {
        case .screws, .bedScrews: return .zOffset
        case .zOffset, .zApply: return session.data.saved == true ? .mesh : nil
        case .mesh, .pid: return nil
        }
    }

    private var titleKey: String {
        switch session.phase {
        case "done": return session.data.saved == true ? "calib.done.saved" : "calib.done"
        case "aborted": return "calib.aborted_title"
        default: return "calib.failed_title"
        }
    }

    private var messageKey: String {
        switch session.phase {
        case "done":
            if session.data.saved == true { return "calib.done.saved.body" }
            return session.data.saved == false ? "calib.done.unsaved.body" : "calib.done.\(session.kind.rawValue)"
        case "aborted": return "calib.aborted_body"
        default: return "calib.failed_body"
        }
    }
}
