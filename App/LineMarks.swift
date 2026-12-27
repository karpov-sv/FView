import FITSKit
import Observation
import SwiftUI

/// Which spectral lines to mark, and how they are shifted: the same for all the spectra of a file.
@MainActor @Observable
final class LineMarks {
    enum Shift: String, CaseIterable { case velocity, redshift }

    static let lightSpeed = SpectralLines.lightSpeed

    /// Names of the groups shown.
    var lines: Set<String> = []
    var redshift = 0.0
    var shift = Shift.velocity

    static func canMark(_ unit: String) -> Bool { SpectralLines.all[0].positions(unit: unit, isVacuum: false, redshift: 0) != nil }

    /// Whether there are lines that move with the object.
    var isShiftable: Bool { AppSettings.shared.lineGroups.contains { lines.contains($0.name) && !$0.isSky } }

    var showsAllLines: Bool {
        get { AppSettings.shared.lineGroups.allSatisfy { lines.contains($0.name) } }
        set { lines = newValue ? Set(AppSettings.shared.lineGroups.map(\.name)) : [] }
    }

    /// The one marked in the range that is the closest to a position.
    func closest(to position: Double, in range: ClosedRange<Double>, unit: String, isVacuum: Bool) -> SpectralLines.Line? {
        SpectralLines.closest(to: position, in: range, of: AppSettings.shared.lineGroups.filter { lines.contains($0.name) }, unit: unit, isVacuum: isVacuum, redshift: redshift)
    }

    /// Moves all of them for a line to be where it was measured.
    func move(_ line: SpectralLines.Line, by redshift: Double) {
        lines.insert(line.group)
        self.redshift = redshift
        // Out of the reach of the slider
        if abs(redshift * Self.lightSpeed) > 3000 { shift = .redshift }
    }

    func markers(unit: String, isVacuum: Bool) -> [PlotData.Marker] {
        AppSettings.shared.lineGroups.filter { lines.contains($0.name) }.flatMap { group in
            (group.positions(unit: unit, isVacuum: isVacuum, redshift: redshift) ?? []).map {
                PlotData.Marker(x: $0.position, label: $0.label, isDimmed: group.isSky)
            } + (group.ranges(unit: unit, isVacuum: isVacuum, redshift: redshift) ?? []).map {
                PlotData.Marker(x: $0.range.lowerBound, end: $0.range.upperBound, label: $0.label, isDimmed: group.isSky)
            }
        }
    }
}

/// Chooses the groups of lines.
struct LineButtons: View {
    @Bindable var marks: LineMarks
    let isVacuum: Bool

    var body: some View {
        Text("Lines")
        Toggle("All", isOn: $marks.showsAllLines).toggleStyle(.button)
        ForEach(AppSettings.shared.lineGroups, id: \.name) { group in
            Toggle(group.name, isOn: Binding(get: { marks.lines.contains(group.name) }, set: { isOn in
                if isOn { marks.lines.insert(group.name) } else { marks.lines.remove(group.name) }
            }))
            .toggleStyle(.button)
        }
        .help("Laboratory wavelengths in \(isVacuum ? "vacuum" : "air")")
    }
}

/// Moves the lines of the object, by a velocity or by a redshift.
struct ShiftControls: View {
    @Bindable var marks: LineMarks

    var body: some View {
        HStack {
            Picker("Shift", selection: $marks.shift) {
                Text("Velocity").tag(LineMarks.Shift.velocity)
                Text("Redshift").tag(LineMarks.Shift.redshift)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if marks.shift == .velocity {
                let velocity = Binding(get: { marks.redshift * LineMarks.lightSpeed }, set: { marks.redshift = $0 / LineMarks.lightSpeed })
                Slider(value: Binding(get: { min(max(velocity.wrappedValue, -3000), 3000) }, set: { velocity.wrappedValue = $0 }), in: -3000...3000)
                TextField("Velocity", value: velocity, format: .number.precision(.fractionLength(0)).grouping(.never))
                    .labelsHidden().frame(width: 70)
                Stepper("Velocity", value: velocity, step: 10).labelsHidden()
                Text("km/s")
            } else {
                // The square root makes room for small redshifts
                Slider(value: Binding(get: { max(marks.redshift, 0).squareRoot() }, set: { marks.redshift = $0 * $0 }), in: 0...(7.0.squareRoot()))
                TextField("Redshift", value: $marks.redshift, format: DecimalStyle(digits: 6))
                    .labelsHidden().frame(width: 70)
                Stepper("Redshift", value: $marks.redshift, step: 0.0005).labelsHidden()
            }
            Button("Reset") { marks.redshift = 0 }.disabled(marks.redshift == 0)
        }
    }
}
