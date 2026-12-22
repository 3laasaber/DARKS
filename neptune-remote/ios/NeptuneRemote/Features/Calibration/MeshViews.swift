import SwiftUI

/// One mesh: turn it, touch it, read it.
struct MeshExplorer: View {
    let mesh: MeshReading
    /// The measurement before this one, for the before/after switch.
    var previous: MeshReading?

    @State private var showsPrevious = false
    @State private var isFlat = false
    @State private var selection: MeshPoint?

    private var shown: MeshReading { showsPrevious ? previous ?? mesh : mesh }
    /// One scale for both, or "before" and "after" would look equally bad.
    private var scale: Double { MeshPalette.scale([mesh, previous].compactMap { $0 }) }

    var body: some View {
        VStack(spacing: Theme.spacing) {
            VStack(spacing: 12) {
                if previous != nil {
                    Picker(L.t("mesh.compare"), selection: $showsPrevious) {
                        Text(localized: "mesh.before").tag(true)
                        Text(localized: "mesh.after").tag(false)
                    }
                    .pickerStyle(.segmented)
                }
                Group {
                    if isFlat {
                        MeshGrid(mesh: shown, scale: scale, selection: $selection)
                    } else {
                        MeshSurfaceView(mesh: shown, scale: scale, selection: $selection)
                            .frame(height: 300)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    Button {
                        withAnimation(.neptune) { isFlat.toggle() }
                        Haptics.selection()
                    } label: {
                        Label(L.t(isFlat ? "mesh.view.surface" : "mesh.view.table"),
                              systemImage: isFlat ? "cube" : "tablecells")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .offset(y: isFlat ? -4 : 0)
                }
                reading
                legend
                Text(localized: isFlat ? "mesh.table.note" : "mesh.surface.note")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .card()
            numbers
        }
        .onChange(of: shown) { _, _ in selection = nil }
    }

    @ViewBuilder
    private var reading: some View {
        if let selection, selection.row < shown.rows, selection.column < shown.columns {
            let place = shown.position(row: selection.row, column: selection.column)
            HStack {
                Text(Readout.point(x: place.x, y: place.y))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(Readout.mm(shown.points[selection.row][selection.column], signed: true))
                    .font(.title3.weight(.bold).monospacedDigit())
            }
            .frame(minHeight: 32)
        } else {
            Text(localized: "mesh.touch_a_point")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minHeight: 32)
        }
    }

    private var legend: some View {
        VStack(spacing: 4) {
            LinearGradient(
                colors: stride(from: -1.0, through: 1.0, by: 0.25).map(MeshPalette.color),
                startPoint: .leading, endPoint: .trailing
            )
            .frame(height: 10)
            .clipShape(Capsule())
            HStack {
                Text(L.t("mesh.lower", Readout.mm(shown.meanMM - scale, signed: true, digits: 2)))
                Spacer()
                Text(L.t("mesh.higher", Readout.mm(shown.meanMM + scale, signed: true, digits: 2)))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private var numbers: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(Readout.mm(shown.rangeMM))
                    .font(.system(size: 32, weight: .heavy, design: .rounded).monospacedDigit())
                if showsPrevious == false, let previous {
                    let change = mesh.rangeMM - previous.rangeMM
                    Text(Readout.mm(change, signed: true))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(change <= 0 ? Theme.printing : Theme.paused)
                }
                Spacer()
            }
            Text(localized: "mesh.range.explain").font(.caption).foregroundStyle(.secondary)
            Text(localized: Self.verdictKey(shown.rangeMM))
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            extreme("mesh.highest", shown.highest)
            extreme("mesh.lowest", shown.lowest)
            InfoRow(titleKey: "mesh.mean", value: Readout.mm(shown.meanMM, signed: true))
            InfoRow(titleKey: "mesh.points", value: Readout.isolated("\(shown.columns) × \(shown.rows)"))
        }
        .card()
    }

    private func extreme(_ key: String, _ value: MeshReading.Extreme) -> some View {
        InfoRow(
            titleKey: key,
            value: Readout.mm(value.value, signed: true) + "  " + Readout.point(x: value.x, y: value.y)
        )
    }

    /// The same limits the Pi's bed report uses.
    static func verdictKey(_ range: Double) -> String {
        switch range {
        case ...0.10: return "bedmesh.verdict.excellent"
        case ...0.25: return "bedmesh.verdict.good"
        default: return "bedmesh.verdict.needs_attention"
        }
    }
}

/// The same numbers as a table, front of the bed at the bottom.
struct MeshGrid: View {
    let mesh: MeshReading
    let scale: Double
    @Binding var selection: MeshPoint?

    var body: some View {
        VStack(spacing: 2) {
            Text(localized: "bedmap.rear").font(.caption2).foregroundStyle(.secondary).padding(.bottom, 14)
            ForEach((0..<mesh.rows).reversed(), id: \.self) { row in
                HStack(spacing: 2) {
                    ForEach(0..<mesh.columns, id: \.self) { column in
                        cell(MeshPoint(row: row, column: column))
                    }
                }
            }
            Text(localized: "bedmap.front").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func cell(_ point: MeshPoint) -> some View {
        let value = mesh.points[point.row][point.column]
        let tone = MeshPalette.tone(value, mean: mesh.meanMM, scale: scale)
        return Button {
            selection = point
            Haptics.selection()
        } label: {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(MeshPalette.color(tone))
                .frame(minHeight: 36)
                .overlay {
                    Text(verbatim: String(format: "%.2f", value))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(abs(tone) > 0.6 ? Color.white : Color.black)
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .padding(1)
                }
                .overlay {
                    if selection == point {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.primary, lineWidth: 2.5)
                    }
                }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Measuring

struct MeshPanel: View {
    let session: CalibrationSession
    let isReady: Bool
    let perform: (String, BedCalibrationStore.Parameters) -> Void

    @EnvironmentObject private var store: BedCalibrationStore
    @State private var profile = "default"
    @State private var confirming = false

    private var trimmed: String { profile.trimmingCharacters(in: .whitespaces) }
    /// The same rule the Pi applies: the name ends up in a config section.
    private var isNameValid: Bool {
        trimmed.range(of: "^[A-Za-z0-9_-]{1,32}$", options: .regularExpression) != nil
    }

    var body: some View {
        VStack(spacing: Theme.spacing) {
            if let mesh = session.data.mesh {
                MeshExplorer(mesh: mesh, previous: session.data.previous)
                SaveWarnings(alsoSaved: session.data.review?.alsoSaved ?? [])
                WizardButton(
                    titleKey: "mesh.save", systemImage: "square.and.arrow.down", tint: Theme.printing,
                    isEnabled: store.canAct && session.allows("save"),
                    isWorking: ["saving", "restarting", "verifying"].contains(session.busy)
                ) { confirming = true }
                measureButton("mesh.remeasure", isProminent: false)
                WizardButton(
                    titleKey: "calib.discard", tint: .secondary, isProminent: false,
                    isEnabled: store.canAct && session.allows("discard")
                ) { perform("discard", .init()) }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(localized: "calib.what_happens").font(.headline)
                    ForEach(1...3, id: \.self) { index in
                        InstructionRow(systemImage: "\(index).circle.fill", textKey: "mesh.measure.\(index)")
                    }
                    Divider()
                    Text(localized: "mesh.profile").font(.subheadline.weight(.semibold))
                    TextField("default", text: $profile)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                    if !isNameValid {
                        Text(localized: "calib.bad_profile").font(.caption).foregroundStyle(Theme.danger)
                    }
                }
                .card()
                measureButton("mesh.measure", isProminent: true)
            }
        }
        .confirmationDialog(
            L.t("mesh.save.confirm"), isPresented: $confirming, titleVisibility: .visible
        ) {
            Button(L.t("calib.save.yes")) {
                perform("save", .init(confirm: true, expected: session.data.confirmToken))
            }
            Button(L.t("common.cancel"), role: .cancel) {}
        } message: {
            Text(localized: "calib.save.restarts")
        }
    }

    private func measureButton(_ titleKey: String, isProminent: Bool) -> some View {
        WizardButton(
            titleKey: titleKey, systemImage: "scope", isProminent: isProminent,
            isEnabled: isReady && isNameValid && session.allows("measure"),
            isWorking: ["homing", "measuring"].contains(session.busy)
        ) { perform("measure", .init(profile: session.data.profile ?? trimmed)) }
    }
}

// MARK: - What is loaded and saved

/// The mesh Klipper is using now, and every saved profile.
struct BedMeshScreen: View {
    @EnvironmentObject private var store: BedCalibrationStore
    @EnvironmentObject private var printer: PrinterStore

    @State private var viewed: String?
    @State private var removing: String?

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacing) {
                if printer.isDemo { DemoBadge() }
                if let report = store.mesh {
                    content(report)
                } else if let error = store.lastError {
                    CalibrationErrorCard(error: error)
                    WizardButton(titleKey: "common.retry", systemImage: "arrow.clockwise") {
                        Task { await store.loadMesh() }
                    }
                } else {
                    ProgressView().padding(.vertical, 60)
                }
            }
            .padding(Theme.spacing)
        }
        .background(Theme.pageFill)
        .navigationTitle(L.t("bedmesh.title"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
        .confirmationDialog(
            L.t("mesh.remove.confirm", removing ?? ""),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible
        ) {
            Button(L.t("mesh.remove"), role: .destructive) {
                if let name = removing { Task { await store.meshProfile("remove", name: name) } }
                removing = nil
            }
            Button(L.t("common.cancel"), role: .cancel) { removing = nil }
        } message: {
            Text(localized: "mesh.remove.message")
        }
    }

    private func load() async {
        async let mesh: Void = store.loadMesh()
        async let prints: Void = store.loadPrintMesh()
        _ = await (mesh, prints)
    }

    @ViewBuilder
    private func content(_ report: MeshReport) -> some View {
        if !report.configured {
            EmptyStateView(
                titleKey: "calib.missing.title", messageKey: "calib.missing.mesh", systemImage: "grid"
            )
        } else {
            let shown = viewed.flatMap { name in report.profiles.first { $0.name == name }?.mesh } ?? report.active
            if let shown {
                MeshExplorer(mesh: shown)
            } else {
                EmptyStateView(
                    titleKey: report.profiles.isEmpty ? "bedmesh.none" : "mesh.none_loaded",
                    messageKey: report.profiles.isEmpty ? "mesh.none.message" : "mesh.none_loaded.message",
                    systemImage: "grid"
                )
            }
            NavigationLink {
                CalibrationWizardView(kind: .mesh)
            } label: {
                Label(L.t("mesh.measure_new"), systemImage: "scope")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .foregroundStyle(Theme.onAccent)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            if let prints = store.printMesh { PrintMeshCard(report: prints) }
            if !report.pending.isEmpty {
                InstructionRow(
                    systemImage: "exclamationmark.triangle.fill", textKey: "mesh.pending", tint: Theme.paused
                )
                .card(tint: Theme.paused)
            }
            if !report.profiles.isEmpty { profiles(report) }
        }
    }

    private func profiles(_ report: MeshReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localized: "mesh.profiles").font(.headline)
            ForEach(report.profiles) { profile in
                HStack(spacing: 10) {
                    Button {
                        viewed = profile.name
                        Haptics.selection()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(profile.name).font(.subheadline.weight(.semibold))
                                if profile.active {
                                    Text(localized: "mesh.active")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .foregroundStyle(Theme.printing)
                                        .background(Theme.printing.opacity(0.16), in: Capsule())
                                }
                            }
                            if let mesh = profile.mesh {
                                Text(L.t("bedmesh.range", Readout.isolated(String(format: "%.3f", mesh.rangeMM))))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if !profile.active {
                        Button(L.t("mesh.load")) {
                            viewed = nil
                            Task { await store.meshProfile("load", name: profile.name) }
                        }
                        .buttonStyle(.bordered)
                    }
                    Button(role: .destructive) {
                        removing = profile.name
                    } label: {
                        Image(systemName: "trash").frame(width: 32, height: 32)
                    }
                    .accessibilityLabel(L.t("mesh.remove"))
                }
            }
            if report.active != nil {
                Divider()
                Button(L.t("mesh.clear")) {
                    viewed = nil
                    Task { await store.meshProfile("clear") }
                }
                .font(.subheadline.weight(.medium))
            }
        }
        .disabled(store.isSending || printer.snapshot.isPrinting || store.activeSession != nil)
        .card()
    }
}
