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
                InspectorRow("Fluxes") {
                    Picker("Fluxes", selection: $model.options.photometry) {
                        Text("Aperture").tag(Photometry.aperture)
                        Text("PSF").tag(Photometry.psf)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(model.isWorking || image.isFindingPSF)
                }
                .help("What the magnitudes are measured by, a zero point being for one of them only. The PSF is better where the stars overlap, and for the faint ones, but not for galaxies. It is found first if it is not known")
                DisclosureGroup("Options", isExpanded: $showsOptions) { CalibrationOptionsView(options: $model.options).padding(.top, 4) }
                HStack {
                    Button("Calibrate") { model.calibrate(image, in: viewer) }.disabled(model.isWorking || image.isDetecting || image.isFindingPSF || image.overview == nil)
                        .help("Finds the objects, if they are not found yet, and the stars of the catalogue among them")
                    if model.isWorking {
                        ProgressView().controlSize(.small)
                        Text(verbatim: model.status).foregroundStyle(.secondary).lineLimit(2)
                        Spacer()
                        Button("Cancel") { model.cancel() }
                    }
                }
                if !model.isWorking, let problem = model.problem { warning(problem) }
                if let result = model.result, let basis = model.basis { summary(result, basis) }
            }
            .inspectorControls()
        } label: {
            Text("Calibration").font(.headline)
        }
        .padding(8)
    }

    // MARK: What to calibrate by

    private var band: some View {
        InspectorRow("Band") {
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
            .labelsHidden()
            .frame(width: 78)
            Text(verbatim: model.filter.map { "Filter “\($0)”" } ?? "not in header").foregroundStyle(.secondary).lineLimit(1)
                .help(model.filter == nil ? "There is no filter in the header" : "As it is in the header")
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

    private var source: some View { InspectorRow("Catalogue") { sources.labelsHidden() } }

    private var sources: some View {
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
        guard let band = model.band, let region = image.sky?.region(width: image.width, height: image.height) else { return "Auto" }
        return "Auto – \(PhotometricCatalogue.choices(for: band, dec: region.dec)[0].name)"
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
        let isOutdated = model.isOutdated(for: image), isByPSF = result.photometry == .psf
        Group {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                row("Zero point", String(format: "%.3f ± %.3f", result.zeroPoint, result.zeroPointError) + system(basis))
                    .help("The magnitude of a star with one unit of flux, " + (isByPSF ? "by the PSF" : "in the aperture that the objects are measured in: with a radius of \(basis.aperture.formatted(.number.precision(.significantDigits(3)))) pixels"))
                if let range = result.range { row("Over the image", String(format: "%.3f – %.3f", range.lowerBound, range.upperBound)) }
                if let term = result.colourTerm, let colour = basis.colour {
                    row("Instrumental system", Self.measured(basis.name, colour, term))
                        .help("What the magnitudes measured in the image are, in the system of the catalogue" + (result.colourError.map { String(format: ". The error of the colour term is %.3f", $0) } ?? ""))
                } else {
                    row("Instrumental system", basis.name)
                }
                if let added = result.addedFlux {
                    row("Flux offset", String(format: "%+.4g ± %.2g", added.value, added.error))
                        .help(isByPSF ? "What the fluxes by the PSF lack" : "What the flux in the aperture lacks" + String(format: ", which is %+.3g for a pixel of it: the background that was subtracted is off by that", added.value / (.pi * basis.aperture * basis.aperture)))
                }
                if let slope = result.nonlinearity {
                    row("Non-linearity", String(format: "%+.4f ± %.4f", slope.value, slope.error)).help("Magnitudes for each magnitude, from the middle of those of the stars, which the zero point is for")
                }
                row("Scatter", String(format: "%.3f", result.scatter)).help("Deviation of the stars used from the fit")
                row("Stars", "\(result.count(.used)) of \(result.stars.count)" + (result.count(.clipped) > 0 ? ", \(result.count(.clipped)) clipped" : ""))
                if let depth = result.depth { row("Limiting magnitude", String(format: "%.2f", depth) + " at S/N = 5").help((isByPSF ? "By the PSF" : "In the same aperture") + ", for a star without the colour term") }
                if isByPSF {
                    row("Fluxes", "by the PSF").help("With the stars that overlap fitted together")
                } else {
                    row("Aperture", image.text(length: basis.aperture)).help("Radius of the circles that the fluxes are measured in, as chosen in Objects")
                }
                row("Reference catalogue", basis.catalogue)
            }
            .inspectorValues()
        }
        .opacity(isOutdated ? 0.5 : 1)
        if isOutdated { warning("Something has changed since then: calibrate again") }
        ForEach(result.notes, id: \.self) { warning($0) }
        if let closest = model.closest { warning("The colour term is large. The filter seems to be closer to \(closest.band.rawValue): \(Self.measured(closest.band.rawValue, closest.band.colourName, closest.colourTerm))") }
        HStack {
            Toggle("Plot", isOn: Binding(get: { viewer.isSeen(.calibration, of: image) }, set: { viewer.showCalibrationPlot($0, of: image) })).toggleStyle(.button)
                .help("Show the plots of the calibration")
            Menu("Mark") {
                Button("Stars of the Catalogue") { viewer.markCalibration(of: image) }
                Button("All Objects, with Magnitudes") { viewer.markCalibration(of: image, allObjects: true) }
            }
            .fixedSize()
            Spacer()
            Button("Clear") { viewer.clearCalibration(of: image) }.disabled(model.isWorking).help("Forget the calibration, and remove its marks, table and plot")
        }
    }

    /// Not known for the tables.
    private func system(_ basis: CalibrationModel.Basis) -> String {
        guard let band = basis.band else { return "" }
        if case .table = basis.source { return "" }
        return band.isVega ? " Vega" : " AB"
    }

    private static func measured(_ name: String, _ colour: String, _ term: Double) -> String { "\(name) \(term > 0 ? "−" : "+") \(String(format: "%.3f", abs(term))) (\(colour))" }

    private func row(_ title: String, _ value: String) -> some View { InspectorValue(title: title, value: value) }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }
}

