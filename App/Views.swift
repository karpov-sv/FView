import FITSKit
import SwiftUI

struct SidebarView: View {
    @Bindable var model: ViewerModel
    /// The name of a file just clicked, until it is known what to select for it.
    @State private var named: HDUReference?
    @State private var dropIndex: Int?

    var body: some View {
        let group = Set(model.group)
        List(selection: selection) {
            // A file alone goes without its name
            let isAlone = model.roots.count == 1
            ForEach(model.roots) { file in
                let number = model.files.firstIndex { $0 === file } ?? 0
                Group {
                    if !isAlone, file.listed.count == 1, let hdu = file.listed.first {
                        row(hdu, of: file, title: model.title(of: file), isFile: true, group).padding(.leading, 16).overlay(alignment: .top) { dropLine(number) }
                        made(of: hdu, in: file, group).padding(.leading, 40)
                    } else {
                        // Not a DisclosureGroup, which adds its rows too late for the selected one to be highlighted
                        if !isAlone { FileRow(file: file, model: model, title: model.title(of: file)).contextMenu { menu(file) }.overlay(alignment: .top) { dropLine(number) } }
                        if isAlone || file.isExpanded {
                            ForEach(file.listed, id: \.index) { hdu in
                                row(hdu, of: file, title: file.title(of: hdu), group).padding(.leading, isAlone ? 0 : 24)
                                    .overlay(alignment: .top) { if isAlone, hdu.index == file.listed.first?.index { dropLine(number) } }
                                made(of: hdu, in: file, group).padding(.leading, isAlone ? 24 : 48)
                            }
                        }
                    }
                }
            }
            if dropIndex == model.files.count { dropLine(model.files.count) }
        }
        .onDrop(of: [.fileURL, FileDrag.type], delegate: FileDrop(model: model, index: $dropIndex))
        .safeAreaInset(edge: .top, spacing: 0) { if BlinkBar.isNeeded(model) { BlinkBar(viewer: model) } }
        .safeAreaInset(edge: .bottom) {
            if let problem = model.current.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).padding(8)
            }
        }
    }

    /// Not optional, for a click outside of the items to leave the selected one. There is none while the first is being looked for.
    private var selection: Binding<HDUReference> {
        Binding(get: {
            if let named { return named }
            let file = model.origin(of: model.current) ?? model.current
            let isHidden = model.roots.count > 1 && file.listed.count > 1 && !file.isExpanded
            return isHidden ? file.reference(FileRow.index) : model.selection ?? model.current.reference(FileRow.index)
        }, set: { new in
            // The name of a file stands for what was shown of it last
            guard new.index == FileRow.index else {
                model.selection = new
                return
            }
            guard let file = model.files.first(where: { $0.id == new.file }) else { return }
            let isStep = NSApp.currentEvent?.type == .keyDown
            // Once the list is done with its own change, or it would have both highlighted
            named = new
            DispatchQueue.main.async {
                if isStep { model.step(to: file) } else { model.select(file) }
                named = nil
            }
        })
    }

    /// Where the file dragged would go.
    @ViewBuilder private func dropLine(_ index: Int) -> some View {
        if dropIndex == index { Capsule().fill(Color.accentColor).frame(height: 2).offset(y: -3).allowsHitTesting(false) }
    }

    @ViewBuilder private func menu(_ file: OpenFile) -> some View {
        if model.canMove(file) { Button("Move to New Window") { model.moveToNewWindow?(file, nil) } }
        Button(model.origin(of: file) == nil ? "Save File…" : "Save Table…") {
            if let window = Document.of(file)?.window?.window, window.attachedSheet == nil { SavePanel.save(file, over: window) }
        }
        if model.files.count > 1 {
            Button("Save All Files…") {
                if let window = Document.of(file)?.window?.window, window.attachedSheet == nil { SavePanel.saveAll(model.files, over: window) }
            }
        }
        Button(model.origin(of: file) == nil ? "Close File" : "Close Table") { model.close?(file) }
    }

    /// The tables made of an HDU, under it.
    private func made(of hdu: FITSHDU, in file: OpenFile, _ group: Set<HDUReference>) -> some View {
        ForEach(model.parts(of: file, hdu: hdu.index)) { part in
            if let table = part.listed.first { row(table, of: part, title: part.origin?.title ?? part.name, group) }
        }
    }

    private func row(_ hdu: FITSHDU, of file: OpenFile, title: String, isFile: Bool = false, _ group: Set<HDUReference>) -> some View {
        let reference = file.reference(hdu.index), isCandidate = model.groups.contains(reference), isGraph = model.groups.isGraph(reference)
        let isAlike = isCandidate && model.selection.map { model.groups.areAlike($0, reference) } ?? false, isGroupable = isAlike && (reference != model.selection || !group.isEmpty)
        return HStack(spacing: 4) {
            label(hdu, of: file, title: title, isFile: isFile)
            // Always has its place, for the name not to be shortened in another way when selected
            if isCandidate {
                GroupMark(isIn: group.contains(reference), kind: isGraph ? "Spectrum" : "Image") { model.toggleInGroup(reference) }
                    .opacity(isGroupable ? 1 : 0).disabled(!isGroupable)
            }
        }
        .contextMenu {
            if isAlike {
                if isGroupable {
                    Button(group.contains(reference) ? "Remove from Group" : "Group with the Selected \(isGraph ? "Spectrum" : "Image")") { model.toggleInGroup(reference) }
                }
                if model.groups.isManual(reference) { Button("Group Automatically") { model.resetGroup(reference) } }
                if isGroupable || model.groups.isManual(reference) { Divider() }
            }
            Button(file.isConverted ? "Show Columns" : "Show Header") { HeaderWindowController.show(hdu, of: file) }
            Divider()
            menu(file)
        }
        .tag(reference)
    }

    private func label(_ hdu: FITSHDU, of file: OpenFile, title: String, isFile: Bool) -> some View {
        Label {
            VStack(alignment: .leading) {
                // As the names of the files with more HDUs, for all of them to stand out
                Text(title).fontWeight(isFile ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                Text((file.image(of: hdu) ?? hdu).summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } icon: {
            Image(systemName: (file.image(of: hdu) ?? hdu).symbol)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { FileHandle(file: file, model: model) }
        .help(model.files.count == 1 ? "\(file.name(of: hdu))\n\(hdu.summary)" : "\(file.name)\n\(file.name(of: hdu))\n\(hdu.summary)")
    }
}

/// Whether an image or a spectrum is in the group of the selected one. Those that are not have it under the pointer only.
private struct GroupMark: View {
    let isIn: Bool
    let kind: String
    let action: () -> Void
    @State private var isOver = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isIn ? "circle.fill" : "circle").font(.system(size: 8)).foregroundStyle(.secondary)
                .opacity(isIn || isOver ? 1 : 0).frame(width: 16, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isOver = $0 }
        .help(isIn ? "In the group of the selected \(kind.lowercased()). Click to remove it" : "Click to group it with the selected \(kind.lowercased())")
        .accessibilityLabel(isIn ? "Remove from Group" : "Group with the Selected \(kind)")
    }
}

/// The name of a file among others, over its HDUs.
private struct FileRow: View {
    /// In place of that of an HDU.
    static let index = -1

    let file: OpenFile
    let model: ViewerModel
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Button { withAnimation { file.isExpanded.toggle() } } label: {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(file.isExpanded ? 90 : 0)).frame(width: 12, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(file.isExpanded ? "Collapse" : "Expand")
            Label(title, systemImage: "doc").fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay { FileHandle(file: file, model: model) }
        }
        .help(file.url.path)
        .tag(file.reference(Self.index))
    }
}

