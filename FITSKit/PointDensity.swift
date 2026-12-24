import Foundation

/// How many points of a plot fall into each cell of a grid over it.
public struct PointDensity {
    public let columns, rows: Int
    /// By rows, from the bottom left as shown.
    public let counts: [Int32]
    /// Of the points inside.
    public let pointCount: Int
    /// Of the cells with anything in them.
    public let occupiedCount: Int

    public init(x: [Double], y: [Double], xAxis: PlotAxis, yAxis: PlotAxis, isFlippedX: Bool = false, isFlippedY: Bool = false,
                columns: Int, rows: Int) {
        var counts = [Int32](repeating: 0, count: columns * rows), inside = 0, occupied = 0
        for i in 0..<min(x.count, y.count) {
            let across = xAxis.position(x[i]), up = yAxis.position(y[i])
            // Undefined ones do not pass this either
            guard across >= 0, across <= 1, up >= 0, up <= 1 else { continue }
            let column = min(Int((isFlippedX ? 1 - across : across) * Double(columns)), columns - 1)
            let row = min(Int((isFlippedY ? 1 - up : up) * Double(rows)), rows - 1)
            if counts[row * columns + column] == 0 { occupied += 1 }
            counts[row * columns + column] += 1
            inside += 1
        }
        self.columns = columns
        self.rows = rows
        self.counts = counts
        pointCount = inside
        occupiedCount = occupied
    }

    /// Whether there are so many points over each other that drawing them one by one would hide how many there are.
    public var isCrowded: Bool { pointCount > 10_000 && Double(pointCount) > 1.5 * Double(occupiedCount) }

    /// The count to end the colours at: that of all but a few cells, for a single value repeated many times not to dim the rest.
    public var typicalHighest: Int {
        let sorted = counts.filter { $0 > 0 }.sorted()
        return sorted.isEmpty ? 0 : Int(sorted[(sorted.count - 1) * 995 / 1000])
    }
}
