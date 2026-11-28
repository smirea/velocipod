import Feedback
import Foundation

enum FeedbackSummary {
    private static let limit = 10

    static func capped(_ value: Any) -> Any {
        if value is any StringProtocol { return value }
        if let collection = value as? any Collection {
            return capCollection(collection)
        }
        return value
    }

    private static func capCollection<C: Collection>(_ collection: C) -> Any {
        let count = collection.count
        guard count > limit else { return collection }
        var head: [Any] = collection.prefix(limit).map { $0 }
        head.append("… \(count - limit) more")
        return head
    }
}
