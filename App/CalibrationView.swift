import AppKit
import FITSKit
import SwiftUI

/// Finds the zero point of an image by the stars of a catalogue.
struct CalibrationView: View {
    let viewer: ViewerModel
    let image: ImageModel
    @Bindable var model: CalibrationModel
    @AppStorage("showsCalibration") private var isExpanded = false
    @AppStorage("showsCalibrationOptions") private var showsOptions = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                band
                source
                if let table = columns { TableColumns(columns: table, chosen: $model.columns) }
                DisclosureGroup("Options", isExpanded: $showsOptions) { CalibrationOptionsView(options: $model.options).padding(.top, 4) }
                HStack {
                    Button("Calibrate") { model.calibrate(image, in: viewer) }.disabled(model.isWorking || image.isDetecting || image.overview == nil)
                        .help("Finds the objects, if they are not found yet, and the stars of the catalogue among them")
                    if model.isWorking {
                        ProgressView().controlSize(.small)
                        Text(verbatim: model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        Spacer()
                        Button("Cancel") { model.cancel() }
                    }
                }
                if !model.isWorking, let problem = model.problem { warning(problem) }
                if let result = model.result, let basis = model.basis { summary(result, basis) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            Text("Calibration").font(.headline)
        }
        .padding(8)
    }

    // MARK: What to calibrate by

    private var band: some View {
        HStack {
            Picker("Band", selection: Binding(get: { model.band }, set: { new in
                model.band = new
                if case .online(let catalogue) = model.source, let new, !catalogue.bands.contains(new) { model.source = .automatic }
                guessColumns()
            })) {
                if model.band == nil { Text("Choose…").tag(PhotometricBand?.none) }
                ForEach(Dictionary(grouping: PhotometricBand.allCases, by: \.system).sorted { PhotometricBand.allCases.firstIndex(of: $0.value[0])! < PhotometricBand.allCases.firstIndex(of: $1.value[0])! }, id: \.key) { system, bands in
                    Section(system) { ForEach(bands) { Text($0.rawValue).tag(Optional($0)) } }
                }
            }
            .fixedSize()
            Text(verbatim: model.filter.map { "Filter “\($0)”" } ?? "No filter in the header").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    /// The tables loaded that have positions on the sky.
    private var tables: [(title: String, reference: HDUReference)] {
        viewer.catalogueSources.flatMap { source in
            source.file.catalogues.filter { hdu in
                guard case .table(_, let columns) = hdu.content else { return false }
                return PositionKind.sky.columns(in: columns) != nil
            }
            .map { (source.file.name == source.file.name(of: $0) ? source.file.name : "\(source.title) – \(source.file.menuTitle(of: $0))", source.file.reference($0.index)) }
        }
    }

    private var source: some View {
        Picker("Catalogue", selection: Binding(get: { model.source }, set: { new in
            model.source = new
            guessColumns()
        })) {
            Text(automatic).tag(CalibrationModel.Source.automatic)
            Section("Online") {
                ForEach(PhotometricCatalogue.allCases.filter { model.band.map($0.bands.contains) ?? true }) { Text($0.name).tag(CalibrationModel.Source.online($0)) }
            }
            let tables = tables
            if !tables.isEmpty { Section("Tables") { ForEach(tables, id: \.reference) { Text($0.title).tag(CalibrationModel.Source.table($0.reference)) } } }
            if case .table(let its) = model.source, !tables.contains(where: { $0.reference == its }) { Text("Closed table").tag(model.source) }
        }
    }

    private var automatic: String {
        guard let band = model.band, let region = image.sky?.region(width: image.width, height: image.height) else { return "Automatic" }
        return "Automatic (\(PhotometricCatalogue.choices(for: band, dec: region.dec)[0].name))"
    }

    /// Of the table chosen.
    private var columns: [FITSColumn]? {
        guard case .table(let its) = model.source, let file = OpenFiles.shared.files.first(where: { $0.id == its.file }), file.hdus.indices.contains(its.index),
              case .table(_, let columns) = file.hdus[its.index].content else { return nil }
        return columns
    }

    private func guessColumns() {
        guard let columns else {
            model.columns = .init()
            return
        }
        let found = PhotometricCatalogue.columns(for: model.band, in: columns)
        model.columns = .init(magnitude: found.magnitude, error: found.error, first: found.first, second: found.second)
    }

    // MARK: Result

    @ViewBuilder
    private func summary(_ result: Calibration, _ basis: CalibrationModel.Basis) -> some View {
        Divider()
        let isOutdated = model.isOutdated(for: image)
        Group {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                row("Zero point", String(format: "%.3f ± %.3f", result.zeroPoint, result.zeroPointError) + system(basis))
                    .help("The magnitude of a star with one unit of flux, in the aperture that the objects are measured in: with a radius of \(basis.aperture.formatted(.number.precision(.significantDigits(3)))) pixels")
                if let range = result.range { row("Over the image", String(format: "%.3f – %.3f", range.lowerBound, range.upperBound)) }
                if let term = result.colourTerm, let colour = basis.colour {
                    row("Measures", Self.measured(basis.name, colour, term))
                        .help("What the magnitudes measured in the image are, in the system of the catalogue" + (result.colourError.map { String(format: ". The error of the colour term is %.3f", $0) } ?? ""))
                } else {
                    row("Measures", basis.name)
                }
                row("Scatter", String(format: "%.3f", result.scatter)).help("Deviation of the stars used from the fit")
                row("Stars", "\(result.count(.used)) of \(result.stars.count)" + (result.count(.clipped) > 0 ? ", \(result.count(.clipped)) thrown out" : ""))
                if let depth = result.depth { row("Depth", String(format: "%.2f", depth) + " at S/N = 5").help("In the same aperture, for a star without the colour term") }
                row("By", basis.catalogue)
            }
            .font(.callout.monospacedDigit())
            .textSelection(.enabled)
        }
        .opacity(isOutdated ? 0.5 : 1)
        if isOutdated { warning("Something has changed since then: calibrate again") }
        ForEach(result.notes, id: \.self) { warning($0) }
        if let closest = model.closest { warning("The colour term is large. The filter seems to be closer to \(closest.band.rawValue): \(Self.measured(closest.band.rawValue, closest.band.colourName, closest.colourTerm))") }
        HStack {
            Toggle("Plot", isOn: $model.showsPlot).toggleStyle(.button)
            if (viewer.catalogue?.made as? Calibration)?.id == result.id {
                Button("Show Table") { viewer.showCatalogueTable() }
            } else {
                Button("Mark Stars") { viewer.mark(result, "Calibration", as: "\((viewer.current.name as NSString).deletingPathExtension) calibration", on: image) }
            }
        }
    }

    /// Not known for the tables.
    private func system(_ basis: CalibrationModel.Basis) -> String {
        guard let band = basis.band else { return "" }
        if case .table = basis.source { return "" }
        return band.isVega ? " Vega" : " AB"
    }

    private static func measured(_ name: String, _ colour: String, _ term: Double) -> String { "\(name) \(term > 0 ? "−" : "+") \(String(format: "%.3f", abs(term))) (\(colour))" }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value)
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }
}