struct ContentView: View {
    let model: ViewerModel

    var body: some View {
        if let spectrum = model.spectrum, !model.showsData {
            SpectrumPane(viewer: model, model: spectrum)
        } else if let image = model.image {
            // The same view for all the images, for them to be blinked
            ImagePane(viewer: model, model: image)
        } else if let table = model.table {
            TablePane(viewer: model, model: table).id(ObjectIdentifier(table))
        } else if model.isLoading {
            ProgressView()
        } else if let hdu = model.selected {
            ContentUnavailableView("No Data", systemImage: hdu.symbol,
                                   description: Text(hdu.hasData ? "Nothing here can be plotted." : hdu.isTable ? "This table is empty." : "This HDU has only a header."))
        }
    }
}

/// Over a pane at the bottom, to change its height.
struct PaneDivider: View {
    @Binding var height: Double
    let range: ClosedRange<Double>
    @State private var heightBeforeDrag: Double?

    var body: some View {
        Divider().overlay {
            Color.clear.frame(height: 8).contentShape(Rectangle())
                .onHover { $0 ? NSCursor.resizeUpDown.push() : NSCursor.pop() }
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                    let start = heightBeforeDrag ?? height
                    heightBeforeDrag = start
                    height = min(max(start - drag.translation.height, range.lowerBound), range.upperBound)
                }.onEnded { _ in heightBeforeDrag = nil })
        }
    }
}

