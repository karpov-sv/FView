import AppKit
import FITSKit
import SwiftUI

/// What was found in an image, and can be a table of its own.
protocol MadeTable: Sendable {
    /// A new one each time, a file being for one thread.
    func table(name: String) throws -> FITSFile
}

/// With their magnitudes in the system of the catalogue.
struct CalibratedObjects: MadeTable {
    let objects: DetectedObjects
    let calibration: Calibration

    func table(name: String) throws -> FITSFile { try objects.table(name: name, calibration: calibration) }
}

extension DetectedObjects: MadeTable { func table(name: String) throws -> FITSFile { try table(name: name, calibration: nil) } }
extension Calibration: MadeTable {}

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
    }
    let objects: DetectedObjects
    let source: Source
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
                HStack {
                    Picker("Threshold", selection: $model.detection.threshold) {
                        ForEach([1.5, 2, 3, 5, 10, 20, 50], id: \.self) { Text("\($0.formatted()) σ").tag($0) }
                    }
                    .fixedSize()
                    .help("Over the background, in the deviations of its noise around")
                    Text("in")
                    TextField("Pixels", value: Binding(get: { model.detection.area }, set: { model.detection.area = min(max($0, 1), 100_000) }), format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 44)
                    Text("pixels")
                }
                .help("How many adjacent pixels have to be over the threshold")
                HStack {
                    Text("Aperture")
                    TextField("Aperture", value: Binding(get: { model.detection.radius }, set: { model.detection.radius = min(max($0, 0.5), 1000) }), format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 44)
                    Picker("Unit", selection: $model.detection.isRadiusInWidths) {
                        Text("× FWHM").tag(true)
                        Text("pixels").tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .help("Radius of the circles to sum the pixels in. The FWHM is the median one of the objects")
                HStack {
                    Text("Gain")
                    TextField("Gain", value: Binding(get: { model.detection.gain ?? 0 }, set: { model.detection.gain = $0.isFinite ? max($0, 0) : 0 }), format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 56)
                    Text(model.detection.gain ?? 0 > 0 ? "e⁻ per unit" : "not known").foregroundStyle(.secondary)
                }
                .help("For the errors to have the noise of the light of the objects too, and not only of the background. From EGAIN or GAIN in the header, if they are there")
                HStack {
                    Button("Detect") { viewer.detectObjects() }.disabled(model.isDetecting || model.overview == nil)
                    if model.isDetecting { ProgressView().controlSize(.small) } else if let problem = model.detectionProblem {
                        Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    } else if let found {
                        Text(verbatim: "\(found.count) found").foregroundStyle(.secondary)
                        Spacer()
                        if marked != nil {
                            Button("Show Table") { viewer.showCatalogueTable() }
                        } else {
                            Button("Mark") { viewer.markObjects(found, of: model) }.help("Mark them over the image")
                        }
                    }
                }
                if !model.isDetecting, model.detectionProblem == nil, let found {
                    Text("Median FWHM \(model.text(length: found.width))\nAperture radius \(model.text(length: found.radius))").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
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
        Task { if let objects = await image.detect() { markObjects(objects, of: image) } }
    }

    /// With their magnitudes, if these are known.
    func markObjects(_ objects: DetectedObjects, of image: ImageModel) {
        let calibration = image.options.calibration
        if let result = calibration.result, calibration.isValid(for: image) {
            mark(CalibratedObjects(objects: objects, calibration: result), "Objects", as: nameOfObjects, on: image)
        } else {
            mark(objects, "Objects", as: nameOfObjects, on: image)
        }
    }

    private var nameOfObjects: String { "\((current.name as NSString).deletingPathExtension) objects" }

    /// Marks the stars that the image is calibrated by, or everything found in it.
    func markCalibration(of image: ImageModel, allObjects: Bool = false) {
        let model = image.options.calibration
        guard let result = model.result else { return }
        if allObjects, let objects = model.objects {
            mark(CalibratedObjects(objects: objects, calibration: result), "Objects", as: nameOfObjects, on: image)
        } else {
            mark(result, "Calibration", as: "\((current.name as NSString).deletingPathExtension) calibration", on: image)
        }
    }

    /// Marks what was made from an image, if it is still shown.
    func mark(_ made: any MadeTable, _ title: String, as name: String, on image: ImageModel) {
        do {
            let file = try made.table(name: name)
            guard self.image === image, let hdu = file.hdus.last,
                  let marks = CatalogueModel(name: title, hdu: hdu, url: file.url, reader: FileReader(file), selection: RowSelection(), image: image) else { return }
            (marks.made, marks.detectedIn) = (made, image.options)
            catalogue = marks
        } catch {
            NSApp.presentError(error)
        }
    }

    /// Adds the table of what is marked to the files of the window, and takes the marks from it.
    func showTable(of made: any MadeTable, _ marked: CatalogueModel) {
        do {
            let file = try made.table(name: marked.url.lastPathComponent)
            Document.show(file, name: marked.url.lastPathComponent, in: DocumentWindowController.all.first { $0.viewer === self }) { [weak self] file in
                guard let self, let image, let hdu = file.hdus.last else { return }
                let selection = file.rowSelection(of: hdu)
                selection.rows = marked.selection.rows
                guard let marks = CatalogueModel(name: marked.name, hdu: hdu, url: file.url, reader: file.reader, selection: selection, image: image) else { return }
                (marks.made, marks.detectedIn) = (made, marked.detectedIn)
                if !marked.filter.isEmpty { marks.filter(marked.filter) }
                catalogue = marks
            }
        } catch {
            NSApp.presentError(error)
        }
    }
}