/// What to take from a table.
private struct TableColumns: View {
    let columns: [FITSColumn]
    @Binding var chosen: CalibrationModel.Columns

    var body: some View {
        picker("Magnitude", $chosen.magnitude)
        picker("Error", $chosen.error)
        HStack {
            picker("Colour", $chosen.first)
            Text(verbatim: "−")
            picker("Minus", $chosen.second).labelsHidden()
        }
        .help("The difference of two magnitudes, or a single column that has the colour itself")
    }

    private func picker(_ title: String, _ selection: Binding<Int?>) -> some View {
        Picker(title, selection: selection) {
            Text("None").tag(Int?.none)
            ForEach(columns.indices.filter { columns[$0].isScalarNumber }, id: \.self) { Text(columns[$0].name).tag(Optional($0)) }
        }
    }
}

private struct CalibrationOptionsView: View {
    @Binding var options: CalibrationOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Colour term", isOn: $options.usesColour).help("For the filter not to be quite the same as that of the catalogue")
                field("Found", $options.fixedColour).disabled(!options.usesColour)
                    .help("A value to be used instead of finding it, as known for the filter")
            }
            Picker("Zero point", selection: $options.order) {
                Text("The same everywhere").tag(0)
                Text("Linear over the image").tag(1)
                Text("Quadratic").tag(2)
                Text("Cubic").tag(3)
            }
            HStack {
                Text("Magnitudes")
                field("Any", $options.brightest)
                Text(verbatim: "–")
                field("Any", $options.faintest)
            }
            .help("Of the stars of the catalogue to use. Leave out the brightest ones if they are saturated")
            HStack {
                Text("Match within")
                field("Auto", Binding(get: { options.radius }, set: { options.radius = $0.flatMap { $0 > 0 ? $0 : nil } }))
                Text("arcsec")
            }
            .help("Half of the median FWHM unless given")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func field(_ prompt: String, _ value: Binding<Double?>) -> some View {
        TextField(prompt, value: value, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).labelsHidden().frame(width: 56)
    }
}

/// How the stars fit the calibration.
struct CalibrationPane: View {
    @Bindable var viewer: ViewerModel
    @Bindable var model: CalibrationModel
    let calibration: Calibration
    @State private var hovered: Int?

