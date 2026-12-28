import AppKit
import FITSKit
import SwiftUI

/// The raw value is for the names of the tables.
enum MadeKind: String {
    case objects, stars = "calibration", psf = "PSF stars"

    var title: String { self == .psf ? "PSF Stars" : rawValue.capitalized }
    /// In the list of files.
    var order: Int { self == .objects ? 0 : self == .psf ? 1 : 2 }
}

/// A table that was made, as it is among the files.
struct MadeFile {
    weak var file: OpenFile?
    let made: any MadeTable
}

/// What was found in an image, and can be a table of its own.
protocol MadeTable: Sendable {
    var kind: MadeKind { get }
    /// A new one each time, a file being for one thread.
    func table(name: String) throws -> FITSFile
}

/// With their magnitudes in the system of the catalogue.
struct CalibratedObjects: MadeTable {
    var kind: MadeKind { .objects }
    let objects: DetectedObjects
    let calibration: Calibration

    func table(name: String) throws -> FITSFile { try objects.table(name: name, calibration: calibration) }
}

extension DetectedObjects: MadeTable {
    var kind: MadeKind { .objects }
    func table(name: String) throws -> FITSFile { try table(name: name, calibration: nil) }
}
extension Calibration: MadeTable { var kind: MadeKind { .stars } }

struct FoundObjects {
    /// What they depend on.
    struct Source: Equatable {
        let plane: Int
        let corrections: Corrections
        let detection: Detection

        init(plane: Int, corrections: Corrections, detection: Detection) {
            (self.plane, self.detection) = (plane, detection)
            var plain = corrections
            // They are looked for before it
            plain.smoothing = .none
            self.corrections = plain
        }

        /// Whether it is the same image, whatever is looked for in it.
        func isSame(as other: Source) -> Bool { plane == other.plane && corrections == other.corrections }
    }
    let id = UUID()
    let objects: DetectedObjects
    let source: Source
    /// Whether more of them were looked for, without the light of the others.
    var isSearchedAgain = false
}

/// Finds objects in an image, to be marked over it.
struct ObjectsView: View {
    let viewer: ViewerModel
    @Bindable var model: ImageModel
    @AppStorage("showsObjects") private var isExpanded = false

    /// Those marked now, if they are of this image.
    private var marked: DetectedObjects? { viewer.catalogue.flatMap { $0.detectedIn === model.options ? $0.made as? DetectedObjects ?? ($0.made as? CalibratedObjects)?.objects : nil } }

    /// Or else those found last, as to calibrate the image, unless something has changed since then.
    private var found: DetectedObjects? { marked ?? model.options.found.flatMap { $0.source == model.source ? $0.objects : nil } }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                InspectorRow("Threshold") {
                    Picker("Threshold", selection: $model.detection.threshold) {
                        ForEach([1.5, 2, 3, 5, 10, 20, 50], id: \.self) { Text("\($0.formatted()) σ").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("Over the background, in the deviations of its noise around")
                    Text("in")
                    TextField("Pixels", value: Binding(get: { model.detection.area }, set: { model.detection.area = min(max($0, 1), 100_000) }), format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 40)
                    Text("px")
                }
                .help("How many adjacent pixels have to be over the threshold")
                InspectorRow("Aperture") {
                    TextField("Aperture", value: Binding(get: { model.detection.radius }, set: { model.detection.radius = min(max($0, 0.5), 1000) }), format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 56)
                    Picker("Unit", selection: $model.detection.isRadiusInWidths) {
                        Text("× FWHM").tag(true)
                        Text("px").tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .help("Radius of the circles to sum the pixels in. The FWHM is the median one of the objects")
                InspectorRow("Gain") {
                    TextField("Gain", value: Binding(get: { model.detection.gain ?? 0 }, set: { model.detection.gain = $0.isFinite ? max($0, 0) : 0 }), format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 72)
                    Text(model.detection.gain ?? 0 > 0 ? "e⁻ per unit" : "not known").foregroundStyle(.secondary)
                }
                .help("For the errors to have the noise of the light of the objects too, and not only of the background. From EGAIN or GAIN in the header, if they are there")
                HStack {
                    Button("Detect") { viewer.detectObjects() }.disabled(model.isDetecting || model.overview == nil)
                    if model.isDetecting { ProgressView().controlSize(.small) }
                    Spacer()
                    if !model.isDetecting, let found {
                        Button("Mark") { viewer.markObjects(found, of: model) }.disabled(marked != nil).help("Mark them over the image")
                        Button("Clear") { viewer.clearObjects(of: model) }.help("Remove the marks and the table of the objects")
                    }
                }
                if !model.isDetecting {
                    if let problem = model.detectionProblem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    } else if let found {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                            InspectorValue(title: "Found", value: "\(found.count)")
                            InspectorValue(title: "Median FWHM", value: model.text(length: found.width))
                            InspectorValue(title: "Aperture", value: model.text(length: found.radius)).help("Radius of the circles that the fluxes are measured in")
                        }
                        .inspectorValues()
                        PSFView(viewer: viewer, model: model)
                    }
                }
                // Also with other settings chosen, for the image not to stay like that
                if model.canHideStars {
                    Toggle("Subtract fitted objects", isOn: Binding(get: { model.options.hidesStars }, set: { model.hideStars($0) }))
                        .help("Subtract the light of the objects, as fitted by the PSF, from the image shown, to see how well it fits and what is left. Objects and magnitudes are still measured with it")
                }
            }
            .inspectorControls()
        } label: {
            Text("Objects").font(.headline)
        }
        .padding(8)
    }
}

