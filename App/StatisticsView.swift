import FITSKit
import SwiftUI

/// Of the plane shown, over the header.
struct StatisticsView: View {
    let viewer: ViewerModel
    let model: ImageModel
    @AppStorage("showsStatistics") private var isExpanded = true

    /// What to read them for: nothing while they are out of sight.
    private struct Wanted: Equatable {
        let plane: Int?
        let correction: Int
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            Group {
                if let statistics = model.statistics, statistics.plane == model.plane {
                    table(statistics)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                }
            }
            .padding(.top, 4)
        } label: {
            Text((model.planeCount > 1 ? "Statistics of plane \(model.plane + 1)" : "Statistics") + (model.correction == nil ? "" : ", corrected")).font(.headline)
        }
        .padding(8)
        .task(id: Wanted(plane: isExpanded && viewer.showsInspector ? model.plane : nil, correction: model.correctionNumber)) {
            if isExpanded, viewer.showsInspector { await model.readStatistics() }
        }
    }

    private func table(_ statistics: ImageStatistics) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
            if statistics.isIncomplete { row("Pixels", "\(statistics.count)", "a part is missing") }
            row("Undefined", "\(statistics.undefined)",
                statistics.undefined > 0 ? String(format: "%.3g%%", 100 * Double(statistics.undefined) / Double(statistics.count + statistics.undefined)) : "")
            if let minimum = statistics.minimum, let maximum = statistics.maximum {
                row("Minimum", model.text(of: minimum.value), Self.position(minimum))
                row("Maximum", model.text(of: maximum.value), Self.position(maximum))
                row("Mean", number(statistics.mean), "")
                row("Median", (statistics.isSampled ? "≈ " : "") + number(statistics.median), "")
                    .help(statistics.isSampled ? "From a sample of a few million pixels" : "")
                row("Std. dev.", number(statistics.deviation), "")
                row("MAD std. dev.", (statistics.isSampled ? "≈ " : "") + number(statistics.robustDeviation), "")
                    .help("1.4826 of the median deviation from the median: the noise, where most of the image is background")
                row("Sum", number(statistics.total), "")
            }
        }
        .inspectorValues()
    }

    private func row(_ title: String, _ value: String, _ note: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).fixedSize().frame(minWidth: InspectorView.titleWidth, alignment: .leading)
            Text(value).textSelection(.enabled)
            Text(note).foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }

    private func number(_ value: Double) -> String { String(format: "%.7g", value) }

    /// FITS counts pixels from 1.
    private static func position(_ extreme: ImageStatistics.Extreme) -> String { "at \(extreme.x + 1), \(extreme.y + 1)" }
}
