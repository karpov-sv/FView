import CoreGraphics

/// Places several things of the same shape side by side.
public enum Tiling {
    /// How many to have in a row, for each to be as large as possible.
    ///
    /// - Parameter aspect: The width of what is in them to its height.
    public static func columns(_ count: Int, in size: CGSize, aspect: CGFloat) -> Int {
        guard count > 1, size.width > 0, size.height > 0, aspect > 0 else { return 1 }
        func height(_ columns: Int) -> CGFloat {
            let rows = (count + columns - 1) / columns
            return min(size.width / CGFloat(columns) / aspect, size.height / CGFloat(rows))
        }
        // Of those as good, the one with fewer places left empty
        return (1...count).max { a, b in
            let (x, y) = (height(a), height(b))
            return abs(x - y) > 1e-6 * max(x, y) ? x < y : (count + a - 1) / a * a > (count + b - 1) / b * b
        } ?? 1
    }

    /// From the top left one, in rows, with the vertical axis downwards.
    public static func frames(_ count: Int, in size: CGSize, aspect: CGFloat, gap: CGFloat) -> [CGRect] {
        let columns = columns(count, in: size, aspect: aspect), rows = (count + columns - 1) / columns
        let width = (size.width - gap * CGFloat(columns - 1)) / CGFloat(columns), height = (size.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
        return (0..<count).map { CGRect(x: CGFloat($0 % columns) * (width + gap), y: CGFloat($0 / columns) * (height + gap), width: max(width, 0), height: max(height, 0)) }
    }
}
