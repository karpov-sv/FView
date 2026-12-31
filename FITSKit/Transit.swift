import Foundation

/// A transit found by the pipeline of TESS or Kepler, by the header of its table in a file of data validation.
public struct Transit: Sendable {
    /// In days, the epoch being in the times of the table.
    public let period, epoch: Double
    public let duration: Double?
    /// As a part of the light.
    public let depth: Double?
    public let signalToNoise: Double?
    public let count: Int?
    /// The model of the light, by the time. Not a number in the gaps.
    public fileprivate(set) var model: (x: [Double], y: [Double])?
    /// The same for one transit, by the time from its middle. Empty if it is not the same in all of them.
    public fileprivate(set) var shape: (x: [Double], y: [Double]) = ([], [])

    init?(_ header: FITSHeader) {
        guard let period = header.double("TPERIOD"), let epoch = header.double("TEPOCH"), period > 0, period.isFinite, epoch.isFinite else { return nil }
        (self.period, self.epoch) = (period, epoch)
        duration = header.double("TDUR").map { $0 / 24 }
        depth = header.double("TDEPTH").map { $0 / 1e6 }
        signalToNoise = header.double("TSNR")
        count = header.double("NTRANS").flatMap { Int(exactly: $0) }
    }

    /// - Parameter repeats: Whether the model is zero out of the transits, and the same in all of them.
    mutating func setModel(times: [Double], values: [Double], repeats: Bool) {
        let used = zip(times, values).filter { $0.0.isFinite && $0.1.isFinite }
        guard used.count > 1 else { return }
        let steps = zip(used.dropFirst(), used).map { $0.0 - $1.0 }.sorted(), gap = 10 * steps[steps.count / 2]
        var x: [Double] = [], y: [Double] = []
        for (time, value) in used {
            if let last = x.last, time - last > gap {
                x.append((time + last) / 2)
                y.append(.nan)
            }
            x.append(time)
            y.append(value)
        }
        model = (x, y)
        guard repeats else { return }
        let inside = used.filter { $0.1 != 0 }.map { (($0.0 - epoch) - (($0.0 - epoch) / period).rounded() * period, $0.1) }.sorted { $0.0 < $1.0 }
        guard let first = inside.first, let last = inside.last else { return }
        let some = stride(from: 0, to: inside.count, by: max(1, inside.count / 500)).map { inside[$0] }
        shape = ([first.0] + some.map(\.0) + [last.0], [0] + some.map(\.1) + [0])
    }

    /// The model against the phase, in the range given, which may be of several cycles.
    public func folded(middle: Double, over range: ClosedRange<Double>) -> (x: [Double], y: [Double])? {
        guard !shape.x.isEmpty else { return nil }
        var x: [Double] = [], y: [Double] = []
        for cycle in Int((range.lowerBound - middle).rounded(.down)) - 1...Int((range.upperBound - middle).rounded(.up)) + 1 {
            for (offset, value) in zip(shape.x, shape.y) {
                let phase = middle + Double(cycle) + offset / period
                guard range.contains(phase) else { continue }
                x.append(phase)
                y.append(value)
            }
        }
        // It is flat to the ends, unless one of them is within a transit
        if y.first == 0 || y.isEmpty { x.insert(range.lowerBound, at: 0); y.insert(0, at: 0) }
        if y.last == 0 { x.append(range.upperBound); y.append(0) }
        return (x, y)
    }
}
