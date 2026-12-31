import AppKit
import FITSKit
import Observation
import SwiftUI

/// A position marked by hand over the images.
struct PositionMark: Identifiable {
    enum Place {
        /// In ICRS, in degrees. It is in all the images with coordinates.
        case sky(ra: Double, dec: Double)
        /// From the corner of the first pixel.
        case pixels(CGPoint)
    }

    let id = UUID()
    var label: String
    var place: Place
    /// The image that the pixels are of.
    weak var image: HDUOptions?

    var text: String {
        switch place {
        case .sky(let ra, let dec): return SkyRegion(ra: ra, dec: dec, radius: 0).positionText
        case .pixels(let point): return String(format: "x %.2f, y %.2f", point.x + 0.5, point.y + 0.5)
        }
    }

    /// To be changed by hand.
    var written: String {
        if case .pixels(let point) = place { return String(format: "%.2f, %.2f", point.x + 0.5, point.y + 0.5) }
        return text
    }

    /// Where it is in an image. Nil if it is not there.
    @MainActor func point(in model: ImageModel) -> CGPoint? {
        switch place {
        case .sky(let ra, let dec): return model.sky?.pixel(ra: ra, dec: dec, width: model.width, height: model.height).map { CGPoint(x: $0.x - 0.5, y: $0.y - 0.5) }
        case .pixels(let point): return image === model.options ? point : nil
        }
    }
}

/// The positions marked in a window. They stay when going from one image to another.
@MainActor @Observable
final class PositionMarks {
    private(set) var all: [PositionMark] = []
    /// Whether the panel for them is there.
    var isShown = false
    /// What is written in it.
    var text = ""
    var label = ""
    var isInPixels = false
    private(set) var status = ""
    private(set) var problem: String?
    private(set) var isLooking = false
    /// The one being changed, instead of making another.
    private(set) var edited: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Shows the panel, for a new mark or to change one of those there.
    func ask(for mark: PositionMark? = nil) {
        cancel()
        if mark != nil || edited != nil { (text, label) = (mark?.written ?? "", mark?.label ?? "") }
        (edited, problem) = (mark?.id, nil)
        if case .pixels = mark?.place { isInPixels = true } else if mark != nil { isInPixels = false }
        isShown = true
    }

