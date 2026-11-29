import SwiftUI

extension View {
    func prominentButton(tint: Color = Theme.accent) -> some View {
        buttonStyle(.glassProminent)
            .tint(tint)
            .foregroundStyle(Theme.onAccent)
    }

    func primaryPill(tint: Color = Theme.accent) -> some View {
        prominentButton(tint: tint)
            .buttonSizing(.flexible)
            .controlSize(.large)
            .font(AppFont.listTitle)
    }

    func secondaryPill() -> some View {
        buttonStyle(.glass)
            .buttonSizing(.flexible)
            .controlSize(.large)
            .foregroundStyle(Theme.textPrimary)
            .font(AppFont.listTitle)
    }

    func chipButton() -> some View {
        buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .font(AppFont.chip)
    }

    /// Tab roots show no title: the selected tab already names the screen (AGENTS.md › UX › Tab roots). The title
    /// stays set for back buttons, VoiceOver, and Feedback's location.
    @ViewBuilder
    func tabRoot(_ title: String, hidesNavigationBar: Bool = false) -> some View {
        let titled = navigationTitle(title)
            .toolbarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
        if hidesNavigationBar {
            titled.toolbarVisibility(.hidden, for: .navigationBar)
        } else {
            titled
        }
    }

    func detailTitle(_ title: String, subtitle: String? = nil) -> some View {
        navigationTitle(title)
            .navigationSubtitle(subtitle ?? "")
            .navigationBarTitleDisplayMode(.inline)
    }
}