/// Between the plots under an image.
private struct PlotTabs: View {
    @Binding var selection: ImagePlot
    let plots: [ImagePlot]
    let profile: String

    var body: some View {
        Picker("Plot", selection: $selection) {
            ForEach(plots, id: \.self) { Text($0 == .profile ? profile : $0 == .pixels ? "Light Curve" : "Calibration").tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
        .frame(maxWidth: .infinity).frame(height: 26)
    }
}

struct ImagePane: View {
    @Bindable var viewer: ViewerModel
    @Bindable var model: ImageModel
    @AppStorage("plotHeight") private var plotHeight = 200.0

    /// Also while the plot is hidden.
    private struct Measuring: Equatable {
        let image: UUID
        let measured: ImageModel.Measured?
    }

    var body: some View {
        content.task(id: Measuring(image: model.id, measured: model.measured)) { await model.measure() }
    }

    private var content: some View {
        VStack(spacing: 0) {
            controls.padding(8)
            Divider()
            let tiles = viewer.tiles
            if !tiles.isEmpty { TileGrid(viewer: viewer, tiles: tiles).frame(minHeight: 100) } else { canvas }
            let plots = viewer.plots(of: model)
            if let first = plots.first {
                PaneDivider(height: $plotHeight, range: 120...600)
                VStack(spacing: 0) {
                    if plots.count > 1 {
                        PlotTabs(selection: Binding { plots.contains(viewer.frontPlot) ? viewer.frontPlot : first } set: { viewer.frontPlot = $0 }, plots: plots, profile: model.cut?.aperture == nil ? "Profile" : "Radial Profile")
                        Divider()
                    }
                    switch plots.contains(viewer.frontPlot) ? viewer.frontPlot : first {
                    case .profile: ProfilePane(viewer: viewer, model: model).id(model.id)
                    case .calibration: CalibrationPane(viewer: viewer, image: model, model: model.options.calibration).id(model.id)
                    case .pixels: if let pixels = model.options.pixels { PixelCurvePane(viewer: viewer, image: model, model: pixels).id(model.id) }
                    }
                }
                .frame(height: plotHeight)
                // The one that the pointer was over goes away without telling that it left
                .onChange(of: viewer.frontPlot) { model.marked = nil }
            }
            Divider()
            HStack {
                Text((viewer.pointed ?? model).readout).textSelection(.enabled).layoutPriority(1)
                if !model.readout.isEmpty { ChannelValues(viewer: viewer) }
                if let catalogue = viewer.catalogue { CatalogueReadout(model: catalogue, isSelectedOnly: viewer.showsMarkDetails).padding(.leading, 8) }
                Spacer()
                if model.isSaving {
                    ProgressView().controlSize(.small)
                    Text("Saving")
                }
                if !viewer.isMatched(model) || viewer.combined.contains(where: { !viewer.isMatched($1) }) {
                    Text("Matched by pixels").foregroundStyle(.secondary)
                        .help("This image, or one of those shown with it, has no coordinates on the sky that would be good enough")
                }
                if model.overview != nil, let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                }
                Text(String(format: model.zoom < 0.1 ? "%.2g%%" : "%.0f%%", model.zoom * 100))
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(height: 24)
        }
        .onChange(of: model.plane) { viewer.updateTiles() }
    }

    /// The only image, with its axis.
    @ViewBuilder private var canvas: some View {
        HStack(spacing: 0) {
            if let spectral = model.spectral, !spectral.isHorizontal { WavelengthAxis(model: model, axis: spectral.axis, isVertical: true) }
            ImageCanvasView(viewer: viewer, model: model)
                .overlay {
                    if model.overview == nil {
                        if let problem = model.problem {
                            ContentUnavailableView("Cannot Read the Image", systemImage: "exclamationmark.triangle", description: Text(problem))
                        } else {
                            ProgressView()
                        }
                    }
                }
                .frame(minHeight: 100)
                .background { if !viewer.assigned.isEmpty { ChannelReader(viewer: viewer) } }
        }
        if let spectral = model.spectral, spectral.isHorizontal { WavelengthAxis(model: model, axis: spectral.axis, isVertical: false) }
    }

    /// A strip over the divider, to drag it by.
    private var controls: some View {
        let isCombined = !viewer.combined.isEmpty
        return VStack(spacing: 6) {
            HStack {
                PlotOrDataPicker(viewer: viewer)
                let hasPixels = model.options.pixels != nil
                Picker("Tool", selection: Binding { viewer.tool == .pixels && !hasPixels ? .pan : viewer.tool } set: { viewer.tool = $0 }) {
                    ForEach(ImageTool.allCases.filter { hasPixels || $0 != .pixels }, id: \.self) { Label($0.title, systemImage: $0.symbol).help($0.title) }
                }
                .pickerStyle(.segmented)
                .labelStyle(.iconOnly)
                .labelsHidden()
                .fixedSize()
                DisplayMenu(title: "Cuts", symbol: "chart.bar.xaxis", value: (model.display.interval?.title ?? "Manual") + (model.display.isLocal ? ", local" : "")) {
                    Picker("Cuts", selection: $model.display.interval) {
                        CutsChoices()
                        if model.display.interval == nil { Text("Manual").tag(DisplayInterval?.none) }
                    }
                    Divider()
                    Toggle("Local", isOn: Binding(get: { model.display.isLocal }, set: { model.setLocal($0) }))
                }
                .help("Cuts: the values shown as the darkest and the brightest. Local ones are for the part of the image in sight, following it. Turning them off keeps them")
                DisplayMenu(title: "Stretch", symbol: "function", value: (viewer.jointStretch ?? model.display.stretch).rawValue.capitalized + (viewer.jointStretch == nil ? "" : ", joint")) {
                    Picker("Stretch", selection: viewer.jointStretch == nil ? $model.display.stretch : $viewer.combinedStretch) { StretchChoices() }
                    if isCombined {
                        Divider()
                        Toggle("Keep Colours", isOn: $viewer.keepsColours)
                    }
                }
                .help("Stretch: how the brightness grows between the cuts." + (isCombined ? " With Keep Colours it is one for all three images, by their mean, and what is bright does not turn white" : ""))
                DisplayMenu(title: "Colours", symbol: "paintpalette", value: model.display.colormap.rawValue.capitalized + (model.display.isInverted ? ", inverted" : "")) {
                    Picker("Colours", selection: $model.display.colormap) { ColourChoices() }
                    Divider()
                    Toggle("Invert", isOn: $model.display.isInverted)
                }
                .help(isCombined ? "The colours are those of the three images now" : "Colours").disabled(isCombined)
                if model.sky != nil {
                    Group {
                        Toggle(isOn: $viewer.showsGrid) { Image(systemName: "grid") }
                            .help("Lines of the coordinates on the sky").accessibilityLabel("Coordinate Grid")
                        Toggle(isOn: $viewer.showsCompass) { Image(systemName: "safari") }
                            .help("Where north and east are").accessibilityLabel("North and East")
                        Toggle(isOn: $viewer.isNorthUp) { Image(systemName: "location.north.line") }
                            .help("Turn the image for the north to be up and the east to the left").accessibilityLabel("North Up")
                            .disabled(model.northUp == nil)
                    }
                    .toggleStyle(.button)
                }
                CorrectionsButton(viewer: viewer, model: model)
                MatchMenu(viewer: viewer)
                CatalogueMenu(viewer: viewer)
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
            if !viewer.assigned.isEmpty { ChannelBar(viewer: viewer) }
            HStack {
                CutField(value: model.cuts.low) { model.setCuts(low: $0, high: model.cuts.high) }
                HistogramView(model: model)
                CutField(value: model.cuts.high) { model.setCuts(low: model.cuts.low, high: $0) }
            }
            if model.hasLines {
                HStack {
                    LineButtons(marks: viewer.lineMarks, isVacuum: model.spectral?.axis.isVacuum ?? false)
                    Spacer(minLength: 0)
                }
                if viewer.lineMarks.isShiftable { ShiftControls(marks: viewer.lineMarks) }
            }
            if let catalogue = viewer.catalogue { CatalogueBar(viewer: viewer, model: catalogue).id(ObjectIdentifier(catalogue)) }
            if model.planeCount > 1 {
                PlaneBar(viewer: viewer, model: model).id(model.id)
            }
        }
        .controlSize(.small)
    }
}

/// A limit of the cuts, to be typed in. Takes effect on Return only, so that just passing through does not round it.
private struct CutField: View {
    let value: Double
    let action: (Double) -> Void
    @State private var text = ""

    var body: some View {
        TextField("", text: $text)
            .frame(width: 90)
            .monospacedDigit()
            .onSubmit {
                if let new = Double(text.trimmingCharacters(in: .whitespaces)) { action(new) }
                text = formatted
            }
            .onChange(of: value, initial: true) { text = formatted }
    }

    private var formatted: String { String(format: "%.6g", value) }
}

/// The distribution of the values, with the cuts to drag: either edge, or both by the middle.
private struct HistogramView: View {
    let model: ImageModel
    @State private var start: (low: Double, high: Double, part: Part)?

    private enum Part { case low, high, both }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            Canvas { context, size in
                guard let histogram = model.histogram else { return }
                let low = position(model.cuts.low, histogram, size.width), high = position(model.cuts.high, histogram, size.width)
                context.fill(Path(CGRect(x: low, y: 0, width: high - low, height: size.height)), with: .color(.accentColor.opacity(0.25)))
                let step = size.width / CGFloat(histogram.bars.count)
                var bars = Path()
                for (i, bar) in histogram.bars.enumerated() {
                    bars.addRect(CGRect(x: CGFloat(i) * step, y: size.height * (1 - bar), width: step, height: size.height * bar))
                }
                context.fill(bars, with: .color(.secondary))
                for x in [low, high] {
                    context.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(.accentColor))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag($0, width) }.onEnded { _ in start = nil })
        }
        .frame(height: 32)
        .help("Drag the edges to change the contrast, or the middle for the brightness")
    }

