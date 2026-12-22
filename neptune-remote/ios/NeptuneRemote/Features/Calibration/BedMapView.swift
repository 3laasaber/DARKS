import SwiftUI

/// Names for bed screws.
///
/// printer.cfg names are the owner's and are shown as written. When there are
/// none, the name is worked out from where the screw actually is - never from
/// an assumed layout.
enum ScrewNaming {
    static func label(name: String, named: Bool, x: Double, y: Double, bounds: BedBounds?) -> String {
        if let known = known[normalised(name)] { return L.t(known) }
        if named, !name.isEmpty { return name }
        guard let bounds, let key = position(x: x, y: y, bounds: bounds) else { return name }
        return L.t(key)
    }

    /// The usual English names, so an Arabic screen is Arabic throughout.
    private static let known: [String: String] = [
        "front left": "screw.left_front", "left front": "screw.left_front",
        "middle left": "screw.left_middle", "left middle": "screw.left_middle",
        "center left": "screw.left_middle", "left center": "screw.left_middle",
        "rear left": "screw.left_rear", "left rear": "screw.left_rear",
        "back left": "screw.left_rear", "left back": "screw.left_rear",
        "front right": "screw.right_front", "right front": "screw.right_front",
        "middle right": "screw.right_middle", "right middle": "screw.right_middle",
        "center right": "screw.right_middle", "right center": "screw.right_middle",
        "rear right": "screw.right_rear", "right rear": "screw.right_rear",
        "back right": "screw.right_rear", "right back": "screw.right_rear",
    ]

    static func normalised(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "screw", with: " ")
            .split(separator: " ")
            .joined(separator: " ")
    }

    static func position(x: Double, y: Double, bounds: BedBounds) -> String? {
        guard let minX = bounds.minX, let maxX = bounds.maxX, maxX > minX,
              let minY = bounds.minY, let maxY = bounds.maxY, maxY > minY else { return nil }
        let across = (x - minX) / (maxX - minX), along = (y - minY) / (maxY - minY)
        // Between left and right there is no name to give; its number will do.
        guard across < 0.4 || across > 0.6 else { return nil }
        let side = across < 0.5 ? "left" : "right"
        let depth = along < 1.0 / 3 ? "front" : (along > 2.0 / 3 ? "rear" : "middle")
        return "screw.\(side)_\(depth)"
    }
}

/// The bed from above, screws where printer.cfg says they are.
///
/// Rear at the top and front at the bottom, as you see it standing in front of
/// the machine - and never mirrored for Arabic, because the bed is not.
struct BedMapView: View {
    struct Pin: Identifiable, Equatable {
        let id: String
        let index: Int
        let label: String
        let x: Double
        let y: Double
        var isBase = false
        /// "CW", "CCW" or "".
        var direction = ""
        var caption = ""
        var tint: Color = .secondary
        var isDone = false
    }

    let pins: [Pin]
    let bounds: BedBounds?
    @Binding var selection: String?

    /// The travel limits, widened to hold every screw: some printers keep
    /// screws where the nozzle itself cannot go.
    private var frame: CGRect {
        let xs = pins.map(\.x) + [bounds?.minX, bounds?.maxX].compactMap { $0 }
        let ys = pins.map(\.y) + [bounds?.minY, bounds?.maxY].compactMap { $0 }
        let minX = xs.min() ?? 0, maxX = xs.max() ?? 1, minY = ys.min() ?? 0, maxY = ys.max() ?? 1
        return CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
    }

    var body: some View {
        VStack(spacing: 6) {
            Text(localized: "bedmap.rear").font(.caption2).foregroundStyle(.secondary)
            GeometryReader { geometry in
                ZStack {
                    plate
                    ForEach(pins) { pin in
                        marker(pin).position(point(pin, in: geometry.size))
                    }
                }
            }
            .aspectRatio(min(max(frame.width / frame.height, 0.8), 1.25), contentMode: .fit)
            Text(localized: "bedmap.front").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private var plate: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color.primary.opacity(0.05))
            .overlay {
                Canvas { context, size in
                    var grid = Path()
                    for index in 1..<6 {
                        let x = size.width * CGFloat(index) / 6, y = size.height * CGFloat(index) / 6
                        grid.move(to: CGPoint(x: x, y: 0))
                        grid.addLine(to: CGPoint(x: x, y: size.height))
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(grid, with: .color(.primary.opacity(0.07)), lineWidth: 1)
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1.5)
            }
    }

    private func point(_ pin: Pin, in size: CGSize) -> CGPoint {
        let inset = CGSize(width: 46, height: 48)
        let across = (pin.x - frame.minX) / frame.width
        let along = (pin.y - frame.minY) / frame.height
        return CGPoint(
            x: inset.width + CGFloat(across) * (size.width - 2 * inset.width),
            y: inset.height + CGFloat(1 - along) * (size.height - 2 * inset.height)
        )
    }

    private func marker(_ pin: Pin) -> some View {
        let isSelected = selection == pin.id
        return Button {
            selection = pin.id
            Haptics.selection()
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    Circle().fill(Theme.cardFill)
                    Circle().fill(pin.tint.opacity(isSelected ? 0.35 : 0.16))
                    Circle().strokeBorder(pin.tint, lineWidth: isSelected ? 3 : 1.5)
                    symbol(pin)
                }
                .frame(width: isSelected ? 54 : 46, height: isSelected ? 54 : 46)
                .shadow(color: isSelected ? pin.tint.opacity(0.5) : .clear, radius: 8)
                if !pin.caption.isEmpty {
                    Text(pin.caption)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Theme.cardFill.opacity(0.9), in: Capsule())
                }
            }
            .frame(minWidth: 60, minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.neptune, value: isSelected)
        .accessibilityLabel("\(pin.label) \(pin.caption)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func symbol(_ pin: Pin) -> some View {
        if pin.isBase {
            Image(systemName: "pin.fill").font(.headline).foregroundStyle(pin.tint)
        } else if pin.isDone {
            Image(systemName: "checkmark").font(.headline.weight(.heavy)).foregroundStyle(pin.tint)
        } else if pin.direction == "CW" {
            Image(systemName: "arrow.clockwise").font(.title3.weight(.heavy)).foregroundStyle(pin.tint)
        } else if pin.direction == "CCW" {
            Image(systemName: "arrow.counterclockwise").font(.title3.weight(.heavy)).foregroundStyle(pin.tint)
        } else {
            Text(verbatim: "\(pin.index)").font(.headline.monospacedDigit()).foregroundStyle(pin.tint)
        }
    }
}
