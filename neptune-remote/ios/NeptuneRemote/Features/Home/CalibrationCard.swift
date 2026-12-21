import SwiftUI

/// Whether this printer's bed is calibrated - on the first screen, not behind a
/// menu.
///
/// Every wizard this card links to already existed. What did not exist was the
/// answer: the app knew how to calibrate a Z offset and had no opinion at all
/// about whether yours was calibrated, so the only way to find out was to run
/// the wizard and see. That is the wrong way round, and it is why a person can
/// use this app for a week and still not know why their first layer is bad.
///
/// Three rows, in the order the jobs have to be done: screws, then Z offset,
/// then mesh. Not alphabetical - a mesh measured over a tilted bed encodes the
/// tilt, and levelling afterwards throws it away. The order *is* the advice.
///
/// The card disappears entirely when everything is done and nothing is stale.
/// A permanent green panel is furniture; a card that appears when something
/// needs doing is information.
struct CalibrationCard: View {
    /// Called with the calibration to open.
    ///
    /// Navigation is the caller's, not this card's: a `.navigationDestination`
    /// declared inside a `LazyVStack` is only registered while the row that
    /// owns it happens to be built, which is exactly the kind of "the button
    /// does nothing" this app has already been bitten by once.
    let onOpen: (CalibrationSession.Kind) -> Void

    @EnvironmentObject private var calibration: CalibrationStore
    @EnvironmentObject private var leveling: BedCalibrationStore

    private var status: CalibrationStatus? { calibration.status }

    var body: some View {
        if let status, !status.items.isEmpty, !status.allDone {
            VStack(alignment: .leading, spacing: 12) {
                header(status)

                ForEach(status.items) { item in
                    row(item, isNext: item.id == status.nextID)
                }

                Text(localized: "calibration.card.order")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .card()
        }
    }

    private func header(_ status: CalibrationStatus) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "ruler.fill")
                .foregroundStyle(Theme.paused)
            VStack(alignment: .leading, spacing: 2) {
                Text(localized: "calibration.card.title")
                    .font(.subheadline.weight(.semibold))
                // The one thing to do first, named. Three outstanding items is
                // a to-do list; the first of them is a next step.
                if let next = status.items.first(where: { $0.id == status.nextID }) {
                    Text(L.t("calibration.card.start_with") + " " + next.displayTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func row(_ item: CalibrationItem, isNext: Bool) -> some View {
        Button {
            // A session already open is resumed: only one may own the toolhead.
            if let kind = leveling.activeSession?.kind ?? item.kind { onOpen(kind) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.symbol)
                    .foregroundStyle(item.tint)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.displayTitle)
                            .font(.subheadline.weight(isNext ? .semibold : .regular))
                        if isNext {
                            Text(localized: "calibration.card.next")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.accent.opacity(0.2), in: Capsule())
                        }
                    }
                    Text(item.displayDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Kept separate from the detail, and shown even on a row
                    // that is otherwise done: "the mesh is saved but nothing
                    // loads it" is not a smaller version of "no mesh", it is a
                    // different problem with a different fix.
                    ForEach(item.displayWarnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(Theme.paused)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// How a calibration's state looks and reads, shared by the home card and the
/// calibration hub.
extension CalibrationItem {
    var kind: CalibrationSession.Kind? {
        switch id {
        case "screws_tilt": return .screws
        case "z_offset": return .zOffset
        case "bed_mesh": return .mesh
        default: return nil
        }
    }

    var displayTitle: String { kind.map { L.t($0.titleKey) } ?? title }

    var displayDetail: String {
        APIError.message(
            key: "calibration.reason.\(reason)", detail: detail,
            values: values.compactMapValues(\.stringValue)
        )
    }

    var displayWarnings: [String] {
        guard !warningCodes.isEmpty else { return warnings }
        return warningCodes.map {
            APIError.message(
                key: "calibration.reason.\($0)", detail: "", values: values.compactMapValues(\.stringValue)
            )
        }
    }

    var symbol: String {
        switch state {
        case "done": return "checkmark.circle.fill"
        case "missing": return "xmark.circle.fill"
        case "not_applicable": return "minus.circle"
        default: return "questionmark.circle.fill"
        }
    }

    var tint: Color {
        switch state {
        case "done": return warnings.isEmpty && warningCodes.isEmpty ? Theme.printing : Theme.paused
        case "missing": return Theme.danger
        case "not_applicable": return .secondary
        default: return Theme.paused
        }
    }
}
