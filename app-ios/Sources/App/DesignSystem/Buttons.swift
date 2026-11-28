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

    func screenTitle(_ title: String) -> some View {
        navigationTitle(title).toolbarTitleDisplayMode(.inlineLarge)
    }

    func detailTitle(_ title: String, subtitle: String? = nil) -> some View {
        navigationTitle(title)
            .navigationSubtitle(subtitle ?? "")
            .navigationBarTitleDisplayMode(.inline)
    }
}
