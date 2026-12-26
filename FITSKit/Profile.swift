import CFITSIO
import Foundation

extension FITSFile {
    /// Values along a line, about a pixel apart, interpolated between the pixels. Undefined where any pixel involved is.
    ///
    /// Positions are in pixels from the corner of the image, so that the centre of the first one is at 0.5.
    /// The distances are from the start of the line. With a width in pixels, the values are means across the line,
    /// of those that are defined.
    public func readProfile(_ hdu: FITSHDU, plane: Int, from: CGPoint, to: CGPoint, width lineWidth: Int = 1, corrected correction: ImageCorrection? = nil) throws
        -> (distances: [Double], values: [Double]) {
        guard case .image(let axes, _) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        let dx = Double(to.x - from.x), dy = Double(to.y - from.y), length = hypot(dx, dy)
        let steps = max(1, Int(length.rounded()))
        let distances = (0...steps).map { Double($0) / Double(steps) * length }
        var values = [Double](repeating: .nan, count: steps + 1)
        let across = length > 0 ? (x: -dy / length, y: dx / length) : (x: 0, y: 1)
        let half = Double(max(lineWidth, 1) - 1) / 2

        // Read in boxes around pieces of the line, as one around the whole may be as large as the image
        let stepX = abs(dx) / Double(steps), stepY = abs(dy) / Double(steps)
        func area(_ piece: Int) -> Double {
            (stepX * Double(piece) + 2 * half * abs(across.x) + 2) * (stepY * Double(piece) + 2 * half * abs(across.y) + 2)
        }
        var piece = 64
        while piece < steps, area(2 * piece) < 20_000 { piece *= 2 }

        // Rounding errors would give a pixel a tiny share of the next one, which may be undefined
        func snapped(_ x: Double) -> Double { abs(x - x.rounded()) < 1e-9 ? x.rounded() : x }
        /// In pixels between the centres, where the edges of the image have nothing to interpolate with.
        func position(_ i: Int, _ offset: Double) -> (x: Double, y: Double)? {
            let t = Double(i) / Double(steps)
            let x = Double(from.x) + t * dx + offset * across.x, y = Double(from.y) + t * dy + offset * across.y
            guard x >= 0, y >= 0, x <= Double(axes[0]), y <= Double(axes[1]) else { return nil }
            return (snapped(min(max(x - 0.5, 0), Double(axes[0] - 1))), snapped(min(max(y - 0.5, 0), Double(axes[1] - 1))))
        }

        try select(hdu)
        for start in stride(from: 0, through: steps, by: piece) {
            let end = min(start + piece, steps + 1) - 1
            var corners: [(x: Double, y: Double)] = []
            for i in [start, end] {
                let t = Double(i) / Double(steps)
                for offset in [-half, half] {
                    corners.append((Double(from.x) + t * dx + offset * across.x - 0.5, Double(from.y) + t * dy + offset * across.y - 0.5))
                }
            }
            let left = max(0, Int((corners.map(\.x).min()! - 1e-6).rounded(.down)))
            let right = min(axes[0] - 1, Int((corners.map(\.x).max()! + 1e-6).rounded(.up)))
            let bottom = max(0, Int((corners.map(\.y).min()! - 1e-6).rounded(.down)))
            let top = min(axes[1] - 1, Int((corners.map(\.y).max()! + 1e-6).rounded(.up)))
            guard left <= right, bottom <= top else { continue }
            let width = right - left + 1, height = top - bottom + 1
            var pixels = [Double](repeating: .nan, count: width * height)
            try readRectangle(axes, plane: plane, x: left, y: bottom, width: width, height: height, into: &pixels, corrected: correction)

            for i in start...end {
                var total = 0.0, count = 0.0
                for k in 0..<max(lineWidth, 1) {
                    guard let (x, y) = position(i, Double(k) - half) else { continue }
                    let column = Int(x), row = Int(y), fx = x - Double(column), fy = y - Double(row)
                    var sum = 0.0
                    for (i, j, weight) in [(0, 0, (1 - fx) * (1 - fy)), (1, 0, fx * (1 - fy)), (0, 1, (1 - fx) * fy), (1, 1, fx * fy)]
                    where weight > 0 {
                        sum += weight * pixels[(row + j - bottom) * width + column + i - left]
                    }
                    if sum.isFinite { total += sum; count += 1 }
                }
                if count > 0 { values[i] = total / count }
            }
        }
        return (distances, values)
    }
}