    private static let states: [(state: Calibration.Star.State, name: String, colour: NSColor)] = [
        (.used, "Used", .controlAccentColor), (.clipped, "Thrown out", .systemOrange), (.masked, "Not good enough", .secondaryLabelColor),
    ]

    var body: some View {
        // The points of each series, by their places among the stars
        let hasColour = calibration.stars.contains { $0.colour.isFinite }, isByColour = hasColour && model.abscissa == .colour
        let parts = Self.states.map { part in calibration.stars.indices.filter { calibration.stars[$0].state == part.state } }
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: readout).textSelection(.enabled)
                Spacer()
                ForEach(Array(Self.states.enumerated()), id: \.offset) { i, part in
                    if !parts[i].isEmpty {
                        HStack(spacing: 3) {
                            Circle().fill(Color(nsColor: part.colour)).frame(width: 7, height: 7)
                            Text(verbatim: "\(part.name) \(parts[i].count)")
                        }
                        .fixedSize()
                    }
                }
                if hasColour {
                    Picker("Against", selection: $model.abscissa) { ForEach(CalibrationModel.Abscissa.allCases, id: \.self) { Text($0.rawValue) } }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                Toggle("Grid", isOn: $viewer.showsPlotGrid)
                Button { model.showsPlot = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close the plot")
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .controlSize(.small)
            .padding(.horizontal, 8)
            .frame(height: 24)
            PlotPane(data: data(parts, isByColour: isByColour), zoom: model.zooms[isByColour ? .colour : .magnitude], showsGrid: viewer.showsPlotGrid,
                     onClick: { point in if let star = star(point, parts) { select(star) } }, onHover: { hovered = $0.flatMap { star($0, parts) } })
        }
    }

    private func star(_ point: PlotPoint, _ parts: [[Int]]) -> Int? {
        parts.indices.contains(point.series) && parts[point.series].indices.contains(point.index) ? parts[point.series][point.index] : nil
    }

    /// The marks, if they are of these stars.
    private var marked: CatalogueModel? { viewer.catalogue.flatMap { ($0.made as? Calibration)?.id == calibration.id ? $0 : nil } }

    private func select(_ star: Int) {
        if marked == nil, let image = viewer.image { viewer.mark(calibration, "Calibration", as: "\((viewer.current.name as NSString).deletingPathExtension) calibration", on: image) }
        marked?.selection.rows = [star]
    }

    private var readout: String {
        guard let i = hovered ?? marked?.selection.rows.first, calibration.stars.indices.contains(i) else { return "Measured − catalogue" }
        let star = calibration.stars[i], name = model.basis?.name ?? "Magnitude"
        return String(format: "\(name) = %.3f", star.magnitude) + (star.colour.isFinite ? String(format: "   colour %.3f", star.colour) : "") + String(format: "   residual %+.3f ± %.3f", star.residual, star.error)
    }

    private func data(_ parts: [[Int]], isByColour: Bool) -> PlotData {
        let stars = calibration.stars
        func x(_ i: Int) -> Double { isByColour ? stars[i].colour : stars[i].magnitude }
        var data = PlotData(series: [], xLabel: "", yLabel: "Measured − catalogue, mag")
        if let basis = model.basis { data.xLabel = isByColour ? basis.colour ?? "Colour" : "\(basis.name), mag" }
        for (part, rows) in zip(Self.states, parts) {
            data.series.append(.init(x: rows.map(x), y: rows.map { stars[$0].residual }, style: .points, error: rows.map { stars[$0].error }, symbol: part.state == .used ? .disc : .circle,
                                     colour: part.colour, isFlagged: part.state == .masked, name: part.name))
            data.legend.append((part.name, part.colour))
        }
        let xs = stars.indices.map(x).filter(\.isFinite)
        if let low = xs.min(), let high = xs.max(), low < high {
            let range = (low - (high - low) * 0.03)...(high + (high - low) * 0.03)
            data.xRange = range
            data.series.append(.init(x: [range.lowerBound, range.upperBound], y: [0, 0], colour: .secondaryLabelColor, isBehind: true, isReadable: false))
        }
        if let rows = marked?.selection.rows.filter({ stars.indices.contains($0) }), !rows.isEmpty {
            data.series.append(.init(x: rows.map(x), y: rows.map { stars[$0].residual }, style: .points, symbol: .ring, colour: NSColor(red: 1, green: 0.75, blue: 0, alpha: 1), isReadable: false))
        }
        // Those far away would leave no place for the others
        let most = stars.filter { $0.state == .used }.map { abs($0.residual) }.max() ?? 0
        if most > 0 { data.yRange = -1.5 * most...1.5 * most }
        data.pointSize = stars.count < 1000 ? 5 : 3
        return data
    }
}
