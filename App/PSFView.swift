import FITSKit
import SwiftUI

extension PSF: MadeTable { var kind: MadeKind { .psf } }

/// The PSF of an image, and what it was found in.
struct FoundPSF {
    let psf: PSF
    let source: FoundObjects.Source
    /// By rows from the bottom, those in the middle of the image and near its edges, or a single one if it is the same everywhere.
    let shapes: [PSF.Shape]

    init(psf: PSF, source: FoundObjects.Source, width: Int, height: Int) {
        (self.psf, self.source) = (psf, source)
        let places = psf.degree == 0 ? [0.5] : [0.1, 0.5, 0.9]
        shapes = places.flatMap { y in places.map { x in psf.shape(x: x * Double(width) + 0.5, y: y * Double(height) + 0.5) } }
    }

    var middle: PSF.Shape { shapes[shapes.count / 2] }
}

/// The part of the objects in the inspector with the PSF.
struct PSFView: View {
    let viewer: ViewerModel
    @Bindable var model: ImageModel

    private static let degrees = ["Constant", "Linear", "Quadratic", "Cubic"]

    private var found: FoundPSF? { model.options.psf.flatMap { $0.source == model.source ? $0 : nil } }

    var body: some View {
        InspectorRow("PSF") {
            Picker("PSF", selection: Binding(get: { model.psfOptions.degree }, set: { degree in
                model.psfOptions.degree = degree
                if found != nil { viewer.findPSF() }
            })) {
                Text("Automatic").tag(Int?.none)
                Divider()
                ForEach(Self.degrees.indices, id: \.self) { Text(Self.degrees[$0]).tag(Int?.some($0)) }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.isFindingPSF)
        }
        .help("How the shape of the stars changes over the image. It is simpler than chosen if there are not enough stars")
        HStack {
            Button("Find PSF") { viewer.findPSF() }.disabled(model.isFindingPSF || model.isDetecting).help("Find what a star looks like in each place of the image, by the brighter ones that are not saturated. The objects are then measured by it too, those that overlap being fitted together")
            if model.isFindingPSF { ProgressView().controlSize(.small) }
            Spacer()
            if model.isFindingPSF {
                Button("Cancel") { model.cancelPSF() }
            } else if let found {
                Button("Mark") { viewer.markPSF(found.psf, of: model) }.disabled(viewer.isMarking(found.psf)).help("Mark the stars that it was found by over the image")
                Button("Clear") { viewer.clearPSF(of: model) }.help("Forget the PSF with the fluxes by it, and remove the marks and the table of its stars")
            }
        }
        if let problem = model.psfProblem, !model.isFindingPSF {
            Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if let found {
            result(found).opacity(model.isFindingPSF ? 0.5 : 1)
            Button("Detect Again") { viewer.detectObjectsAgain() }.disabled(model.isFindingPSF || model.isDetecting)
                .help("Look for objects in what is left without those found already, as stars too close to brighter ones, and fit them all together. It may be repeated")
            if let objects = model.options.found, objects.isSearchedAgain, objects.source == model.source {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                    InspectorValue(title: "Added", value: objects.objects.addedCount == 0 ? "None" : "\(objects.objects.addedCount)").help("Objects found only without the light of the others")
                }
                .inspectorValues()
            }
        }
    }

    @ViewBuilder
    private func result(_ found: FoundPSF) -> some View {
        let psf = found.psf, middle = found.middle
        HStack(alignment: .top, spacing: 8) {
            PSFPictures(shapes: found.shapes).frame(width: PSFPictures.width, height: PSFPictures.width)
                .help(found.shapes.count > 1 ? "The PSF in the middle of the image and near its edges, in the pixels of the image" : "The PSF in the pixels of the image, the same all over it")
            PSFProfiles(shapes: found.shapes).frame(maxWidth: .infinity).frame(height: 108)
                .help("Mean light at each distance from the middle of a star, in the middle of the image and, dimmed, near its edges")
        }
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
            InspectorValue(title: "FWHM", value: model.text(length: middle.fwhm) + range(found.shapes.map(\.fwhm), " px")).help("In the middle of the image, and the least and the largest one in the places shown")
            InspectorValue(title: "Elongation", value: String(format: "%.2f", middle.elongation) + range(found.shapes.map(\.elongation), "")).help("Ratio of the axes at the half of the peak")
            InspectorValue(title: "Spatial variation", value: Self.degrees[min(psf.degree, Self.degrees.count - 1)]).help("How it changes over the image")
            InspectorValue(title: "Stars", value: "\(psf.usedCount) of \(psf.stars.count)").help("Those that it was found by. The others were clipped, being different from them")
        }
        .inspectorValues()
    }

    private func range(_ values: [Double], _ unit: String) -> String {
        let known = values.filter(\.isFinite)
        guard known.count > 1, let least = known.min(), let most = known.max() else { return "" }
        return String(format: "\n%.2f – %.2f", least, most) + unit
    }
}

/// Where each one is in the image.
private struct PSFPictures: View {
    let shapes: [PSF.Shape]
    static let width = 108.0

