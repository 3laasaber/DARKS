import Foundation

enum Format {
    /// "1h 24m" / "45s" - compact, locale independent, safe for RTL layouts.
    static func duration(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--" }
        let total = Int(seconds.rounded())
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60

        if isArabic {
            var parts = ["\(secs) ث"]
            if days > 0 {
                parts = ["\(days) يوم", "\(hours) س"]
            } else if hours > 0 {
                parts = ["\(hours) س", "\(minutes) د"]
            } else if minutes > 0 {
                parts = ["\(minutes) د", "\(secs) ث"]
            }
            // Isolated, so it keeps its order next to Latin text.
            return "\u{2067}\(parts.joined(separator: " "))\u{2069}"
        }
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m \(secs)s" }
        return "\(secs)s"
    }

    /// "01:24:13" for elapsed timers.
    static func clock(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(seconds.rounded())
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func temperature(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "--" }
        return String(format: "%.1f°", value)
    }

    static func temperatureShort(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "--" }
        return String(format: "%.0f°", value)
    }

    /// A G-code filename as something a person would call the print:
    /// `trident_wave_vase.gcode` becomes "trident wave vase". The file is not
    /// the thing on the bed, and the name should not read like one.
    static func printName(_ filename: String) -> String {
        var name = (filename as NSString).lastPathComponent
        for suffix in [".gcode", ".gco", ".g", ".bgcode"] where name.lowercased().hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        let spaced = name
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        return spaced.isEmpty ? filename : spaced
    }

    static func percent(_ fraction: Double?) -> String {
        guard let fraction, fraction.isFinite else { return "--" }
        return String(format: "%.0f%%", fraction * 100)
    }

    static func percentValue(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "--" }
        return String(format: "%.0f%%", value)
    }

    static func millimetres(_ value: Double?, decimals: Int = 1) -> String {
        guard let value, value.isFinite else { return "--" }
        return String(format: "%.\(decimals)f \(unit("mm"))", value)
    }

    static func coordinate(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "--" }
        return String(format: "%.2f", value)
    }

    static func grams(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "--" }
        return String(format: "%.1f \(unit("g"))", value)
    }

    static func meters(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "--" }
        return String(format: "%.2f \(unit("m"))", value)
    }

    /// Takes Int64 because that is what the file-size APIs hand back, and a
    /// mesh can exceed what Int guarantees on a 32-bit target.
    static func fileSize(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "--" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    static func fileSize(_ bytes: Int?) -> String {
        fileSize(bytes.map(Int64.init))
    }

    /// The locale dates are written in. Set by the app when its language
    /// changes; the widget, which shares this file, keeps the system's.
    static var locale: Locale = .autoupdatingCurrent

    private static var isArabic: Bool { locale.language.languageCode == .arabic }

    /// A unit as the app's language writes it.
    static func unit(_ latin: String) -> String {
        guard isArabic else { return latin }
        return ["mm": "مم", "mm/s": "مم/ث", "g": "جم", "m": "م"][latin] ?? latin
    }

    static func time(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
    }

    static func date(_ timestamp: TimeInterval?) -> String {
        guard let timestamp, timestamp > 0 else { return "--" }
        let formatter = DateFormatter()
        formatter.locale = Format.locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    static func relativeDate(_ timestamp: TimeInterval?) -> String {
        guard let timestamp, timestamp > 0 else { return "--" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Format.locale
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: Date(timeIntervalSince1970: timestamp), relativeTo: Date())
    }

    /// Money with the backend-supplied currency code appended (EGP, USD, ...).
    /// The code is shown as text rather than a symbol so unusual currencies
    /// never render as a wrong symbol.
    static func money(_ value: Double?, currency: String) -> String {
        guard let value, value.isFinite else { return "--" }
        let amount = String(format: value < 100 ? "%.2f" : "%.0f", value)
        return currency.isEmpty ? amount : "\(amount) \(currency)"
    }

    static func speed(_ mmPerMinute: Double?) -> String {
        guard let mmPerMinute, mmPerMinute.isFinite else { return "--" }
        return String(format: "%.0f \(unit("mm/s"))", mmPerMinute / 60.0)
    }
}
