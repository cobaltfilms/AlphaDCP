import Foundation
import CoreGraphics

// MARK: - The naming helper's layout, as decisions that can be tested
//
// The helper is resizable. Its fields are the naming convention's groups, in
// the order the name writes them, laid out in as many columns as the panel's
// width holds — three, two, then one — each column a run of whole groups, so
// they read down the first column and on into the next. Its size is kept
// between openings, under keys of its own.

enum NamingHelperLayout {

    /// Narrowest a column of fields gets: a label in the longest of the six
    /// interface languages, and a combo field with its menu beside it.
    static let minimumColumnWidth: CGFloat = 320
    static let columnSpacing: CGFloat = 0
    static let maximumColumns = 3

    /// The panel's smallest size: one column, the footer's three buttons on
    /// one line, and room for the name over a few rows of fields.
    static let minimumSize = CGSize(width: 560, height: 520)
    /// The size it first opens at: three columns.
    static let defaultSize = CGSize(width: 1040, height: 760)

    /// New keys; nothing stored them before.
    enum Keys {
        static let width = "NamingHelper.width"
        static let height = "NamingHelper.height"
    }

    /// How many columns of fields a panel `width` wide shows.
    static func columnCount(forWidth width: CGFloat) -> Int {
        guard width.isFinite, width > 0 else { return 1 }
        let fit = Int(((width + columnSpacing) / (minimumColumnWidth + columnSpacing)).rounded(.down))
        return min(maximumColumns, max(1, fit))
    }

    /// The groups split into `count` columns, in order: each column a run of
    /// consecutive groups, as even as their `weights` (rows) allow. Never
    /// more columns than groups, never an empty column.
    static func columns(weights: [Int], count: Int) -> [Range<Int>] {
        let n = weights.count
        guard n > 0 else { return [] }
        let k = min(max(count, 1), n)
        // The smallest largest-column that k runs can achieve, by trying
        // every split: eight groups and three columns is 21 splits.
        var best: [Range<Int>] = [0..<n]
        var bestMax = Int.max
        func search(start: Int, left: Int, runs: [Range<Int>]) {
            if left == 1 {
                let all = runs + [start..<n]
                let largest = all.map { weights[$0].reduce(0, +) }.max() ?? 0
                if largest < bestMax { bestMax = largest; best = all }
                return
            }
            // Leave at least one group for each column still to fill.
            guard start < n - (left - 1) else { return }
            for end in (start + 1)...(n - (left - 1)) {
                search(start: end, left: left - 1, runs: runs + [start..<end])
            }
        }
        search(start: 0, left: k, runs: [])
        return best
    }

    /// The size to open at: the one kept, within the minimum and within
    /// `visible` — the screen's visible frame, so a size kept on a larger
    /// display does not open past the edges of a smaller one.
    static func openingSize(storedWidth: Double, storedHeight: Double, visible: CGSize? = nil) -> CGSize {
        var width = storedWidth > 0 ? CGFloat(storedWidth) : defaultSize.width
        var height = storedHeight > 0 ? CGFloat(storedHeight) : defaultSize.height
        if let visible, visible.width > 0, visible.height > 0 {
            width = min(width, visible.width)
            height = min(height, visible.height)
        }
        return CGSize(width: max(width, minimumSize.width), height: max(height, minimumSize.height))
    }
}