    var body: some View {
        let side = shapes.count > 1 ? 3 : 1, reach = 2.5 * (shapes.map(\.fwhm).filter(\.isFinite).max() ?? 4)
        Grid(horizontalSpacing: 1, verticalSpacing: 1) {
            ForEach((0..<side).reversed(), id: \.self) { row in
                GridRow { ForEach(0..<side, id: \.self) { column in
                    if let image = Self.image(shapes[row * side + column], reach: reach) { 
                        // Its pixels are to be seen, unless there are more of them than those of the screen
                        Image(decorative: image, scale: 1).resizable().interpolation(Double(image.width * side) <= Self.width ? .none : .medium)
                    } else { Color.black }
                } }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    /// With the wings seen too.
    /// - Parameter reach: From the middle to the edge, in pixels, the same for all.
    static func image(_ shape: PSF.Shape, reach: Double) -> CGImage? {
        let (side, values) = shape.picture, middle = (side - 1) / 2, half = min(Int(reach.rounded(.up)), middle), size = 2 * half + 1
        guard half > 0, values.count == side * side else { return nil }
        let highest: Double = asinh(30)
        let bytes = (0..<size * size).map { (i: Int) -> UInt8 in
            // The first row is that of the top
            let row = middle + half - i / size, column = middle - half + i % size, value = values[row * side + column]
            let level: Double = asinh(30 * value) / highest
            return UInt8(min(max(level, 0), 1) * 255)
        }
        guard let data = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                       provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

private struct PSFProfiles: View {
    let shapes: [PSF.Shape]

    var body: some View { Canvas { context, size in draw(in: &context, size) } }

    private func draw(in context: inout GraphicsContext, _ size: CGSize) {
        let widest = shapes.map(\.fwhm).filter(\.isFinite).max() ?? 4, reach = 2.5 * widest, bottom = Double(size.height) - 14, width = Double(size.width)
        func point(_ radius: Double, _ value: Double) -> CGPoint {
            let height = 0.95 * min(max(value, 0), 1)
            return CGPoint(x: radius / reach * width, y: bottom * (1 - height))
        }
        func line(_ points: [CGPoint]) -> Path { Path { $0.addLines(points) } }
        context.stroke(line([point(0, 0), point(reach, 0)]), with: .color(.secondary), lineWidth: 0.5)
        context.stroke(line([point(0, 0.5), point(reach, 0.5)]), with: .color(.secondary.opacity(0.6)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))

        let steps: [Double] = [0.5, 1, 2, 5, 10, 20, 50], step = steps.first { reach / $0 < 6 } ?? 100
        for radius in stride(from: 0, to: reach, by: step) {
            let isLast = radius + step >= reach, anchor: UnitPoint = radius == 0 ? .bottomLeading : isLast ? .bottomTrailing : .bottom
            let text = Text(verbatim: radius.formatted() + (isLast ? " px" : "")).font(.system(size: 9)).foregroundStyle(.secondary)
            context.draw(text, at: CGPoint(x: point(radius, 0).x, y: size.height), anchor: anchor)
        }
        let middle = shapes.count / 2
        for i in shapes.indices.filter({ $0 != middle }) + [middle] {
            let points = shapes[i].profile.filter { $0.radius <= reach }.map { point($0.radius, $0.value) }
            let colour: Color = i == middle ? .accentColor : .secondary.opacity(0.5)
            context.stroke(line(points), with: .color(colour), lineWidth: i == middle ? 1.5 : 0.75)
        }
    }
}

extension ViewerModel {
    /// Finds the PSF of the image shown.
    func findPSF() {
        guard let image, !image.isFindingPSF else { return }
        Task {
            guard let psf = await image.findPSF() else { return }
            publishPSF(psf, of: image)
            publishMeasured(in: image)
        }
    }

    /// Finds more objects in what is left of the image shown without those known.
    func detectObjectsAgain() {
        guard let image, !image.isFindingPSF else { return }
        Task { if await image.detectAgain() { publishMeasured(in: image) } }
    }

    /// Those marked already are to be of the new one.
    func publishPSF(_ psf: PSF, of image: ImageModel) {
        if image.options.tables[.psf]?.file.flatMap(Document.of) != nil { publish(psf, of: image, marks: isMarking(.psf, of: image)) }
    }

    /// Brings the objects in their table and in the calibration to what they are now, being the same ones but with other fluxes by the PSF, or without them.
    private func publishMeasured(in image: ImageModel) {
        guard let found = image.options.found else { return }
        image.updateStars()
        // It makes the table once it is done
        if !image.options.calibration.replace(found, psf: image.options.psf?.psf.id) { publishObjects(of: image) }
    }

    func publishObjects(of image: ImageModel) {
        let isMarked = isMarking(.objects, of: image)
        guard let found = image.options.found, isMarked || image.options.tables[.objects]?.file.flatMap(Document.of) != nil else { return }
        publish(made(of: found.objects, in: image), of: image, marks: isMarked)
    }

    func markPSF(_ psf: PSF, of image: ImageModel) { mark(psf, of: image) }

    func isMarking(_ psf: PSF) -> Bool { (catalogue?.made as? PSF)?.id == psf.id }

    func clearPSF(of image: ImageModel) {
        image.options.psf = nil
        clear(.psf, of: image)
        guard let found = image.options.found, found.objects.hasPSF else { return }
        image.options.found = FoundObjects(objects: found.objects.withoutPSF, source: found.source)
        publishMeasured(in: image)
    }
}
