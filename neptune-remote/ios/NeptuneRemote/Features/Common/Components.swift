import SwiftUI
import UIKit

// MARK: - Section header

struct SectionHeader: View {
    let titleKey: String
    var systemImage: String?
    var trailing: AnyView?

    init(_ titleKey: String, systemImage: String? = nil, trailing: AnyView? = nil) {
        self.titleKey = titleKey
        self.systemImage = systemImage
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 10) {
            if let systemImage {
                // In a tile rather than loose, the way iOS Settings marks its
                // rows: a section is found by its icon long before its title
                // is read.
                Image(systemName: systemImage)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(
                        LinearGradient(
                            colors: [Theme.tide, Theme.tideDeep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
            }
            Text(localized: titleKey)
                .font(.headline)
            Spacer(minLength: 0)
            trailing
        }
    }
}

// MARK: - Menu row

/// A list row with its icon in a coloured tile, the way iOS Settings does it.
///
/// Seventeen destinations in a list are found by colour and shape long before
/// their titles are read. One accent colour for every glyph made the list a
/// wall of identical blue marks.
struct MenuRow: View {
    let titleKey: String
    let systemImage: String
    var color: Color = Theme.accent

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(
                    LinearGradient(
                        colors: [color.opacity(0.85), color],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            Text(localized: titleKey)
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - Stat tile

struct StatTile: View {
    let titleKey: String
    let value: String
    var subtitle: String?
    var systemImage: String?
    var tint: Color = Theme.accent

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption)
                        .foregroundStyle(tint)
                }
                Text(localized: titleKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                // Digits roll rather than snap. A bed climbing to 60 reads as
                // a machine warming up; the same numbers replaced instantly
                // read as a screen redrawing, which is what it looked like.
                .contentTransition(.numericText())
                .animation(.neptune, value: value)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Key/value row

struct InfoRow: View {
    let titleKey: String
    let value: String
    var tint: Color?

    var body: some View {
        HStack {
            Text(localized: titleKey)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.neptune, value: value)
                .foregroundStyle(tint ?? .primary)
                .animation(.neptune, value: tint)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

// MARK: - Connection failure note

/// One failed connection check, spelled out: which service, which address, what
/// went wrong, and what to look at next.
///
/// Two bare error strings stacked on top of each other are useless when both
/// checks fail the same way - the user sees "the request timed out" twice and
/// cannot tell which one is which, or what to do about it.
struct FailureNote: View {
    let labelKey: String
    let error: APIError
    var url: String?
    var tint: Color = Theme.danger

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption2)
                Text("\(L.t(labelKey)) — \(error.localizedDescription)")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(tint)

            if let url, !url.isEmpty {
                Text(url)
                    .font(.caption2)
                    .monospaced()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let hint = error.troubleshootingKey {
                Text(localized: hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Status pill

struct StatusPill: View {
    let text: String
    let color: Color
    var systemImage: String?
    var pulsing = false

    @State private var isPulsing = false

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage).font(.caption2)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .opacity(pulsing && isPulsing ? 0.35 : 1)
                    .animation(
                        pulsing ? .easeInOut(duration: 1).repeatForever(autoreverses: true) : .default,
                        value: isPulsing
                    )
            }
            Text(text)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(color.opacity(0.16), in: Capsule())
        .foregroundStyle(color)
        .onAppear { if pulsing { isPulsing = true } }
    }
}

// MARK: - Big action button

struct BigActionButton: View {
    let titleKey: String
    let systemImage: String
    var tint: Color = Theme.accent
    var isDestructive = false
    var isEnabled = true
    var isLoading = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: systemImage)
                            .font(.title2)
                    }
                }
                .frame(height: 26)

                Text(localized: titleKey)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background {
                let color = isDestructive ? Theme.danger : tint
                RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [color.opacity(isEnabled ? 0.20 : 0.06), color.opacity(isEnabled ? 0.10 : 0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous)
                            .strokeBorder(color.opacity(isEnabled ? 0.28 : 0.08), lineWidth: 1)
                    }
            }
            .foregroundStyle(isEnabled ? (isDestructive ? Theme.danger : tint) : Color.secondary)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || isLoading)
    }
}

// MARK: - Progress ring

struct ProgressRing: View {
    let progress: Double
    var lineWidth: CGFloat = 12
    var tint: Color = Theme.printing
    var label: String?
    var caption: String?

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.15), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, progress)))
                .stroke(
                    AngularGradient(
                        colors: [tint.opacity(0.65), tint],
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(360)
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .shadow(color: tint.opacity(0.45), radius: 8)
                .animation(.easeInOut(duration: 0.6), value: progress)

            VStack(spacing: 2) {
                Text(label ?? Format.percent(progress))
                    .font(.title2.weight(.heavy))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if let caption {
                    Text(caption)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

// MARK: - Temperature gauge

struct TemperatureBadge: View {
    let titleKey: String
    let actual: Double
    let target: Double
    let tint: Color
    var systemImage: String

    private var isHeating: Bool { target > 0 && actual < target - 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .foregroundStyle(tint)
                Text(localized: titleKey)
                    .font(.subheadline.weight(.medium))
                Spacer()
                if isHeating {
                    Image(systemName: "flame.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.nozzle)
                        .symbolEffect(.pulse, options: .repeating)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(Format.temperature(actual))
                    .font(.title.weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("/ \(Format.temperatureShort(target))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HeatBar(
                fraction: min(1, max(0, target > 0 ? actual / target : actual / 300)),
                gradient: LinearGradient(
                    colors: [tint.opacity(0.75), tint],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        }
    }
}

/// A capsule that fills with heat, and glows at the end that is moving.
struct HeatBar: View {
    let fraction: Double
    var gradient: LinearGradient = Theme.emberGradient

    var body: some View {
        GeometryReader { geometry in
            let width = max(8, geometry.size.width * fraction)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(gradient)
                    .frame(width: width)
                    .shadow(color: Color.orange.opacity(fraction > 0.02 ? 0.35 : 0), radius: 6)
                    .animation(.easeInOut(duration: 0.6), value: fraction)
            }
        }
        .frame(height: 8)
    }
}

// MARK: - Error banner

struct ErrorBanner: View {
    let message: String
    var retryTitleKey = "common.retry"
    var onRetry: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.danger)
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                if let onRetry {
                    Button(L.t(retryTitleKey), action: onRetry)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
            if let onDismiss {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous)
                .fill(Theme.danger.opacity(0.12))
        }
    }
}

// MARK: - Empty state

struct EmptyStateView: View {
    let titleKey: String
    let messageKey: String
    var systemImage: String = "tray"
    var actionTitleKey: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            // An empty screen is still a screen somebody is looking at. A grey
            // glyph in a void reads as "broken"; a lit one with the brand's
            // waves under it reads as "nothing here yet".
            ZStack {
                Circle()
                    .fill(Theme.tide.opacity(0.10))
                    .frame(width: 120, height: 120)
                Circle()
                    .strokeBorder(Theme.tide.opacity(0.18), lineWidth: 1)
                    .frame(width: 96, height: 96)
                LayerWaves(count: 3)
                    .stroke(Theme.tide.opacity(0.22), lineWidth: 1.2)
                    .frame(width: 120, height: 60)
                    .offset(y: 26)
                    .mask(Circle().frame(width: 120, height: 120))
                Image(systemName: systemImage)
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Theme.tide, Theme.tideDeep],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .shadow(color: Theme.tide.opacity(0.35), radius: 10)
            }
            .padding(.bottom, 4)

            Text(localized: titleKey)
                .font(.title3.weight(.bold))
                .multilineTextAlignment(.center)
            Text(localized: messageKey)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitleKey, let action {
                Button(action: action) {
                    Text(localized: actionTitleKey)
                        .font(.headline)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .foregroundStyle(.white)
                        .background(Theme.tideGradient, in: Capsule())
                        .shadow(color: Theme.tide.opacity(0.35), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 24)
    }
}

// MARK: - Labelled slider

struct LabelledSlider: View {
    let titleKey: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var unit: String = ""
    var tint: Color = Theme.accent
    var onCommit: ((Double) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(localized: titleKey)
                    .font(.subheadline)
                Spacer()
                Text("\(Int(value))\(unit)")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
            }
            Slider(value: $value, in: range, step: step) { editing in
                if !editing { onCommit?(value) }
            }
            .tint(tint)
        }
    }
}

// MARK: - Share sheet

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
