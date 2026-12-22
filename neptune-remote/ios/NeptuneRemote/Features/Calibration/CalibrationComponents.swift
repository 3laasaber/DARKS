import SwiftUI

/// Measured numbers, written so they survive a right-to-left line.
///
/// Without the isolate marks "-0.05" in an Arabic sentence is drawn "0.05-",
/// and a minus sign on the wrong end is not a cosmetic problem here.
enum Readout {
    static func mm(_ value: Double?, signed: Bool = false, digits: Int = 3) -> String {
        guard let value, value.isFinite else { return "—" }
        let zeroed = abs(value) < 0.0005 ? 0 : value
        let number = String(format: signed ? "%+.\(digits)f" : "%.\(digits)f", zeroed)
        return isolated(number) + " " + L.t("unit.mm")
    }

    static func step(_ value: Double) -> String { isolated(HTTPClient.trimmed(value)) }

    static func point(x: Double, y: Double) -> String {
        isolated(String(format: "X%.0f Y%.0f", x, y))
    }

    static func isolated(_ text: String) -> String { "\u{2066}\(text)\u{2069}" }

    /// "one turn + a quarter", which a hand can do, rather than "01:15".
    static func turn(full: Int, minutes: Int) -> String {
        var parts: [String] = []
        switch full {
        case 0: break
        case 1: parts.append(L.t("screws.turn.one"))
        case 2: parts.append(L.t("screws.turn.two"))
        default: parts.append(L.t("screws.turn.many", full))
        }
        switch minutes {
        case 0: break
        case 15: parts.append(L.t("screws.turn.quarter"))
        case 30: parts.append(L.t("screws.turn.half"))
        case 45: parts.append(L.t("screws.turn.three_quarters"))
        default: parts.append(L.t("screws.turn.minutes", minutes))
        }
        return parts.isEmpty ? L.t("screws.turn.none") : parts.joined(separator: " + ")
    }
}

/// The one button a step is about. Tall, full width, and visibly working
/// while the printer is.
struct WizardButton: View {
    let titleKey: String
    var systemImage: String?
    var tint: Color = Theme.accent
    var isProminent = true
    var isEnabled = true
    var isWorking = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if isWorking {
                    ProgressView().tint(isProminent ? Theme.onAccent : tint)
                } else if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(localized: titleKey)
                    .multilineTextAlignment(.center)
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 54)
            .padding(.horizontal, 12)
            .foregroundStyle(isProminent ? Theme.onAccent : tint)
            .glassSurface(
                isProminent ? tint : tint.opacity(0.14),
                isInteractive: isEnabled,
                in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous)
            )
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || isWorking)
    }
}

/// "I am standing at the printer."
///
/// Said out loud, once per session, before anything homes. It cannot be
/// remembered between sessions: it is a statement about right now.
struct PresenceCard: View {
    @Binding var isPresent: Bool
    var messageKey = "calib.presence.body"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L.t("calib.presence.title"), systemImage: "figure.stand")
                .font(.headline)
            Text(localized: messageKey)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: $isPresent) {
                Text(localized: "calib.presence.toggle")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tint(Theme.printing)
        }
        .card(tint: isPresent ? Theme.printing : Theme.paused)
        .animation(.neptune, value: isPresent)
    }
}

/// Where the procedure is, as dots that fill from Klipper's answers.
struct WizardSteps: View {
    let titles: [String]
    let current: Int

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, key in
                VStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(index <= current ? Theme.accent : Color.primary.opacity(0.1))
                            .frame(width: 26, height: 26)
                        if index < current {
                            Image(systemName: "checkmark")
                                .font(.caption2.weight(.heavy))
                                .foregroundStyle(Theme.onAccent)
                        } else {
                            Text(verbatim: "\(index + 1)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(index == current ? Theme.onAccent : Color.secondary)
                        }
                    }
                    Text(localized: key)
                        .font(.caption2.weight(index == current ? .bold : .regular))
                        .foregroundStyle(index == current ? .primary : .secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .animation(.neptune, value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L.t(
            "calib.step_of", current + 1, titles.count, L.t(titles[min(max(current, 0), titles.count - 1)])
        ))
    }
}

/// A numbered or bulleted line of plain instruction.
struct InstructionRow: View {
    let systemImage: String
    let textKey: String
    var tint: Color = Theme.accent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 24)
            Text(localized: textKey)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

/// An error in the user's language, with Klipper's own words one tap away.
struct CalibrationErrorCard: View {
    let error: APIError
    @State private var showsDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.danger)
                Text(error.localizedDescription)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail = error.technicalDetail {
                DisclosureGroup(isExpanded: $showsDetail) {
                    Text(detail)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .environment(\.layoutDirection, .leftToRight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                } label: {
                    Text(localized: "condition.technical_details").font(.caption.weight(.medium))
                }
            }
        }
        .card(tint: Theme.danger)
    }
}

/// Demo numbers are never allowed to look like a measurement.
struct DemoBadge: View {
    var body: some View {
        Label(L.t("calib.demo"), systemImage: "theatermasks")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.paused)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.paused.opacity(0.14), in: Capsule())
    }
}
