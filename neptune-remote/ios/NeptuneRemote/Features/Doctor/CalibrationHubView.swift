import SwiftUI

/// One place for every guided procedure, so nobody has to remember a command.
///
/// The three bed calibrations come first and in order, because the order is
/// the advice: turning a screw moves the bed the Z offset was measured from,
/// and a mesh taken before either one records a bed that no longer exists.
struct CalibrationHubView: View {
    @EnvironmentObject private var doctor: DoctorStore
    @EnvironmentObject private var printer: PrinterStore
    @EnvironmentObject private var leveling: BedCalibrationStore
    @EnvironmentObject private var calibration: CalibrationStore

    @State private var started: String?

    private static let bed: [CalibrationSession.Kind] = [.screws, .zOffset, .mesh]

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacing) {
                if printer.isDemo { DemoBadge() }
                if let session = leveling.activeSession { sessionCard(session) }
                if let run = doctor.workflow, !run.finished { resumeCard(run) }

                bedCard
                LiveZCard()

                NavigationLink { BedMeshScreen() } label: {
                    row("bedmesh.title", "mesh.subtitle", "square.grid.3x3.topleft.filled").card()
                }
                .buttonStyle(.plain)

                NavigationLink { CalibrationWizardView(kind: .pid) } label: {
                    row("calib.kind.pid", "calib.kind.pid.subtitle", CalibrationSession.Kind.pid.icon).card()
                }
                .buttonStyle(.plain)

                SectionHeader("calibration.motion", systemImage: "move.3d")
                ForEach(doctor.workflowOptions) { option in
                    Button {
                        Task {
                            if await doctor.startWorkflow(option.kind) { started = option.kind }
                        }
                    } label: {
                        card(option)
                    }
                    .buttonStyle(.plain)
                    // Unavailable means the machine genuinely cannot run it.
                    // The row stays visible with its reason, because hiding it
                    // leaves someone hunting the menu for something that was
                    // never possible here.
                    .disabled(
                        !option.available || leveling.activeSession != nil
                            || (doctor.workflow.map { !$0.finished } ?? false)
                    )
                }

                // Before any of the wizards above, because every one of them
                // starts with G28 and every one of them fails the same way when
                // the probe is the problem: "homing failed", with no clue which
                // of four faults it was.
                NavigationLink { ProbeCheckView() } label: {
                    row("probe.title", "probe.subtitle", "sensor.tag.radiowaves.forward").card()
                }
                .buttonStyle(.plain)

                // Everything above is about the bed. These are about what the
                // plastic looks like - flow, pressure advance, temperature -
                // which nothing in this app measured before.
                NavigationLink { CalibrationPrintsView() } label: {
                    row("calibration.prints.title", "calibration.prints.subtitle", "ruler").card()
                }
                .buttonStyle(.plain)

                // The macros themselves. Every wizard above tunes a number;
                // these are the G-code that has to run for those numbers to be
                // used at all - the mesh nothing loads, the part nobody sweeps.
                NavigationLink { MacroSuggestionsView() } label: {
                    row("macros.title", "macros.subtitle", "chevron.left.forwardslash.chevron.right").card()
                }
                .buttonStyle(.plain)
            }
            .padding(Theme.spacing)
        }
        .background(Theme.pageFill)
        .navigationTitle(L.t("calibration.title"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $started) { kind in
            WorkflowView(kind: kind)
        }
        .task {
            async let workflows: Void = doctor.loadWorkflows()
            async let session: Void = leveling.refresh()
            async let status: Void = calibration.loadStatus()
            _ = await (workflows, session, status)
        }
    }

    // MARK: - The bed, in order

    private var bedCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(localized: "calibration.bed").font(.headline)
            Text(localized: "calibration.card.order")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 6)
            ForEach(Array(Self.bed.enumerated()), id: \.element) { index, kind in
                if index > 0 { Divider() }
                NavigationLink {
                    CalibrationWizardView(kind: kind)
                } label: {
                    HStack(spacing: 12) {
                        Text(verbatim: "\(index + 1)")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Theme.onAccent)
                            .frame(width: 28, height: 28)
                            .background(Theme.accent, in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(localized: kind.titleKey).font(.subheadline.weight(.semibold))
                                stateBadge(kind)
                            }
                            Text(localized: kind.subtitleKey)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .card()
    }

    @ViewBuilder
    private func stateBadge(_ kind: CalibrationSession.Kind) -> some View {
        if let item = calibration.status?.items.first(where: { $0.kind == kind }) {
            Image(systemName: item.symbol)
                .font(.caption)
                .foregroundStyle(item.tint)
                .accessibilityLabel(L.t("calibration.state.\(item.state)"))
        }
    }

    private func sessionCard(_ session: CalibrationSession) -> some View {
        NavigationLink {
            CalibrationWizardView(kind: session.kind)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: session.kind.icon).foregroundStyle(Theme.paused).frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(localized: "calibration.in_progress").font(.caption).foregroundStyle(.secondary)
                    Text(localized: session.kind.titleKey).font(.subheadline.weight(.medium))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
            }
            .card(tint: Theme.paused)
        }
        .buttonStyle(.plain)
    }

    private func row(_ title: String, _ subtitle: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(Theme.accent).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(localized: title).font(.subheadline.weight(.medium))
                Text(localized: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func resumeCard(_ run: WorkflowRun) -> some View {
        NavigationLink {
            WorkflowView(kind: run.kind)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: DoctorCatalog.icon(forWorkflow: run.kind))
                    .foregroundStyle(run.color)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(localized: "calibration.in_progress")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(localized: "workflow.\(run.kind)")
                        .font(.subheadline.weight(.medium))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
            }
            .card(tint: run.color)
        }
        .buttonStyle(.plain)
    }

    private func card(_ option: WorkflowOption) -> some View {
        HStack(spacing: 14) {
            Image(systemName: option.available ? option.icon : "slash.circle")
                .font(.title3)
                .foregroundStyle(option.available ? Theme.accent : .secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(localized: option.titleKey)
                    .font(.subheadline.weight(.semibold))
                Text(localized: option.descriptionKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // The reason, in the row, rather than a greyed-out button that
                // says nothing. This is the difference between "the app is
                // broken" and "my printer does not have that part".
                ForEach(option.blockers, id: \.self) { blocker in
                    Label(blocker, systemImage: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(Theme.paused)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
            if option.available {
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
            }
        }
        .card()
        .opacity(option.available ? 1 : 0.65)
    }
}

// MARK: - printer.cfg versions

/// Backup, name, compare and roll back printer.cfg.
struct ConfigVersionsView: View {
    @EnvironmentObject private var doctor: DoctorStore

    @State private var renaming: ConfigVersion?
    @State private var newLabel = ""
    @State private var diffTarget: ConfigVersion?
    @State private var diff: ConfigDiff?
    @State private var restoreTarget: ConfigVersion?
    @State private var restorePreview: ConfigRestoreResult?

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacing) {
                if let error = doctor.lastError {
                    ErrorBanner(
                        message: error.localizedDescription,
                        onDismiss: { doctor.lastError = nil }
                    )
                }

                if let live = doctor.liveConfig {
                    liveCard(live)
                }

                snapshotButton

                if doctor.configVersions.isEmpty {
                    EmptyStateView(
                        titleKey: "config.versions.empty",
                        messageKey: "config.versions.empty.detail",
                        systemImage: "doc.on.doc"
                    )
                } else {
                    ForEach(doctor.configVersions) { version in
                        versionCard(version)
                    }
                }
            }
            .padding(Theme.spacing)
        }
        .background(Theme.pageFill)
        .navigationTitle(L.t("config.versions.title"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await doctor.loadConfig() }
        .task { await doctor.loadConfig() }
        .alert(L.t("config.name_version"), isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField(L.t("config.name_placeholder"), text: $newLabel)
            Button(L.t("common.save")) {
                if let version = renaming {
                    Task { await doctor.rename(version, label: newLabel) }
                }
                renaming = nil
            }
            Button(L.t("common.cancel"), role: .cancel) { renaming = nil }
        }
        .appSheet(item: $diffTarget) { version in
            NavigationStack {
                ConfigDiffView(version: version, diff: diff)
            }
        }
        .appSheet(item: $restoreTarget) { version in
            NavigationStack {
                RestoreConfirmView(version: version, preview: restorePreview)
            }
        }
    }

    private func liveCard(_ live: LiveConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader("config.live", systemImage: "doc.text")

            HStack(spacing: 8) {
                Image(systemName: live.matchesKnownGood ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(live.matchesKnownGood ? Theme.printing : Theme.paused)
                Text(localized: live.matchesKnownGood ? "config.matches_known_good" : "config.differs_from_known_good")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }

            InfoRow(titleKey: "config.sections", value: "\(live.sections.count)")
            InfoRow(
                titleKey: "config.validation",
                value: L.t("config.verdict.\(live.validation.verdict)"),
                tint: live.validation.ok ? Theme.printing : Theme.danger
            )

            ForEach(live.validation.findings.prefix(6)) { finding in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: finding.severity == "error" ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(finding.severity == "error" ? Theme.danger : Theme.paused)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(finding.message)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        if !finding.remedy.isEmpty {
                            Text(finding.remedy)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .card(tint: live.validation.ok ? .clear : Theme.danger)
    }

    private var snapshotButton: some View {
        HStack(spacing: 10) {
            Button {
                Task { await doctor.snapshotConfig(label: "") }
            } label: {
                Label(L.t("config.snapshot"), systemImage: "camera")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                Task {
                    restorePreview = await doctor.previewRestore(nil)
                    restoreTarget = doctor.goldenConfig
                }
            } label: {
                Label(L.t("config.restore_known_good"), systemImage: "arrow.uturn.backward")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(doctor.goldenConfig == nil)
        }
    }

    private func versionCard(_ version: ConfigVersion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if version.golden {
                    Image(systemName: "seal.fill").foregroundStyle(Theme.paused)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(version.displayName)
                        .font(.subheadline.weight(.medium))
                    Text("\(Format.date(version.createdAt)) · \(L.t(version.reasonKey))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if version.provenPrints > 0 {
                    StatusPill(
                        text: L.t("config.proven", version.provenPrints),
                        color: Theme.printing,
                        systemImage: "checkmark"
                    )
                }
            }

            HStack(spacing: 14) {
                Button(L.t("config.rename")) {
                    newLabel = version.label
                    renaming = version
                }
                Button(L.t("config.compare")) {
                    Task {
                        diff = await doctor.diff(from: version)
                        diffTarget = version
                    }
                }
                if !version.golden {
                    Button(L.t("config.mark_golden")) {
                        Task { await doctor.markGolden(version) }
                    }
                }
                Spacer(minLength: 0)
                Button(L.t("config.restore")) {
                    Task {
                        restorePreview = await doctor.previewRestore(version)
                        restoreTarget = version
                    }
                }
                .foregroundStyle(Theme.accent)
            }
            .font(.caption.weight(.medium))
            .buttonStyle(.plain)
        }
        .card(tint: version.golden ? Theme.paused : .clear)
    }
}

/// Section-aware diff, so a reformatted config does not look like a rewrite.
struct ConfigDiffView: View {
    let version: ConfigVersion
    let diff: ConfigDiff?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                if let diff {
                    if diff.identical {
                        EmptyStateView(
                            titleKey: "config.diff.identical",
                            messageKey: "config.diff.identical.detail",
                            systemImage: "equal.circle"
                        )
                    } else {
                        if !diff.addedSections.isEmpty {
                            listCard("config.diff.added", diff.addedSections, tint: Theme.printing)
                        }
                        if !diff.removedSections.isEmpty {
                            listCard("config.diff.removed", diff.removedSections, tint: Theme.danger)
                        }
                        ForEach(diff.changedSections) { change in
                            changeCard(change, titleKey: "config.diff.changed")
                        }
                        if !diff.autosaveChanges.isEmpty {
                            Text(localized: "config.diff.autosave_note")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(diff.autosaveChanges) { change in
                                changeCard(change, titleKey: "config.diff.autosave")
                            }
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 60)
                }
            }
            .padding(Theme.spacing)
        }
        .background(Theme.pageFill)
        .navigationTitle(version.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L.t("common.close")) { dismiss() }
            }
        }
    }

    private func listCard(_ titleKey: String, _ names: [String], tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(localized: titleKey)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            ForEach(names, id: \.self) { name in
                Text("[\(name)]")
                    .font(.system(.caption, design: .monospaced))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(tint: tint)
    }

    private func changeCard(_ change: ConfigSectionChange, titleKey: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("[\(change.section)]")
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
            ForEach(change.options, id: \.option) { option in
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.option)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text(option.before ?? "—")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.danger)
                        Image(systemName: "arrow.forward").font(.system(size: 9))
                        Text(option.after ?? "—")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.printing)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .codeText()
            }
        }
        .card()
    }
}

