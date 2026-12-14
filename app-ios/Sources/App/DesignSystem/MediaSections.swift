import SwiftUI

struct MediaSections<Primary: View, Secondary: View>: View {
    var canSplit = true
    var spacing: CGFloat = 20
    var inset: CGFloat = Theme.margin
    @ViewBuilder let primary: (CGSize) -> Primary
    @ViewBuilder let secondary: () -> Secondary

    var body: some View {
        GeometryReader { geometry in
            if #available(iOS 27.1, *), canSplit,
               geometry.size.width >= 720 || !geometry.reservedRegions(kind: .division).isEmpty {
                ArrangementView {
                    GeometryReader { pane in
                        column { primary(pane.size) }
                    }
                } secondary: {
                    column { secondary() }
                }
                .arrangementViewStyle(.split)
            } else {
                column {
                    primary(geometry.size)
                    secondary()
                }
            }
        }
    }

    private func column(@ViewBuilder content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) {
                content()
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, inset)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
    }
}