/// What to take from a table.
private struct TableColumns: View {
    let columns: [FITSColumn]
    @Binding var chosen: CalibrationModel.Columns

    var body: some View {
        InspectorRow("Magnitude") { picker("Magnitude", $chosen.magnitude) }
        InspectorRow("Error") { picker("Error", $chosen.error) }
        InspectorRow("Colour") {
            picker("Colour", $chosen.first)
            Text(verbatim: "−")
            picker("Minus", $chosen.second)
        }
        .help("The difference of two magnitudes, or a single column that has the colour itself")
    }

    private func picker(_ title: String, _ selection: Binding<Int?>) -> some View {
        Picker(title, selection: selection) {
            Text("None").tag(Int?.none)
            ForEach(columns.indices.filter { columns[$0].isScalarNumber }, id: \.self) { Text(columns[$0].name).tag(Optional($0)) }
        }
        .labelsHidden()
    }
}

private struct CalibrationOptionsView: View {
    @Binding var options: CalibrationOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            InspectorRow {
                field("Auto", $options.fixedColour).disabled(!options.usesColour)
                    .help("A value to be used instead of finding it, as known for the filter")
            } title: {
                Toggle("Colour term", isOn: $options.usesColour).help("For the filter not to be quite the same as that of the catalogue")
            }
            InspectorRow("Zero point") {
                Picker("Zero point", selection: $options.order) {
                    Text("The same everywhere").tag(0)
                    Text("Linear over the image").tag(1)
                    Text("Quadratic").tag(2)
                    Text("Cubic").tag(3)
                }
                .labelsHidden()
            }
            InspectorRow("Also find") {
                ViewThatFits(in: .horizontal) {
                    HStack { terms }
                    VStack(alignment: .leading, spacing: 4) { terms }
                }
            }
            InspectorRow("Magnitudes") {
                field("Any", $options.brightest)
                Text(verbatim: "–")
                field("Any", $options.faintest)
            }
            .help("Of the stars of the catalogue to use. Leave out the brightest ones if they are saturated")
            InspectorRow("Match within") {
                field("Auto", Binding(get: { options.radius }, set: { options.radius = $0.flatMap { $0 > 0 ? $0 : nil } }))
                Text("arcsec")
            }
            .help("Half of the median FWHM unless given")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var terms: some View {
        Toggle("Flux offset", isOn: $options.addsFlux).fixedSize().help("Look for a flux to be added to all, as when the background is not subtracted quite right: the faintest stars are then all too bright, or too faint. It is taken to be small next to the fluxes of the stars, and is only approximate otherwise")
        Toggle("Non-linearity", isOn: $options.isNonlinear).fixedSize().help("Look for a slope of the residuals along the magnitudes, as of a detector that is not quite linear")
    }

