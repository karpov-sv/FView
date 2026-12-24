import CFITSIO
import Foundation

extension FITSFile {
    /// Values along a line, about a pixel apart, interpolated between the pixels. Undefined where any pixel involved is.
    ///
    /// Positions are in pixels from the corner of the image, so that the centre of the first one is at 0.5.
    /// The distances are from the start of the line.
    public func readProfile(_ hdu: FITSHDU, plane: Int, from: CGPoint, to: CGPoint) throws -> (distances: [Double], values: [Double]) {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        let dx = Double(to.x - from.x), dy = Double(to.y - from.y), length = hypot(dx, dy)
        let steps = max(1, Int(length.rounded()))
        let distances = (0...steps).map { Double($0) / Double(steps) * length }
        var values = [Double](repeating: .nan, count: steps + 1)

        // Read in boxes around pieces of the line, as one around the whole may be as large as the image
        let stepX = abs(dx) / Double(steps), stepY = abs(dy) / Double(steps)
        var piece = 64
        while piece < steps, (stepX * Double(2 * piece) + 2) * (stepY * Double(2 * piece) + 2) < 20_000 { piece *= 2 }

        // Rounding errors would give a pixel a tiny share of the next one, which may be undefined
        func snapped(_ x: Double) -> Double { abs(x - x.rounded()) < 1e-9 ? x.rounded() : x }

        try select(hdu)
        for start in stride(from: 0, through: steps, by: piece) {
            // In pixels between the centres, where the edges of the image have nothing to interpolate with
            let points = (start..<min(start + piece, steps + 1)).compactMap { i -> (index: Int, x: Double, y: Double)? in
                let t = Double(i) / Double(steps), x = Double(from.x) + t * dx, y = Double(from.y) + t * dy
                guard x >= 0, y >= 0, x <= Double(axes[0]), y <= Double(axes[1]) else { return nil }
                return (i, snapped(min(max(x - 0.5, 0), Double(axes[0] - 1))), snapped(min(max(y - 0.5, 0), Double(axes[1] - 1))))
            }
            guard !points.isEmpty else { continue }
            let left = Int(points.map(\.x).min()!), right = Int(points.map(\.x).max()!.rounded(.up))
            let bottom = Int(points.map(\.y).min()!), top = Int(points.map(\.y).max()!.rounded(.up))
            let width = right - left + 1, height = top - bottom + 1
            var pixels = [Double](repeating: .nan, count: width * height)
            try readRectangle(axes, plane: plane, x: left, y: bottom, width: width, height: height, into: &pixels)

            for (index, x, y) in points {
                let column = Int(x), row = Int(y), fx = x - Double(column), fy = y - Double(row)
                var sum = 0.0
                for (i, j, weight) in [(0, 0, (1 - fx) * (1 - fy)), (1, 0, fx * (1 - fy)), (0, 1, (1 - fx) * fy), (1, 1, fx * fy)]
                where weight > 0 {
                    sum += weight * pixels[(row + j - bottom) * width + column + i - left]
                }
                values[index] = sum.isFinite ? sum : .nan
            }
        }
        return (distances, values)
    }
}