extension ViewerModel {
    /// Finds objects in the image shown, and marks them.
    func detectObjects() {
        guard let image, !image.isDetecting else { return }
        Task { if let objects = await image.detect() { publish(made(of: objects, in: image), of: image, marks: true) } }
    }

    /// With their magnitudes, if these are known.
    func made(of objects: DetectedObjects, in image: ImageModel) -> any MadeTable {
        let calibration = image.options.calibration
        if let result = calibration.result, calibration.isValid(for: image) { return CalibratedObjects(objects: objects, calibration: result) }
        return objects
    }

    func markObjects(_ objects: DetectedObjects, of image: ImageModel) { mark(made(of: objects, in: image), of: image) }

    /// Marks the stars that the image is calibrated by, or everything found in it.
    func markCalibration(of image: ImageModel, allObjects: Bool = false) {
        let model = image.options.calibration
        guard let result = model.result else { return }
        if allObjects, let objects = model.objects { mark(CalibratedObjects(objects: objects, calibration: result), of: image) } else { mark(result, of: image) }
    }

    /// From the table that is there already, being always of the last ones, or from a new one.
    func mark(_ made: any MadeTable, of image: ImageModel) {
        if let known = image.options.tables[made.kind], let file = known.file, Document.of(file) != nil { return mark(known.made, in: file, of: image) }
        publish(made, of: image, marks: true)
    }

    /// Brings the tables of a calibration to what it is now.
    /// - Parameter isNew: Whether it was asked for, and not only changed by its options.
    func publishCalibration(of image: ImageModel, isNew: Bool) {
        let model = image.options.calibration
        guard let result = model.result else { return }
        func isThere(_ kind: MadeKind) -> Bool { isMarking(kind, of: image) || image.options.tables[kind]?.file.flatMap(Document.of) != nil }
        if isThere(.objects), let objects = model.objects { publish(CalibratedObjects(objects: objects, calibration: result), of: image, marks: !isNew && isMarking(.objects, of: image)) }
        // One closed by hand is not wanted
        if isNew || isThere(.stars) { publish(result, of: image, marks: isNew || isMarking(.stars, of: image)) }
    }

    func isMarking(_ kind: MadeKind, of image: ImageModel) -> Bool { catalogue?.detectedIn === image.options && catalogue?.made?.kind == kind }

    /// Puts a table of what was made of an image among the files, instead of the one before, without going to it.
    @discardableResult
    func publish(_ made: any MadeTable, of image: ImageModel, marks: Bool) -> OpenFile? {
        // The image may be closed by now
        guard let source = files.first(where: { $0.reader === image.reader }) else { return nil }
        let images = source.hdus.filter(\.isImage).count, name = (source.name as NSString).deletingPathExtension + (images > 1 ? " \(source.name(of: image.hdu))" : "") + " " + made.kind.rawValue
        let origin = TableOrigin(file: source, hdu: image.hdu.index, title: made.kind.title, order: made.kind.order)
        return replace(image.options.tables[made.kind]?.file, name: name, origin: origin, by: { try made.table(name: name) }) { file in
            image.options.tables[made.kind] = MadeFile(file: file, made: made)
            if marks { self.mark(made, in: file, of: image) }
        }
    }

    /// Puts a table that was made among the files, instead of the one before if it is still open, without going to it.
    @discardableResult
    func replace(_ before: OpenFile?, name: String, origin: TableOrigin, by make: () throws -> FITSFile, ready: (OpenFile) -> Void) -> OpenFile? {
        let old = before.flatMap(Document.of), window = old?.window ?? DocumentWindowController.all.first { $0.viewer === self }
        do {
            let table = try make(), isShown = old != nil && old?.viewer?.current === old?.file
            var result: OpenFile?
            withoutActuallyEscaping(ready) { ready in
                Document.show(table, name: name, origin: origin, in: window, staysBehind: true) { file in
                    result = file
                    ready(file)
                }
            }
            if isShown, let result { window?.viewer.select(result) }
            old?.leave()
            return result
        } catch {
            NSApp.presentError(error)
            return nil
        }
    }

    private func mark(_ made: any MadeTable, in file: OpenFile, of image: ImageModel) {
        let before = isMarking(made.kind, of: image) ? catalogue : nil
        // Another image may be shown by now. The model of this one may be another too, but not what is chosen for it
        guard before != nil || self.image == nil || self.image?.options === image.options, let hdu = file.hdus.last,
              let marks = CatalogueModel(name: made.kind.title, hdu: hdu, url: file.url, reader: file.reader, selection: file.rowSelection(of: hdu), image: image) else { return }
        (marks.made, marks.detectedIn) = (made, image.options)
        if let filter = before?.filter, !filter.isEmpty { marks.filter(filter) }
        if let shown = self.image, shown !== image { marks.show(on: shown) }
        catalogue = marks
    }

    // MARK: Clearing

    /// Forgets what was found, with its table and its marks.
    func clearObjects(of image: ImageModel) {
        image.options.found = nil
        image.updateStars()
        clear(.objects, of: image)
        clearPSF(of: image)
    }

    func clearCalibration(of image: ImageModel) {
        showCalibrationPlot(false, of: image)
        image.options.calibration.clear()
        clear(.stars, of: image)
        // Those of the objects stay, without the magnitudes
        let isMarked = isMarking(.objects, of: image), known = image.options.tables[.objects]
        if let made = known?.made as? CalibratedObjects, isMarked || known?.file.flatMap(Document.of) != nil { publish(made.objects, of: image, marks: isMarked) }
    }

    func clear(_ kind: MadeKind, of image: ImageModel) {
        if isMarking(kind, of: image) { catalogue = nil }
        let table = image.options.tables.removeValue(forKey: kind)
        table?.file.flatMap(Document.of)?.leave()
    }
}