/// Restoring rewrites printer.cfg and restarts Klipper, so it is shown in full
/// and confirmed explicitly.
struct RestoreConfirmView: View {
    let version: ConfigVersion
    let preview: ConfigRestoreResult?

    @EnvironmentObject private var doctor: DoctorStore
    @Environment(\.dismiss) private var dismiss
    @State private var isRestoring = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(localized: "config.restore.explain")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(localized: "config.restore.backup_note")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .card(tint: Theme.paused)

                if let diff = preview?.diff {
                    if diff.identical {
                        Text(localized: "config.diff.identical")
                            .font(.subheadline)
                            .card()
                    } else {
                        Text(L.t("config.diff.count", diff.changeCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(diff.changedSections) { change in
                            VStack(alignment: .leading, spacing: 6) {
                                Text("[\(change.section)]")
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                ForEach(change.options, id: \.option) { option in
                                    Text("\(option.option): \(option.before ?? "—") → \(option.after ?? "—")")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .codeText()
                            .card()
                        }
                    }
                }

                Button {
                    Task {
                        isRestoring = true
                        if await doctor.confirmRestore(version) { dismiss() }
                        isRestoring = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isRestoring {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        Text(localized: "config.restore.confirm")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(Theme.danger, in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(isRestoring)
            }
            .padding(Theme.spacing)
        }
        .background(Theme.pageFill)
        .navigationTitle(version.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L.t("common.cancel")) { dismiss() }
            }
        }
    }
}
