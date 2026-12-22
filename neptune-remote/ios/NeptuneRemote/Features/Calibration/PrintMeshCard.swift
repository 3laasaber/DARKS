import SwiftUI

/// Which bed mesh the prints use.
///
/// Measuring a bed changes nothing by itself: Klipper has not loaded a saved
/// mesh on its own since 2023, so something in the file has to ask for one.
struct PrintMeshCard: View {
    let report: PrintMeshReport

    @EnvironmentObject private var store: BedCalibrationStore

    private static let icons = ["off": "minus.circle", "saved": "square.and.arrow.down", "adaptive": "viewfinder"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localized: "print_mesh.title").font(.headline)
            Text(localized: "print_mesh.subtitle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if report.online {
                ForEach(report.options) { choice($0) }
                Text(localized: "print_mesh.applies_to")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let native = report.native { elsewhere(native) }
            } else {
                InfoRow(titleKey: "print_mesh.current", value: L.t("print_mesh.mode.\(report.mode)"))
                InstructionRow(systemImage: "wifi.slash", textKey: "print_mesh.offline", tint: Theme.paused)
            }
        }
        .card()
    }

    private func choice(_ option: PrintMeshReport.Option) -> some View {
        let isSelected = option.mode == report.mode
        return Button {
            guard !isSelected else { return }
            Haptics.selection()
            Task { await store.setPrintMesh(option.mode) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: Self.icons[option.mode] ?? "square.grid.3x3")
                    .foregroundStyle(Theme.accent)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(localized: "print_mesh.mode.\(option.mode)").font(.subheadline.weight(.semibold))
                    Text(localized: "print_mesh.mode.\(option.mode).detail")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if option.mode == "saved", let name = report.profile, !name.isEmpty {
                        Text(Readout.isolated(name) + "  " + Readout.mm(report.rangeMM))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    // Also under the choice already made: a profile deleted
                    // since then leaves it standing with nothing to load.
                    if !option.problem.isEmpty {
                        Label(L.t("print_mesh.\(option.problem)"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.paused)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Theme.accent : .secondary)
            }
            .padding(.vertical, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.isSending || (!option.problem.isEmpty && !isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func elsewhere(_ native: PrintMeshReport.Native) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                Text(localized: Self.nativeKey(native))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if native.klipper {
                    Text(verbatim: native.line)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .codeText()
                }
            }
            .padding(.top, 6)
        } label: {
            Text(localized: "print_mesh.elsewhere").font(.subheadline.weight(.medium))
        }
    }

    static func nativeKey(_ native: PrintMeshReport.Native) -> String {
        guard native.klipper else { return "print_mesh.native.old_klipper" }
        return native.excludeObject ? "print_mesh.native.ready" : "print_mesh.native.no_exclude_object"
    }
}