    private func field(_ prompt: String, _ value: Binding<Double?>) -> some View {
        TextField(prompt, value: value, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).labelsHidden().frame(width: 56)
    }
}

/// How the stars fit the calibration, and how deep the image is.
struct CalibrationPane: View {
    @Bindable var viewer: ViewerModel
    let image: ImageModel
    @Bindable var model: CalibrationModel
    @State private var hovered: PlotPoint?

    private static let states: [(state: Calibration.Star.State, name: String, colour: NSColor)] = [
        (.used, "Used", .controlAccentColor), (.clipped, "Clipped", .systemOrange), (.masked, "Flagged", .secondaryLabelColor),
    ]
    private static let selected = NSColor(red: 1, green: 0.75, blue: 0, alpha: 1)

    var body: some View {
        if let calibration = model.result { content(calibration) }
    }

    @ViewBuilder
    private func content(_ calibration: Calibration) -> some View {
        let hasColour = calibration.stars.contains { $0.colour.isFinite }, view = model.view == .colour && !hasColour ? .magnitude : model.view
        // The points of each series, by their places among the stars, or the objects
        let parts = view == .depth ? [] : Self.states.filter { view != .map || $0.state == .used }.map { part in calibration.stars.indices.filter { calibration.stars[$0].state == part.state } }
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    legend(calibration, view, parts)
                    switches(hasColour)
                }
                .frame(height: 24)
                VStack(spacing: 0) {
                    HStack { legend(calibration, view, parts) }.frame(height: 24)
                    HStack { switches(hasColour) }.frame(height: 24)
                }
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .controlSize(.small)
            .padding(.horizontal, 8)
            PlotPane(data: view == .depth ? depth(calibration) : view == .map ? map(calibration, parts) : residuals(calibration, parts, isByColour: view == .colour),
                     zoom: model.zooms[view], isLogarithmic: view == .depth, showsGrid: viewer.showsPlotGrid,
                     onClick: { select($0, view, parts) }, onHover: { hovered = $0 })
                .id(view)
        }
        .onChange(of: view) { hovered = nil }
    }

    @ViewBuilder
    private func legend(_ calibration: Calibration, _ view: CalibrationModel.View, _ parts: [[Int]]) -> some View {
        // Of the same width whatever it says, for the rows of the bar not to change as the pointer moves
        Text(verbatim: readout(calibration, view, parts)).textSelection(.enabled).frame(minWidth: 0, idealWidth: 200, maxWidth: .infinity, alignment: .leading)
        if view != .map {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, rows in
                if !rows.isEmpty {
                    HStack(spacing: 3) {
                        Circle().fill(Color(nsColor: Self.states[i].colour)).frame(width: 7, height: 7)
                        Text(verbatim: "\(Self.states[i].name) \(rows.count)")
                    }
                    .fixedSize()
                }
            }
        } else {
            Picker("Of", selection: $model.quantity) {
                Text("Residuals").tag(Calibration.Quantity.residual)
                Text("Zero point").tag(Calibration.Quantity.zeroPoint)
                Text("Zero point of the fit").tag(Calibration.Quantity.model)
                Text("Distance to the catalogue").tag(Calibration.Quantity.separation)
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    @ViewBuilder
    private func switches(_ hasColour: Bool) -> some View {
        Picker("Plot", selection: $model.view) { ForEach(CalibrationModel.View.allCases.filter { hasColour || $0 != .colour }, id: \.self) { Text($0.rawValue) } }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("The residuals against the magnitude and the colour, or over the image, and the signal over the noise of everything found")
        Spacer(minLength: 8)
        Toggle("Grid", isOn: $viewer.showsPlotGrid).fixedSize()
        PlotWindowButton(isDetached: model.isPlotDetached) { viewer.toggleCalibrationWindow(of: image) }
        Button { viewer.showCalibrationPlot(false, of: image) } label: { Image(systemName: "xmark") }
            .buttonStyle(.borderless)
            .help("Close the plot")
    }

    // MARK: Selection

    private func star(_ point: PlotPoint?, _ parts: [[Int]]) -> Int? {
        guard let point, parts.indices.contains(point.series), parts[point.series].indices.contains(point.index) else { return nil }
        return parts[point.series][point.index]
    }

    /// The rows selected, if the marks are the stars, or everything found.
    private func rows(_ calibration: Calibration, ofObjects: Bool) -> IndexSet {
        guard let catalogue = viewer.catalogue else { return [] }
        let isTheirs = ofObjects ? (catalogue.made as? CalibratedObjects)?.calibration.id == calibration.id : (catalogue.made as? Calibration)?.id == calibration.id
        return isTheirs ? catalogue.selection.rows : []
    }

    private func select(_ point: PlotPoint, _ view: CalibrationModel.View, _ parts: [[Int]]) {
        guard let result = model.result, viewer.image?.options === image.options else { return }
        let isOfObjects = view == .depth
        guard let row = isOfObjects ? (point.series == 0 ? point.index : nil) : star(point, parts) else { return }
        let made = viewer.catalogue?.made
        if (isOfObjects ? (made as? CalibratedObjects)?.calibration.id : (made as? Calibration)?.id) != result.id { viewer.markCalibration(of: image, allObjects: isOfObjects) }
        viewer.catalogue?.selection.rows = [row]
    }

    // MARK: What is shown

    private var name: String { model.basis?.name ?? "Magnitude" }

    private func readout(_ calibration: Calibration, _ view: CalibrationModel.View, _ parts: [[Int]]) -> String {
        if view == .depth {
            guard let measurements = model.objects?.measurements(by: calibration.photometry) else { return "" }
            guard let i = hovered.flatMap({ $0.series == 0 ? $0.index : nil }) ?? rows(calibration, ofObjects: true).first, measurements.indices.contains(i) else {
                return calibration.depth.map { String(format: "\(name) = %.2f at S/N = 5", $0) } ?? "\(measurements.count) objects"
            }
            let its = measurements[i]
            return String(format: "\(name) = %.3f   S/N %.3g   x %.1f  y %.1f", its.magnitude + calibration.zeroPoint(x: its.x, y: its.y, magnitude: its.magnitude).value, its.ratio, its.x, its.y)
        }
        guard let i = star(hovered, parts) ?? rows(calibration, ofObjects: false).first, calibration.stars.indices.contains(i) else { return view == .map ? "Medians of the stars used" : "Measured − catalogue" }
        let star = calibration.stars[i]
        return String(format: "\(name) = %.3f", star.magnitude) + (star.colour.isFinite ? String(format: "   colour %.3f", star.colour) : "")
            + String(format: "   residual %+.3f ± %.3f", star.residual, star.error) + (view == .map ? String(format: "   zero point %.3f   %.2f″ away", calibration.value(of: .zeroPoint, for: star), star.separation) : "")
    }

    private func residuals(_ calibration: Calibration, _ parts: [[Int]], isByColour: Bool) -> PlotData {
        let stars = calibration.stars
        func x(_ i: Int) -> Double { isByColour ? stars[i].colour : stars[i].magnitude }
        var data = PlotData(series: [], xLabel: isByColour ? model.basis?.colour ?? "Colour" : "\(name), mag", yLabel: "Residual, mag")
        data.isPlane = true
        for (part, rows) in zip(Self.states, parts) {
            data.series.append(.init(x: rows.map(x), y: rows.map { stars[$0].residual }, style: .points, error: rows.map { stars[$0].error }, symbol: part.state == .used ? .disc : .circle,
                                     colour: part.colour, isFlagged: part.state == .masked, name: part.name))
            data.legend.append((part.name, part.colour))
        }
        if let range = Self.range(stars.indices.map(x)) {
            data.xRange = range
            data.series.append(.init(x: [range.lowerBound, range.upperBound], y: [0, 0], colour: .secondaryLabelColor, isBehind: true, isReadable: false))
        }
        let rows = rows(calibration, ofObjects: false).filter { stars.indices.contains($0) }
        if !rows.isEmpty { data.series.append(ring(rows.map(x), rows.map { stars[$0].residual })) }
        // Those far away would leave no place for the others
        let most = stars.filter { $0.state == .used }.map { abs($0.residual) }.max() ?? 0
        if most > 0 { data.yRange = -1.5 * most...1.5 * most }
        data.pointSize = stars.count < 1000 ? 5 : 3
        return data
    }

    private func map(_ calibration: Calibration, _ parts: [[Int]]) -> PlotData {
        let quantity = model.quantity, map = calibration.map(of: quantity, width: image.width, height: image.height), known = map.values.filter(\.isFinite)
        var low = known.min() ?? 0, high = known.max() ?? 1
        // With no residual in the middle, and no distance at the start
        if quantity == .residual { (low, high) = (-max(abs(low), abs(high)), max(abs(low), abs(high))) }
        if quantity == .separation { low = 0 }
        if !(high - low > 1e-4) { (low, high) = (low - 0.005, high + 0.005) }
        let x = 0.5...Double(image.width) + 0.5, y = 0.5...Double(image.height) + 0.5, rows = parts.first ?? []
        var data = PlotData(series: [.init(x: rows.map { calibration.stars[$0].x }, y: rows.map { calibration.stars[$0].y }, style: .points, symbol: .circle, colour: .labelColor)], xLabel: "x, pixels", yLabel: "y, pixels")
        data.map = PlotData.Map(columns: map.columns, rows: map.rows, values: map.values, x: x, y: y, range: low...high, colormap: quantity == .residual ? .coolwarm : .viridis,
                                label: quantity == .separation ? "arcsec" : "mag")
        (data.xRange, data.yRange, data.pointSize) = (x, y, 2)
        let selected = self.rows(calibration, ofObjects: false).filter { calibration.stars.indices.contains($0) }
        if !selected.isEmpty { data.series.append(ring(selected.map { calibration.stars[$0].x }, selected.map { calibration.stars[$0].y })) }
        return data
    }

    private func depth(_ calibration: Calibration) -> PlotData {
        var data = PlotData(series: [], xLabel: "\(name), mag", yLabel: "S/N")
        data.isPlane = true
        guard let objects = model.objects else { return data }
        let all = objects.measurements(by: calibration.photometry), magnitudes = all.map { $0.magnitude + calibration.zeroPoint(x: $0.x, y: $0.y, magnitude: $0.magnitude).value }
        data.series = [.init(x: magnitudes, y: all.map(\.ratio), style: .points)]
        data.pointSize = all.count < 1000 ? 5 : 3
        guard let noise = objects.noise(by: calibration.photometry) else { return data }
        func limit(_ ratio: Double) -> Double { calibration.calibrated(-2.5 * log10(noise.flux(ratio: ratio))) }
        data.markers = [10, 5, 3].map { .init(x: limit($0), label: String(format: "S/N %.0f: %.2f", $0, limit($0)), isDimmed: $0 != 5) }
        if let range = Self.range(magnitudes + [limit(3)]) {
            data.xRange = range
            // By the magnitudes as measured, which the noise is of
            var line: [(x: Double, y: Double)] = []
            for i in 0...240 {
                let magnitude = range.lowerBound - calibration.zeroPoint + Double(i - 20) / 200 * (range.upperBound - range.lowerBound), x = calibration.calibrated(magnitude)
                if range.contains(x), x > line.last?.x ?? -.infinity { line.append((x, noise.ratio(flux: pow(10, -0.4 * magnitude)))) }
            }
            data.series.append(.init(x: line.map(\.x), y: line.map(\.y), colour: .secondaryLabelColor, isReadable: false))
        }
        let rows = rows(calibration, ofObjects: true).filter { all.indices.contains($0) }
        if !rows.isEmpty { data.series.append(ring(rows.map { magnitudes[$0] }, rows.map { all[$0].ratio })) }
        return data
    }

    private func ring(_ x: [Double], _ y: [Double]) -> PlotData.Series { .init(x: x, y: y, style: .points, symbol: .ring, colour: Self.selected, isReadable: false) }

    /// With some place at the ends.
    private static func range(_ values: [Double]) -> ClosedRange<Double>? {
        let known = values.filter(\.isFinite)
        guard let low = known.min(), let high = known.max(), low < high else { return nil }
        return (low - (high - low) * 0.03)...(high + (high - low) * 0.03)
    }
}