    private func position(_ value: Double, _ histogram: Histogram, _ width: CGFloat) -> CGFloat {
        let range = histogram.range
        return min(max((value - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1) * width
    }

    private func drag(_ drag: DragGesture.Value, _ width: CGFloat) {
        guard let histogram = model.histogram, width > 0 else { return }
        let x = drag.startLocation.x
        let start = start ?? {
            let low = position(model.cuts.low, histogram, width), high = position(model.cuts.high, histogram, width)
            let edge = min(8, (high - low) / 3)
            let part: Part = x > low + edge && x < high - edge ? .both : abs(x - low) < abs(x - high) || x < low ? .low : .high
            return (model.cuts.low, model.cuts.high, part)
        }()
        self.start = start
        guard drag.translation.width != 0 else { return }
        let range = histogram.range, shift = drag.translation.width / width * (range.upperBound - range.lowerBound)
        let least = (range.upperBound - range.lowerBound) / 1000
        switch start.part {
        case .low: model.setCuts(low: min(start.low + shift, start.high - least), high: start.high)
        case .high: model.setCuts(low: start.low, high: max(start.high + shift, start.low + least))
        case .both: model.setCuts(low: start.low + shift, high: start.high + shift)
        }
    }
}

/// What is on the right: the header, with the statistics of an image, or the columns if there is none in the file.
struct InspectorView: View {
    let model: ViewerModel
    /// Of the header, for some of it to be seen under everything else.
    private static let leastHeight = 280.0
    /// For the controls and the values to begin at the same place in all the sections.
    static let titleWidth = 84.0
    @AppStorage("showsHeader") private var showsHeader = true
    @AppStorage("showsColumns") private var showsColumns = true

    var body: some View {
        GeometryReader { pane in
            // The header takes what is left, and the pane scrolls once that is too little
            ScrollView {
                VStack(spacing: 0) {
                    OverviewView(model: model)
                    Divider()
                    if let spectrum = model.spectrum, spectrum.plot.hasContinuum, !model.showsData {
                        ContinuumView(viewer: model, model: spectrum)
                        Divider()
                        LineSearchView(model: spectrum)
                        if spectrum.hasLines {
                            Divider()
                            RedshiftView(model: spectrum)
                            if spectrum.plot.canCorrelate {
                                Divider()
                                CorrelationView(viewer: model, spectrum: spectrum)
                            }
                        }
                        Divider()
                    }
                    if let spectrum = model.spectrum, spectrum.hasFit, !model.showsData {
                        LineFitView(viewer: model, model: spectrum)
                        Divider()
                    }
                    if let spectrum = model.spectrum, spectrum.plot.isLightCurve, !model.showsData {
                        if let curve = spectrum.curve {
                            PeriodView(viewer: model, curve: curve, model: spectrum.period) {}.id(ObjectIdentifier(spectrum))
                            Divider()
                        }
                    }
                    if let image = model.image {
                        if let pixels = image.options.pixels {
                            PixelView(viewer: model, image: image, model: pixels).id(ObjectIdentifier(pixels))
                            Divider()
                        }
                        if image.cut?.aperture != nil {
                            CircleView(viewer: model, model: image).id(ObjectIdentifier(image))
                            Divider()
                        }
                        CorrectionsView(model: image).id(ObjectIdentifier(image))
                        Divider()
                        ObjectsView(viewer: model, model: image).id(ObjectIdentifier(image))
                        Divider()
                        CalibrationView(viewer: model, image: image, model: image.options.calibration).id(ObjectIdentifier(image))
                        Divider()
                        StatisticsView(viewer: model, model: image).id(ObjectIdentifier(image))
                        Divider()
                    } else if let table = model.table {
                        if let plot = table.plot, let curve = plot.curve {
                            PeriodView(viewer: model, curve: curve, model: plot.period) { BandPicker(model: plot) }.id(ObjectIdentifier(plot.period))
                            Divider()
                        }
                        ColumnStatisticsView(viewer: model, model: table).id(ObjectIdentifier(table))
                        // Other formats have nothing else there, and theirs take the place of the header
                        if !model.current.isConverted {
                            DisclosureGroup(isExpanded: $showsColumns) {
                                ColumnsView(hdu: table.hdu, table: table).frame(height: min(CGFloat(table.columns.count) * 24 + 90, 300)).padding(.horizontal, -8)
                            } label: { Text("Columns").font(.headline) }
                            .padding(8)
                            Divider()
                        }
                    }
                    // With nothing inside, as what is there would not take the height left
                    DisclosureGroup(isExpanded: $showsHeader) {} label: { Text(model.current.isConverted ? "Columns" : "Header").font(.headline) }
                        .padding(8)
                    if showsHeader {
                        Group {
                            if model.current.isConverted { ColumnsView(hdu: model.selected, table: model.table, open: openHeader) } else { HeaderView(hdu: model.selected, open: openHeader) }
                        }
                        .frame(minHeight: Self.leastHeight)
                    }
                }
                .frame(minHeight: pane.size.height, alignment: .top)
            }
        }
    }

    private func openHeader() {
        if let hdu = model.selected { HeaderWindowController.show(hdu, of: model.current) }
    }
}

/// A control in the inspector, with what it is of in a column that all of them share.
struct InspectorRow<Title: View, Content: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let title: Title

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            title.lineLimit(1).frame(width: InspectorView.titleWidth, alignment: .leading)
            HStack(alignment: .firstTextBaseline, spacing: 6) { content }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension InspectorRow where Title == Text {
    init(_ title: String, @ViewBuilder content: () -> Content) { self.init(content: content) { Text(title) } }
}

extension View {
    /// Controls of a section of the inspector.
    func inspectorControls() -> some View { controlSize(.small).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4) }

    /// Names and values, with the values under the controls.
    func inspectorValues() -> some View { font(.subheadline.monospacedDigit()).frame(maxWidth: .infinity, alignment: .leading) }
}

/// A value found, in a grid.
struct InspectorValue: View {
    let title, value: String

