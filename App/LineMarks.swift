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

    /// The redshift that is seen, if that of the marks has the motion of the Earth added, in km/s.
    private func seen(_ motion: Double) -> Double { motion == 0 ? redshift : (1 + redshift) / (1 + motion / Self.lightSpeed) - 1 }

    /// What lines fitted together are, of those marked.
    func identify(_ fits: [LineFit], known: [SpectralLines.Line?], unit: String, isVacuum: Bool, motion: Double) -> [SpectralLines.Line?] {
        SpectralLines.identify(fits, known: known, of: AppSettings.shared.lineGroups.filter { lines.contains($0.name) }, unit: unit, isVacuum: isVacuum, redshift: seen(motion))
    }

    /// Moves all of them for a line to be where it was measured.
    func move(_ line: SpectralLines.Line, by redshift: Double) {
        move([line.group], by: redshift)
    }

    /// Shows these groups, at a redshift.
    func move(_ groups: Set<String>, by redshift: Double) {
        lines.formUnion(groups)
        self.redshift = redshift
        // Out of the reach of the slider
        if abs(redshift * Self.lightSpeed) > 3000 { shift = .redshift }
    }

    /// - Parameter motion: Of the Earth, if the redshift has it added.
    func markers(unit: String, isVacuum: Bool, motion: Double = 0) -> [PlotData.Marker] {
        let redshift = seen(motion)
        return AppSettings.shared.lineGroups.filter { lines.contains($0.name) }.flatMap { group in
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
        toggles(SpectralLines.all).toggleStyle(.button)
        let own = AppSettings.shared.ownLineGroups
        // More of them would not fit in most windows
        if own.count > 2 {
            let shown = own.count { marks.lines.contains($0.name) }
            Menu(shown > 0 ? "More (\(shown))" : "More") { toggles(own) }.fixedSize().help("The sets of lines from Settings")
        } else {
            toggles(own).toggleStyle(.button)
        }
    }

    private func toggles(_ groups: [SpectralLines]) -> some View {
        ForEach(groups, id: \.name) { group in
            Toggle(group.name, isOn: Binding(get: { marks.lines.contains(group.name) }, set: { isOn in
                if isOn { marks.lines.insert(group.name) } else { marks.lines.remove(group.name) }
            }))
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
