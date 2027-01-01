import CFITSIO
import Foundation

extension FITSColumn {
    /// Whether its values are words, or true and false, to be counted one by one.
    public var isCategory: Bool { isScalar && !isTextList && (isText || isLogical) }
    var isLogical: Bool { typeCode == TLOGICAL }
    public var hasHistogram: Bool { isNumber && !isList || isCategory }
}

/// The different values of a column of text, and the rows that have them.
public struct TextValues: Sendable {
    private let names: [String]
    /// The number of its name for each row, or -1 if it is empty.
    private let places: [Int32]

    /// In the order they are shown in.
    public struct Ranked: Sendable {
        /// Not more than `TextValues.most`.
        public let names: [String]
        /// How many there are altogether.
        public let count: Int
        /// The place of its name for each row, past the last one for those left out, and not a number for empty ones.
        public let values: [Double]
        public var range: ClosedRange<Double>? { names.isEmpty ? nil : 0...Double(names.count - 1) }
    }

    /// More bars than that have no place for their names.
    public static let most = 50

    init(_ rows: some Sequence<String>) {
        var known: [String: Int32] = [:], names: [String] = [], places: [Int32] = []
        for name in rows {
            if name.isEmpty { places.append(-1) } else if let place = known[name] { places.append(place) } else {
                known[name] = Int32(names.count)
                places.append(Int32(names.count))
                names.append(name)
            }
        }
        (self.names, self.places) = (names, places)
    }

    /// The most frequent first, or these by their names.
    ///
    /// - Parameter rows: Which of them to go by. Nil for all.
    public func ranked(rows: [Int]?, byName: Bool) -> Ranked {
        var counts = [Int](repeating: 0, count: names.count)
        if let rows { for row in rows where places[row] >= 0 { counts[Int(places[row])] += 1 } } else { for place in places where place >= 0 { counts[Int(place)] += 1 } }
        func isBefore(_ a: Int, _ b: Int) -> Bool { names[a].compare(names[b], options: [.numeric, .caseInsensitive]) == .orderedAscending }
        let found = counts.indices.filter { counts[$0] > 0 }.sorted { counts[$0] == counts[$1] ? $0 < $1 : counts[$0] > counts[$1] }
        var shown = Array(found.prefix(Self.most))
        if byName { shown.sort(by: isBefore) }
        var ranks = [Double](repeating: Double(Self.most), count: names.count)
        for (rank, i) in shown.enumerated() { ranks[i] = Double(rank) }
        return Ranked(names: shown.map { names[$0] }, count: found.count, values: places.map { $0 < 0 ? .nan : ranks[Int($0)] })
    }
}

extension FITSFile {
    public func readTextValues(_ column: FITSColumn, of hdu: FITSHDU) throws -> TextValues {
        guard case .table(let count, _) = hdu.content, column.isCategory else { throw FITSError("Not a column of text") }
        try select(hdu)
        return TextValues((0..<count).lazy.map { self.elementText(column, row: $0, element: 0, undefined: "") })
    }
}