    var body: some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).fixedSize().frame(minWidth: InspectorView.titleWidth, alignment: .leading)
            Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct MeasuredRow {
    let title, value: String
    var help = ""

    /// To be copied, with tabs.
    static func text(_ rows: [MeasuredRow]) -> String { rows.map { "\($0.title)\t\($0.value)" }.joined(separator: "\n") }
}

/// A section of the inspector with what was measured, which can be copied.
struct MeasuredSection<Top: View, Controls: View>: View {
    let title: String
    let rows: [MeasuredRow]
    /// Of the rows, unless there is more to copy.
    let copied: String
    @AppStorage var isExpanded: Bool
    let top: Top
    let controls: Controls

    init(title: String, rows: [MeasuredRow], copied: String? = nil, isExpanded: AppStorage<Bool>, @ViewBuilder top: () -> Top = { EmptyView() }, @ViewBuilder controls: () -> Controls) {
        (self.title, self.rows, self.copied, self.top, self.controls) = (title, rows, copied ?? MeasuredRow.text(rows), top(), controls())
        _isExpanded = isExpanded
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                top
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                    ForEach(rows, id: \.title) { InspectorValue(title: $0.title, value: $0.value).help($0.help) }
                }
                .inspectorValues()
                controls
            }
            .inspectorControls()
        } label: {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(copied, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .help("Copy all of it")
                    .accessibilityLabel("Copy")
            }
        }
        .padding(8)
    }
}

