import SwiftUI

/// The app's language, for something iOS presents above it.
///
/// A sheet takes its direction from the phone, not from the screen that opened
/// it. On an English phone running this app in Arabic, every sheet was laid
/// out from the wrong side.
private struct InAppLanguage: ViewModifier {
    @EnvironmentObject private var settings: AppSettings

    func body(content: Content) -> some View {
        content
            .environment(\.locale, settings.locale)
            .environment(\.layoutDirection, settings.layoutDirection)
    }
}

/// Text on a filled button: ink on the bright fills of dark mode, white on the
/// deeper ones of light mode, and grey when the button does nothing.
private struct ProminentButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            .foregroundStyle(isEnabled ? Theme.onAccent : Color.secondary)
    }
}

extension View {
    func appSheet<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) { content().modifier(InAppLanguage()) }
    }

    func appSheet<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss) { content($0).modifier(InAppLanguage()) }
    }

    func appCover<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) { content().modifier(InAppLanguage()) }
    }

    /// G-code, config and console text: read from the left in every language.
    func codeText() -> some View { environment(\.layoutDirection, .leftToRight) }

    /// Before `.disabled(_:)`, so it can see it.
    func prominentButton() -> some View { modifier(ProminentButton()) }
}
