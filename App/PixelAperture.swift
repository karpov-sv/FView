import FITSKit
import SwiftUI

/// The pixels of a target pixel file that are chosen, and the light in them. Stays while its file is open.
@MainActor @Observable
final class PixelModel {
    let file: PixelFile
    private let reader: FileReader
    private(set) var frames: PixelFile.Frames?
    /// By rows, from the bottom.
    private(set) var mask: [Bool] = [] {
        didSet { if mask != oldValue { update() } }
    }
    /// Where the background is measured. Those in the aperture are left out.
    private(set) var sky: [Bool] = [] {
        didSet { if sky != oldValue, background != .none { update() } }
    }
    var background: PixelFile.Background {
        didSet { if background != oldValue { update() } }
    }
    /// Whether the tool chooses the pixels of the background, and not of the aperture.
    var choosesSky = false
    private(set) var curve: PixelFile.Curve?
    private(set) var problem: String?
    var showsPlot = true
    let zoom = PlotZoom()
    var hovered: PlotPoint?
    /// The table of the light curve, if it was made, and which one it is of.
    @ObservationIgnored weak var table: OpenFile?
    @ObservationIgnored var tabulated: UUID?
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var isReading = false
    /// Counts the changes, for the light curve to be of the last one.
    @ObservationIgnored private var changes = 0

    init(_ file: PixelFile, reader: FileReader) {
        (self.file, self.reader) = (file, reader)
        background = file.isBackgroundSubtracted ? .none : .gradient
    }

    var count: Int { mask.lazy.filter { $0 }.count }
    var skyCount: Int { zip(mask, sky).lazy.filter { !$0 && $1 }.count }

    /// Reads the times, and chooses the pixels.
    func prepare() async {
        if preparing == nil {
            preparing = Task {
                do {
                    let frames = try await reader.read { [file] in try $0.readFrames(file) }
                    self.frames = frames
                    sky = frames.sky
                    mask = frames.pipeline ?? frames.automatic
                } catch { problem = error.localizedDescription }
            }
        }
        await preparing?.value
    }

    func choose(_ pixel: Int, _ isIn: Bool) { mask[pixel] = isIn }
    func choose(_ new: [Bool]) { mask = new }
    func chooseSky(_ pixel: Int, _ isIn: Bool) { sky[pixel] = isIn }
    func chooseSky(_ new: [Bool]) { sky = new }

    /// One reading at a time, those passed by while drawing being skipped.
    private func update() {
        changes += 1
        guard !isReading, frames != nil else { return }
        isReading = true
        Task {
            var done = 0
            while done != changes, let frames {
                done = changes
                let mask = mask, sky = sky, background = background
                do {
                    curve = mask.contains(true) ? try await reader.read { [file] in try $0.readCurve(file, frames, pixels: mask, sky: sky, background: background) } : nil
                    problem = nil
                } catch { (curve, problem) = (nil, error.localizedDescription) }
            }
            isReading = false
        }
    }

    /// The frames that each series of the plot has.
    static func parts(_ curve: PixelFile.Curve) -> [[Int]] {
        let all = curve.times.indices.filter { curve.times[$0].isFinite && curve.flux[$0].isFinite }
        return [all.filter { !curve.isBad[$0] }, all.filter { curve.isBad[$0] }]
    }
}

/// Goes from one plane of a cube to another, by hand or one after another.
struct PlaneBar: View {
    let viewer: ViewerModel
    @Bindable var model: ImageModel
    @State private var isPlaying = false