    /// Marks what is written, after looking for it if it is a name.
    func apply(in viewer: ViewerModel) {
        guard let image = viewer.image, !isLooking else { return }
        let text = text.trimmingCharacters(in: .whitespaces)
        (status, problem) = ("", nil)
        // It is written with fewer digits than it has
        if let mark = all.first(where: { $0.id == edited }), mark.written == text { return finish(mark.place, name: nil, of: mark.image, in: viewer) }
        if isInPixels || image.sky == nil {
            let numbers = text.split { $0 == "," || $0.isWhitespace }.map { Double($0) }
            guard numbers.count == 2, let x = numbers[0], let y = numbers[1], x >= 0.5, y >= 0.5, x <= Double(image.width) + 0.5, y <= Double(image.height) + 0.5 else {
                problem = "Give two numbers, x and y, within \(image.width) × \(image.height) pixels, the first one being 1"
                return
            }
            return finish(.pixels(CGPoint(x: x - 0.5, y: y - 0.5)), name: nil, of: image.options, in: viewer)
        }
        if let at = SkyRegion.position(text) { return finish(.sky(ra: at.ra, dec: at.dec), name: nil, of: nil, in: viewer) }
        guard NameService.isName(text) else {
            problem = "Give the position as 10:00:36.5 +02:12:00, in degrees, or by the name of an object"
            return
        }
        isLooking = true
        task = Task { [weak viewer] in
            defer { (isLooking, status) = (false, "") }
            do {
                let object = try await OnlineData.lookUp(text) { self.status = $0 }.object
                try Task.checkCancellation()
                if let viewer { finish(.sky(ra: object.ra, dec: object.dec), name: text, of: nil, in: viewer) }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    func cancel() { task?.cancel() }

    /// Makes the new mark, or changes the one that is edited.
    private func finish(_ place: PositionMark.Place, name: String?, of image: HDUOptions?, in viewer: ViewerModel) {
        let given = label.trimmingCharacters(in: .whitespaces)
        var mark = PositionMark(label: "", place: place, image: image)
        let i = all.firstIndex { $0.id == edited }
        if let i {
            mark = all[i]
            (mark.place, mark.image) = (place, image)
        }
        mark.label = given.isEmpty ? name ?? number(except: mark.id) : given
        if let i { all[i] = mark } else { all.append(mark) }
        (text, label, edited) = ("", "", nil)
        go(to: mark, in: viewer)
    }

    /// The first one that no other mark has.
    private func number(except id: UUID? = nil) -> String { (1...).lazy.map { "\($0)" }.first { n in !self.all.contains { $0.label == n && $0.id != id } }! }

    /// Marks a point of an image: on the sky if it is known where that is.
    func add(_ point: CGPoint, of image: ImageModel) {
        let at = image.sky?.equatorialPosition(x: point.x + 0.5, y: point.y + 0.5)
        all.append(PositionMark(label: number(), place: at.map { .sky(ra: $0.ra, dec: $0.dec) } ?? .pixels(point), image: image.options))
    }

    /// To another point of an image that it is in, as it is dragged.
    func move(_ id: UUID, to point: CGPoint, of image: ImageModel) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        if edited == id { stopEditing() }
        if case .pixels = all[i].place { all[i].place = .pixels(point) } else if let at = image.sky?.equatorialPosition(x: point.x + 0.5, y: point.y + 0.5) {
            all[i].place = .sky(ra: at.ra, dec: at.dec)
        }
    }

    /// Brings it in sight, if it is in the image shown.
    func go(to mark: PositionMark, in viewer: ViewerModel) {
        guard let image = viewer.image else { return }
        guard let point = mark.point(in: image) else {
            problem = "\(mark.label) is not in this image"
            return
        }
        problem = nil
        viewer.canvas?.reveal(point)
    }

    func remove(_ id: UUID) {
        if edited == id { stopEditing() }
        all.removeAll { $0.id == id }
    }

    func removeAll() {
        stopEditing()
        all = []
    }

    func stopEditing() {
        cancel()
        if edited != nil { (text, label) = ("", "") }
        (edited, problem) = (nil, nil)
    }
}

/// Where to give the positions, and the list of them.
struct PositionsView: View {
    let viewer: ViewerModel
    @Bindable var model: PositionMarks

    var body: some View {
        let hasSky = viewer.image?.sky != nil, isInPixels = model.isInPixels || !hasSky
        VStack(alignment: .leading, spacing: 8) {
            Picker("Position", selection: Binding(get: { isInPixels }, set: { model.isInPixels = $0 })) {
                Text("Sky").tag(false)
                Text("Pixels").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().disabled(!hasSky)
            .help(hasSky ? "" : "The image has no coordinates on the sky")
            HStack {
                TextField(isInPixels ? "x, y" : "RA and Dec, or a name", text: $model.text)
                    .onSubmit { model.apply(in: viewer) }
                    .help(isInPixels ? "Pixels of the image, counted from 1 as in the status bar" : "In ICRS: 10:00:36.5 +02:12:00, 10h00m36.5s +02d12m00s, or in degrees. Names are looked for in Sesame, MAST and NED")
                Button(model.edited == nil ? "Mark" : "Change") { model.apply(in: viewer) }.disabled(model.isLooking || model.text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            HStack {
                TextField("Label (optional)", text: $model.label).onSubmit { model.apply(in: viewer) }
                if model.edited != nil { Button("Cancel") { model.stopEditing() } }
            }
            if model.isLooking {
                HStack {
                    ProgressView().controlSize(.mini)
                    Text(model.status).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("Stop") { model.cancel() }
                }
            } else if let problem = model.problem {
                Text(problem).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !model.all.isEmpty {
                Divider()
                ScrollView {
                    VStack(spacing: 6) { ForEach(model.all) { row($0) } }
                }
                .frame(height: min(CGFloat(model.all.count) * 34, 240))
                Button("Remove All") { model.removeAll() }
            }
        }
        .controlSize(.small)
        .textFieldStyle(.roundedBorder)
        .padding(12)
        .frame(width: 280)
        .onDisappear { model.cancel() }
    }

    private func row(_ mark: PositionMark) -> some View {
        let isHere = viewer.image.map { mark.point(in: $0) != nil } ?? false
        return HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(mark.label).fontWeight(.medium).lineLimit(1).help(mark.label)
                Text(mark.text).font(.caption.monospacedDigit()).textSelection(.enabled).foregroundStyle(.secondary)
            }
            Spacer()
            Button { model.go(to: mark, in: viewer) } label: { Image(systemName: "scope") }
                .disabled(!isHere).help(isHere ? "Show it" : "It is not in this image").accessibilityLabel("Show \(mark.label)")
            Button { model.ask(for: mark) } label: { Image(systemName: "pencil") }
                .help("Change its position or label").accessibilityLabel("Edit \(mark.label)")
            Button { model.remove(mark.id) } label: { Image(systemName: "xmark") }
                .help("Remove the mark").accessibilityLabel("Remove \(mark.label)")
        }
        .buttonStyle(.borderless)
        .opacity(isHere ? 1 : 0.6)
        .background(model.edited == mark.id ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 4))
    }
}

/// Crosses over an image, open in the middle for what is there to be seen, with their labels.
final class PositionOverlay: NSView {
    private var marks: [(at: CGPoint, label: String)] = []
    private static let colour = NSColor(srgbRed: 1, green: 0.5, blue: 0.95, alpha: 1)

    func update(_ marks: [(at: CGPoint, label: String)]) {
        guard !(marks.isEmpty && self.marks.isEmpty) else { return }
        self.marks = marks
        needsDisplay = true
    }

    /// The image under it takes all the clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        if let context = NSGraphicsContext.current?.cgContext { draw(in: context) }
    }

    /// The context is to be the current one, for the text.
    func draw(in context: CGContext) {
        context.saveGState()
        // To be seen over anything
        context.setShadow(offset: .zero, blur: 2, color: .black)
        context.setStrokeColor(Self.colour.cgColor)
        context.setLineWidth(1.5)
        for (at, label) in marks where bounds.insetBy(dx: -200, dy: -20).contains(at) {
            for (dx, dy) in [(1.0, 0.0), (-1, 0), (0, 1), (0, -1)] {
                context.strokeLineSegments(between: [CGPoint(x: at.x + 5 * dx, y: at.y + 5 * dy), CGPoint(x: at.x + 14 * dx, y: at.y + 14 * dy)])
            }
            NSAttributedString(string: label, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: Self.colour]).draw(at: CGPoint(x: at.x + 7, y: at.y + 5))
        }
        context.restoreGState()
    }
}
