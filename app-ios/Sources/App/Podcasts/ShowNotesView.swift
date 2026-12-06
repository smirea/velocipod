import Feedback
import SwiftUI

/// Renders show notes or descriptions with clickable links and, for podcast episodes, moves trimmed
/// ads, sponsors, promo CTAs, and ad-network disclosures into a collapsed section directly below.
struct ShowNotesView: View {
    let raw: String
    var trimSponsors: Bool = true
    var sponsorHints: [String] = []
    var font: Font = .subheadline
    var accent: Color = Theme.podcastAccent
    var showsEmptyPlaceholder: Bool = false

    @State private var showsSponsors = false

    var body: some View {
        let parsed = ShowNotesParser.parse(raw, trimSponsors: trimSponsors, sponsorHints: sponsorHints)
        Group {
            if parsed.isEmpty {
                if showsEmptyPlaceholder {
                    ContentUnavailableView(
                        "No Show Notes",
                        systemImage: "text.alignleft",
                        description: Text("This episode has no description.")
                    )
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    Text(parsed.description)
                        .font(font)
                        .foregroundStyle(Theme.textPrimary)
                        .tint(accent)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if let sponsors = parsed.sponsors {
                        sponsorsSection(sponsors, charCount: parsed.sponsorsText?.count ?? 0)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .feedback(
                    "ShowNotes",
                    data: (
                        description: parsed.descriptionText.count,
                        sponsors: parsed.sponsorsText?.count ?? 0,
                        expanded: showsSponsors
                    )
                )
            }
        }
        .onChange(of: raw) { showsSponsors = false }
    }

    private func sponsorsSection(_ sponsors: AttributedString, charCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    showsSponsors.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "megaphone")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.adSkip)
                        .accessibilityHidden(true)
                    Text("Sponsors & Ads")
                        .font(AppFont.rowTitle)
                        .foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .rotationEffect(.degrees(showsSponsors ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Sponsors & Ads")
            .accessibilityValue(showsSponsors ? "Expanded" : "Collapsed")
            .accessibilityHint(showsSponsors ? "Hides sponsors and ads" : "Shows trimmed sponsors and ads")

            if showsSponsors {
                Divider()
                    .overlay(Theme.separator)
                    .padding(.horizontal, 14)
                    .accessibilityHidden(true)
                Text(sponsors)
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .tint(accent)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 14)
                    .transition(.opacity)
            }
        }
        .background(Theme.surface, in: .rect(cornerRadius: Theme.smallCornerRadius))
        .feedback("SponsorsAndAds", data: (expanded: showsSponsors, chars: charCount))
    }
}