/// Over a header or a list of columns.
private struct SearchField: View {
    let title: String
    @Binding var text: String
    /// Opens the same in a window. Nil if it is in one.
    let open: (() -> Void)?

    var body: some View {
        HStack {
            TextField(title, text: $text).textFieldStyle(.roundedBorder)
            if let open {
                Button(action: open) { Image(systemName: "macwindow.on.rectangle") }
                    .buttonStyle(.borderless).help("Open in a window of its own").accessibilityLabel("Open in Window")
            }
        }
        .padding([.horizontal, .bottom], 8)
        .padding(.top, open == nil ? 8 : 0)
    }
}

struct ColumnsView: View {
    let hdu: FITSHDU?
    /// To choose there which of them it has. Nil if it is not shown.
    var table: TableModel?
    var open: (() -> Void)?
    @State private var search = ""

    private struct Row: Identifiable {
        let id: Int
        let name, type, unit, comment: String
    }

    private var rows: [Row] {
        guard let hdu, case .table(_, let columns) = hdu.content else { return [] }
        return columns.map {
            Row(id: $0.index, name: $0.name, type: $0.typeName, unit: $0.unit ?? "", comment: hdu.header.string("TCOMM\($0.index)") ?? "")
        }.filter { row in
            search.isEmpty || [row.name, row.unit, row.comment].contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SearchField(title: "Search the columns", text: $search, open: open)
            if let table {
                let listed = Set(rows.map(\.id))
                HStack {
                    Button("Show All") { table.hidden.subtract(listed) }.disabled(table.hidden.isDisjoint(with: listed))
                    Button("Hide All") { table.hidden.formUnion(listed) }.disabled(listed.isSubset(of: table.hidden))
                    Spacer()
                    if !table.hidden.isEmpty { Text("\(table.hidden.count) hidden").font(.callout).foregroundStyle(.secondary) }
                }
                .controlSize(.small)
                .help(search.isEmpty ? "Which columns the table has. Those hidden can still be plotted and used in filters" : "Of the columns found")
                .padding([.horizontal, .bottom], 8)
            }
            Table(of: Row.self) {
                TableColumn("Column") { row in
                    HStack(spacing: 4) {
                        if let table {
                            Toggle(row.name, isOn: Binding(get: { !table.hidden.contains(row.id) }, set: { if $0 { table.hidden.remove(row.id) } else { table.hidden.insert(row.id) } }))
                                .labelsHidden().toggleStyle(.checkbox).controlSize(.small)
                        }
                        Text(row.name).fontWeight(.medium).foregroundStyle(Color(.headerKeyword)).textSelection(.enabled).help(row.name)
                    }
                }.width(min: 60, ideal: 100)
                TableColumn("Type") { Text($0.type).foregroundStyle(.secondary) }.width(min: 40, ideal: 76)
                TableColumn("Unit") { Text($0.unit).help($0.unit) }.width(min: 30, ideal: 50)
                TableColumn("Description") { Text($0.comment).foregroundStyle(Color(.headerComment)).help($0.comment) }
            } rows: {
                ForEach(rows) { row in
                    TableRow(row).contextMenu {
                        if let table, let column = table.columns.first(where: { $0.index == row.id }), column.isNumber, !column.isList {
                            Button("Plot Histogram of \(row.name)") { table.plotHistogram(of: column) }
                        }
                    }
                }
            }
            .font(.callout.monospaced())
        }
    }
}

