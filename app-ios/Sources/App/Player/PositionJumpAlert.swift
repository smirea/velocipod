import SwiftUI

struct PendingPositionJump: Identifiable {
    let id = UUID()
    let mediaId: String
    let mediaKind: MediaKind
    let currentPositionSeconds: Double
    let currentChapterTitle: String?
    let targetSeconds: Double
    let targetLabel: String?
    var confirmTitle: String = "Play From Here"
    var bookmarkConfirmTitle: String = "Bookmark Place & Play"
    let perform: () -> Void

    var message: String {
        let currentPlace = if let currentChapterTitle, !currentChapterTitle.isEmpty {
            "\(Formatters.clock(currentPositionSeconds)) (\(currentChapterTitle))"
        } else {
            Formatters.clock(currentPositionSeconds)
        }
        let destination = if let targetLabel, !targetLabel.isEmpty {
            "\(targetLabel) (\(Formatters.clock(targetSeconds)))"
        } else {
            Formatters.clock(targetSeconds)
        }
        return "You're currently at \(currentPlace). Jumping to \(destination) will replace your place."
    }
}

extension View {
    func positionJumpAlert(_ pending: Binding<PendingPositionJump?>, session: PlayerSession) -> some View {
        alert(
            "Replace Your Place?",
            isPresented: Binding(
                get: { pending.wrappedValue != nil },
                set: { if !$0 { pending.wrappedValue = nil } }
            ),
            presenting: pending.wrappedValue
        ) { jump in
            Button(jump.confirmTitle) {
                pending.wrappedValue = nil
                jump.perform()
            }
            Button(jump.bookmarkConfirmTitle) {
                pending.wrappedValue = nil
                session.saveBookmark(
                    mediaId: jump.mediaId,
                    mediaKind: jump.mediaKind,
                    positionSeconds: jump.currentPositionSeconds,
                    title: jump.currentChapterTitle ?? Formatters.clock(jump.currentPositionSeconds)
                )
                jump.perform()
            }
            Button("Cancel", role: .cancel) {
                pending.wrappedValue = nil
            }
        } message: { jump in
            Text(jump.message)
        }
    }
}