    var body: some View {
        let frames = model.options.pixels?.frames, plane = model.plane
        HStack {
            Button { isPlaying.toggle() } label: { Image(systemName: isPlaying ? "pause.fill" : "play.fill").frame(width: 12) }
                .help(isPlaying ? "Stop" : "Show them one after another, with the same cuts").accessibilityLabel(isPlaying ? "Pause" : "Play")
            Slider(value: Binding(get: { Double(model.plane) }, set: { model.plane = Int($0.rounded()) }), in: 0...Double(model.planeCount - 1))
            if let frames, frames.times.indices.contains(plane) {
                let time = frames.times[plane]
                Text(verbatim: (time.isFinite ? viewer.showsDates ? frames.dates?.text(time) ?? String(format: "%.5f", time) : String(format: "%.5f", time) : "no time") + (frames.isBad[plane] ? ", flagged" : ""))
                    .foregroundStyle(frames.isBad[plane] ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            Stepper("\(frames == nil ? "Plane" : "Image") \(plane + 1) of \(model.planeCount)", value: $model.plane, in: 0...(model.planeCount - 1))
        }
        .monospacedDigit()
        .task(id: isPlaying) {
            guard isPlaying else { return }
            model.isPlaying = true
            defer { model.isPlaying = false }
            // All of them in a minute or so, however many there are
            let interval = 0.05, step = max(1, Int((Double(model.planeCount) * interval / 60).rounded()))
            if model.plane + step >= model.planeCount { model.plane = 0 }
            var next = ContinuousClock.now
            while model.plane + step < model.planeCount {
                next = max(next + .seconds(interval), .now)
                try? await Task.sleep(until: next, clock: .continuous)
                await model.wait()
                if Task.isCancelled { return }
                model.plane += step
            }
            isPlaying = false
        }
        .onDisappear { isPlaying = false }
    }
}

/// The light curve of the pixels chosen, with the image shown marked. A click goes to that of a point.
struct PixelCurvePane: View {
    let viewer: ViewerModel
    let image: ImageModel
    @Bindable var model: PixelModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: readout).font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Button("Open Light Curve") { viewer.showLightCurve(of: image) }.disabled(model.curve == nil)
                    .help("Go to it as to any other light curve, to look for periods or to plot it with others. It follows the pixels chosen here")
                Button { model.showsPlot = false } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Hide the plot").accessibilityLabel("Hide")
            }
            .controlSize(.small)
            .padding(.horizontal, 8)
            .frame(height: 26)
            if let curve = model.curve {
                let parts = PixelModel.parts(curve)
                PlotPane(data: data(curve, parts), zoom: model.zoom, showsGrid: viewer.showsPlotGrid, tool: viewer.plotTool == .pan ? .pan : .zoom, onClick: { image.plane = parts[$0.series][$0.index] }, onHover: { model.hovered = $0 })
            } else {
                Text(model.problem ?? (model.frames == nil ? "Reading…" : "Choose pixels with the tool for them")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func data(_ curve: PixelFile.Curve, _ parts: [[Int]]) -> PlotData {
        var data = PlotData(series: zip(parts, [false, true]).map { rows, isFlagged in
            .init(x: rows.map { curve.times[$0] }, y: rows.map { curve.flux[$0] }, style: .points, isFlagged: isFlagged)
        }, xLabel: model.frames?.timeLabel ?? "TIME", yLabel: "FLUX" + (image.unit.map { ", \($0)" } ?? ""))
        let time = curve.times[image.plane]
        if time.isFinite { data.markers = [.init(x: time, label: "")] }
        return data.with(viewer.showsDates ? model.frames?.dates : nil)
    }

    private var readout: String {
        guard let curve = model.curve, let hovered = model.hovered else { return "" }
        let parts = PixelModel.parts(curve)
        guard parts.indices.contains(hovered.series), parts[hovered.series].indices.contains(hovered.index) else { return "" }
        let i = parts[hovered.series][hovered.index], time = curve.times[i]
        return "Image \(i + 1)   " + ((viewer.showsDates ? model.frames?.dates?.text(time) : nil) ?? String(format: "%.5f", time)) + String(format: "   %.6g", curve.flux[i]) + (curve.errors.map { String(format: " ± %.2g", $0[i]) } ?? "") + (curve.isBad[i] ? "   flagged" : "")
    }
}

/// In the inspector: which pixels the light curve is of.
struct PixelView: View {
    let viewer: ViewerModel
    let image: ImageModel
    @Bindable var model: PixelModel
    @AppStorage("showsPixels") private var isExpanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                InspectorRow("Aperture") {
                    Menu("\(model.count) pixel\(model.count == 1 ? "" : "s")") {
                        if let frames = model.frames {
                            Button("Automatic") { model.choose(frames.automatic) }
                            if let pipeline = frames.pipeline { Button("From the File") { model.choose(pipeline) } }
                            Divider()
                            Button("Clear") { model.choose([Bool](repeating: false, count: model.mask.count)) }
                        }
                    }
                    .fixedSize()
                    .disabled(model.frames == nil)
                    tool(choosesSky: false)
                }
                .help("The pixels that are summed. Automatic ones are around the star, down to 5 % of its peak, without its neighbours. Those from the file are of the pipeline. The cross is where the star is by its coordinates")
                InspectorRow("Background") {
                    Picker("Background", selection: $model.background) { ForEach(PixelFile.Background.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
                }
                .help("What is taken off each image: the same level everywhere, or a plane, for light that is scattered unevenly. " + (model.file.isBackgroundSubtracted ? "The pipeline has done that already here" : "In this file it was not done yet"))
                if model.background != .none {
                    InspectorRow("Measured in") {
                        Menu("\(model.skyCount) pixel\(model.skyCount == 1 ? "" : "s")") {
                            if let frames = model.frames { Button("Automatic") { model.chooseSky(frames.sky) } }
                            Divider()
                            Button("Clear") { model.chooseSky([Bool](repeating: false, count: model.sky.count)) }
                        }
                        .fixedSize()
                        .disabled(model.frames == nil)
                        tool(choosesSky: true)
                    }
                    .help("The pixels that the background is measured in. Automatic ones are the fainter half. They are seen in the image while they are chosen")
                }
                InspectorRow {
                    Toggle("Plot", isOn: Binding { model.showsPlot } set: { model.showsPlot = $0; if $0 { viewer.frontPlot = .pixels } })
                    Button("Open Light Curve") { viewer.showLightCurve(of: image) }.disabled(model.curve == nil)
                } title: { Text("") }
                if let problem = model.problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            }
            .inspectorControls()
        } label: { Text("Light Curve").font(.headline) }
        .padding(8)
        .onChange(of: model.curve?.id, initial: true) { viewer.updateLightCurve(of: image) }
        .onChange(of: model.background) { if model.background == .none { model.choosesSky = false } }
    }

    private func tool(choosesSky: Bool) -> some View {
        Toggle(isOn: Binding { viewer.tool == .pixels && model.choosesSky == choosesSky } set: {
            model.choosesSky = $0 && choosesSky
            viewer.tool = $0 ? .pixels : .pan
        }) { Image(systemName: ImageTool.pixels.symbol) }
            .toggleStyle(.button).help("Click pixels of the image to add or remove them, or drag over several").accessibilityLabel(choosesSky ? "Background Pixels" : ImageTool.pixels.title)
    }
}

extension ViewerModel {
    /// Goes to the table of it, made if there is none.
    func showLightCurve(of image: ImageModel) {
        guard let model = image.options.pixels, let file = makeLightCurve(of: image, model) else { return }
        select(file)
    }

    /// Keeps the table the same as what is chosen, if it is open.
    func updateLightCurve(of image: ImageModel) {
        guard let model = image.options.pixels, model.table.flatMap(Document.of) != nil else { return }
        makeLightCurve(of: image, model)
    }

    @discardableResult
    private func makeLightCurve(of image: ImageModel, _ model: PixelModel) -> OpenFile? {
        guard let curve = model.curve, let source = files.first(where: { $0.reader === image.reader }) else { return nil }
        if let known = model.table, Document.of(known) != nil, model.tabulated == curve.id { return known }
        let title = "Light Curve", name = (source.name as NSString).deletingPathExtension + " light curve"
        return replace(model.table, name: name, origin: TableOrigin(file: source, hdu: image.hdu.index, title: title), by: { try curve.table(name: name) }) { (model.table, model.tabulated) = ($0, curve.id) }
    }
}
