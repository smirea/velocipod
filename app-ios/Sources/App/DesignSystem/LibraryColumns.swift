import SwiftUI

struct LibraryColumns {
    let width: CGFloat
    let fold: CGRect?

    init(_ geometry: GeometryProxy) {
        width = geometry.size.width
        if #available(iOS 27.1, *) {
            fold = geometry.reservedRegions(kind: .division).first { $0.frame.height > $0.frame.width }?.frame
        } else {
            fold = nil
        }
    }

    func rows(inset: CGFloat = 0, spacing: CGFloat = 0) -> [GridItem] {
        if let fold {
            return [
                GridItem(.fixed(max(0, fold.minX - inset)), spacing: fold.width, alignment: .top),
                GridItem(.flexible(minimum: 0), alignment: .top),
            ]
        }
        let column = GridItem(.flexible(), spacing: spacing, alignment: .top)
        return Array(repeating: column, count: width >= 720 ? 2 : 1)
    }

    var covers: [GridItem] {
        let spacing: CGFloat = 14
        guard let fold else {
            return [GridItem(.adaptive(minimum: 150), spacing: spacing, alignment: .top)]
        }
        let leading = fold.minX - Theme.margin
        let trailing = width - fold.maxX - Theme.margin
        let count = max(1, Int((min(leading, trailing) + spacing) / (150 + spacing)))
        let cover = max(0, (leading + spacing) / CGFloat(count) - spacing)
        return (0..<count).map { index in
            GridItem(.fixed(cover), spacing: index == count - 1 ? fold.width : spacing, alignment: .top)
        } + Array(repeating: GridItem(.flexible(minimum: 0), spacing: spacing, alignment: .top), count: count)
    }
}