struct HeaderView: View {
    let hdu: FITSHDU?
    let open: () -> Void
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            SearchField(title: "Search the header", text: $search, open: open)
            HeaderTable(hdu: hdu, search: search)
        }
    }
}

extension FITSCard {
    /// Whether it has what is looked for, or nothing is.
    func contains(_ search: String) -> Bool { search.isEmpty || [key, value ?? "", comment].contains { $0.localizedCaseInsensitiveContains(search) } }
}

struct HeaderTable: View {
    let hdu: FITSHDU?
    let search: String

    private struct Row: Identifiable {
        let id: Int
        let card: FITSCard
    }

    private var rows: [Row] {
        (hdu?.header.cards ?? []).enumerated().map { Row(id: $0, card: $1) }.filter { $0.card.contains(search) }
    }

    var body: some View {
        Table(rows) {
            TableColumn("Keyword") { Text($0.card.key).fontWeight(.medium).foregroundStyle(Color($0.card.value == nil ? .secondaryLabelColor : .headerKeyword)).help($0.card.raw) }.width(min: 60, ideal: 80)
            TableColumn("Value") { row in
                // Commentary has no value, and is better seen in the wider column
                Text(row.card.value ?? row.card.comment).foregroundStyle(Color(row.card.value == nil ? .headerComment : .labelColor)).textSelection(.enabled).help(row.card.value ?? row.card.comment)
            }.width(min: 80, ideal: 150)
            TableColumn("Comment") { row in
                Text(row.card.value == nil ? "" : row.card.comment).foregroundStyle(Color(.headerComment)).help(row.card.comment)
            }
        }
        .font(.callout.monospaced())
    }
}

/// Choices with switches among them, all told by what is written on it.
private struct DisplayMenu<Content: View>: View {
    let title, symbol, value: String
    @ViewBuilder let content: Content

    var body: some View {
        // By itself it takes all the room there is
        ViewThatFits(in: .horizontal) {
            menu.fixedSize()
            menu
        }
    }

    private var menu: some View {
        Menu { content.pickerStyle(.inline).labelsHidden() } label: { Label(value, systemImage: symbol).labelStyle(.titleAndIcon) }
            .lineLimit(1)
            .accessibilityLabel(title).accessibilityValue(value)
    }
}
