import CoreGraphics
import FITSKit
import Foundation
import Observation

/// How the values of an image become colours.
struct DisplaySettings: Equatable {
    /// Nil when the cuts are set by hand.
    var interval: DisplayInterval? = .zscale
    /// Whether the cuts are for the part of the image that is in sight, and follow it.
    var isLocal = false
    var stretch = DisplayStretch.linear
    var colormap = Colormap.grey
    var isInverted = false
}

struct Histogram {
    let range: ClosedRange<Double>
    /// Logarithms of the counts, up to 1.
    let bars: [Double]

    /// Over most of the values, but not so far that the cuts become too narrow to drag.
    init(_ pixels: [Float], including cuts: (low: Double, high: Double)) {
        let step = max(1, pixels.count / 500_000) | 1
        let sample = stride(from: 0, to: pixels.count, by: step).map { pixels[$0] }.filter(\.isFinite).sorted()
        var low = cuts.low, high = cuts.high
        if !sample.isEmpty {
            let reach = 2 * (cuts.high - cuts.low)
            low = min(low, max(Double(sample[sample.count / 1000]), low - reach))
            high = max(high, min(Double(sample[sample.count - 1 - sample.count / 1000]), high + reach))
        }
        let margin = (high - low) * 0.05
        range = (low - margin)...(high + margin)
        var counts = [Double](repeating: 0, count: 120)
        let scale = 120 / (range.upperBound - range.lowerBound)
        for value in sample {
            let position = (Double(value) - range.lowerBound) * scale
            if position >= 0, position < 120 { counts[Int(position)] += 1 }
        }
        let top = log(1 + (counts.max() ?? 0))
        bars = counts.map { top > 0 ? log(1 + $0) / top : 0 }
    }
}

/// An image HDU: the plane shown, and how.
@MainActor @Observable
final class ImageModel {
    /// Side of the reduced image that is always in memory.
    private nonisolated static let overviewSize = 2048

    let id = UUID()
    let hdu: FITSHDU
    let width, height, planeCount: Int
    let sky: SkyCoordinates?
    /// The pixels as they are, and with the north up if there is one.
    let plain: ImageLayout, northUp: ImageLayout?
    /// Of a two-dimensional spectrum.
    let spectral: (axis: SpectralAxis, isHorizontal: Bool, slit: SpectralAxis?)?
    private let bitpix: Int
    let reader: FileReader
    let options: HDUOptions

    var display: DisplaySettings {
        didSet {
            options.display = display
            if let interval = display.interval, interval != oldValue.interval || display.isLocal != oldValue.isLocal { applyCuts(interval) }
        }
    }
    private(set) var cuts: (low: Double, high: Double) = (0, 1) {
        didSet { options.cuts = cuts }
    }
    /// Of the pixels, before all that is shown or measured.
    var corrections: Corrections {
        didSet {
            options.corrections = corrections
            if corrections.effective != oldValue.effective { load() }
        }
    }
    /// What the overview was made with, for the rest to be the same.
    private(set) var correction: ImageCorrection?
    /// Counts the changes of it.
    private(set) var correctionNumber = 0
    private(set) var overview: FITSPlane?
    private(set) var histogram: Histogram?
    private(set) var problem: String?
    var plane: Int {
        didSet {
            if plane != oldValue {
                options.plane = plane
                load()
                readProfile()
                readSharedProfile()
            }
        }
    }

    /// Whether the planes are shown one after another, all with the same cuts for the changes to be seen.
    @ObservationIgnored var isPlaying = false

    /// What to have a profile of.
    var cut: Cut? {
        didSet {
            guard cut != oldValue else { return }
            options.cut = cut
            readProfile()
            if cut == nil { onPlotRemoved?() }
        }
    }
    /// Whether the plot of the profile is in a window of its own.
    var isPlotDetached = false
    @ObservationIgnored var onPlotRemoved: (() -> Void)?
    var plotZoom: PlotZoom { options.profileZoom }
    private(set) var profile: CutProfile?
    /// The point of the profile under the pointer.
    var marked: Int?
    /// The cut of another image side by side with this one, at the same place here, and the profile along it.
    var sharedCut: Cut? {
        didSet { if sharedCut != oldValue { readSharedProfile() } }
    }
    private(set) var sharedProfile: CutProfile?
    var unit: String? { hdu.header.string("BUNIT") }

    private(set) var readout = ""
    /// The value alone.
    private(set) var value = ""
    /// What the view covers, in pixels of the image, and past its sides if there is place for that.
    var sight = CGRect.zero
    /// What is in sight, in pixels of the image.
    @ObservationIgnored var visible: Region? {
        didSet { if display.isLocal, visible != oldValue { updateLocalCuts(after: .milliseconds(150)) } }
    }
    struct Region: Equatable {
        let x, y: Range<Int>
    }
    @ObservationIgnored private var localCuts: Task<Void, Never>?
    /// Screen pixels for one of the image.
    var zoom = 1.0

    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var pointer: (x: Double, y: Double)?
    @ObservationIgnored private var isReadingPixel = false
    @ObservationIgnored private var isReadingProfile = false
    @ObservationIgnored private var isReadingSharedProfile = false

    /// - Parameter primary: The first HDU of the file.
    init(hdu: FITSHDU, primary: FITSHDU?, reader: FileReader, options: HDUOptions) {
        guard case .image(let axes, let bitpix) = hdu.content else { fatalError("Not an image") }
        self.hdu = hdu
        self.reader = reader
        self.bitpix = bitpix
        self.options = options
        display = options.display
        corrections = options.corrections
        var known = options.detection
        if known.gain == nil { known.gain = Detection.gain(hdu.header, primary: primary?.header) }
        detection = known
        psfOptions = options.psfOptions
        options.calibration.guess(hdu.header, primary: primary?.header)
        if let known = options.cuts { cuts = known }
        width = axes[0]
        height = axes[1]
        let planes = axes.dropFirst(2).reduce(1, *)
        planeCount = planes
        plane = options.plane ?? planes / 2
        sky = SkyCoordinates(hdu.header)
        plain = .plain(sky, width: axes[0], height: axes[1])
        northUp = sky.flatMap { .northUp($0, width: axes[0], height: axes[1]) }
        spectral = sky == nil ? SpectralAxis.ofImage(hdu, primary: primary) : nil
        load()
        // It may have been shown before
        if let known = options.cut {
            cut = known
            readProfile()
        }
    }

    /// Reads the current plane, skipping those passed by while the slider was moving.
    private func load() {
        guard !isLoading else { return }
        isLoading = true
        loading = Task {
            if let pixels = options.pixels {
                await pixels.prepare()
                // The one in the middle may have nothing
                if options.plane == nil, let frames = pixels.frames { plane = frames.best }
            }
            var done: (plane: Int, corrections: Corrections, stars: UUID?)?
            while done?.plane != plane || done?.corrections != corrections.effective || done?.stars != hiddenStars?.id {
                let stars = hiddenStars, wanted = (plane: plane, corrections: corrections.effective, stars: stars?.id)
                await load(plane: wanted.plane, wanted.corrections, without: stars)
                done = wanted
            }
            isLoading = false
        }
    }

    /// Whether there is something to show, be it an error.
    var isReady: Bool { overview != nil || problem != nil }

    func wait() async { await loading?.value }

    /// The corrections it was read with last.
    @ObservationIgnored private var shown: Corrections?
    /// What these are, without what follows.
    @ObservationIgnored private var plainCorrection: ImageCorrection?
    /// And the objects that it is without.
    @ObservationIgnored private var shownStars: UUID?

    /// Whether there are objects fitted by the PSF in what is shown.
    var canHideStars: Bool {
        guard let found = options.found, options.psf != nil, found.objects.hasPSF else { return false }
        return found.source.isSame(as: source)
    }

    /// Those to be taken off the image.
    private var hiddenStars: FoundObjects? { options.hidesStars && canHideStars ? options.found : nil }

    func hideStars(_ hides: Bool) {
        options.hidesStars = hides
        updateStars()
    }

    /// To be called once those found have changed.
    func updateStars() {
        if options.found?.objects.hasPSF != true { options.hidesStars = false }
        if hiddenStars?.id != shownStars { load() }
    }

    private func load(plane: Int, _ corrections: Corrections, without stars: FoundObjects?) async {
        // The levels are quite different without the background or the bias, and so are the cuts set by hand
        let level = corrections.level, oldLevel = shown?.level ?? level
        let before = display, known = level != oldLevel ? options.manualCuts[level] : nil
        let interval = known != nil ? nil : before.interval ?? (level != oldLevel ? AppSettings.shared.display.interval ?? .zscale : nil)
        let current = known ?? cuts, region = interval != nil && before.isLocal ? visible : nil
        let isSame = corrections == shown && overview?.planeIndex == plane, old = (correction: correction, plain: plainCorrection), hasSameStars = stars?.id == shownStars, psf = options.psf?.psf
        // To be compared with what it was
        let keepsCuts = isSame && !hasSameStars || isPlaying && overview != nil && corrections == shown
        do {
            let (image, correction, plain, limits, histogram) = try await reader.read { [hdu] file in
                let plain = isSame ? old.plain : try file.correction(corrections, of: hdu, plane: plane)
                var correction = isSame && hasSameStars ? old.correction : plain
                if !(isSame && hasSameStars), let stars, let psf { correction = try file.correction(plain, without: stars.objects, by: psf, of: hdu) }
                let image = try file.readPlane(hdu, maxSize: Self.overviewSize, plane: plane, corrected: correction)
                let part = region.map { file.readPart(hdu, x: $0.x, y: $0.y, of: image, maxSize: Self.overviewSize, corrected: correction) } ?? image
                let limits = (keepsCuts ? nil : interval).map { part.limits($0) }.map { (low: Double($0.low), high: Double($0.high)) } ?? current
                return (image, correction, plain, limits, Histogram(part.pixels, including: limits))
            }
            let isCorrected = corrections != (shown ?? Corrections()) || stars?.id != shownStars
            overview = image
            (self.correction, plainCorrection) = (correction, plain)
            (shown, shownStars) = (corrections, stars?.id)
            if isCorrected {
                correctionNumber += 1
                statistics = nil
                readProfile()
                readSharedProfile()
            }
            if level != oldLevel {
                options.manualCuts[oldLevel] = before.interval == nil ? cuts : nil
                if display == before {
                    display.interval = interval
                    if interval == nil { display.isLocal = false }
                    cuts = limits
                }
            }
            // The choice may have changed meanwhile
            self.histogram = histogram
            if display.interval == interval, interval != nil {
                cuts = limits
                // Moved meanwhile
                if display.isLocal, visible != region { updateLocalCuts() }
            } else if let interval = display.interval {
                applyCuts(interval)
            }
            problem = image.isIncomplete ? "The file is truncated: a part of the image is missing" : nil
            readPixel()
        } catch {
            overview = nil
            problem = error.localizedDescription
        }
    }

    // MARK: Cuts

    private func applyCuts(_ interval: DisplayInterval) {
        guard let overview else { return }
        if display.isLocal { return updateLocalCuts() }
        let limits = overview.limits(interval)
        cuts = (Double(limits.low), Double(limits.high))
        histogram = Histogram(overview.pixels, including: cuts)
    }

    /// Turning it off leaves the cuts as they are.
    func setLocal(_ isLocal: Bool) {
        var new = display
        new.isLocal = isLocal
        new.interval = isLocal ? display.interval ?? AppSettings.shared.display.interval : nil
        display = new
    }

    /// Waits for the image to stop moving, for its brightness not to change all the way.
    private func updateLocalCuts(after delay: Duration = .zero) {
        localCuts?.cancel()
        localCuts = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, display.isLocal, let interval = display.interval, let overview, let region = visible else { return }
            let number = correctionNumber
            let result = try? await reader.read { [hdu, correction] file -> ((low: Double, high: Double), Histogram)? in
                let part = file.readPart(hdu, x: region.x, y: region.y, of: overview, maxSize: Self.overviewSize, corrected: correction)
                // There is nothing to see in undefined pixels, whatever the cuts
                guard part.pixels.contains(where: \.isFinite) else { return nil }
                let limits = part.limits(interval), cuts = (low: Double(limits.low), high: Double(limits.high))
                return (cuts, Histogram(part.pixels, including: cuts))
            }
            guard !Task.isCancelled, display.isLocal, display.interval == interval, self.overview?.planeIndex == overview.planeIndex, number == correctionNumber,
                  let (cuts, histogram) = result ?? nil else { return }
            self.cuts = cuts
            self.histogram = histogram
        }
    }

    /// Cuts set by hand, which then stay for all the planes.
    func setCuts(low: Double, high: Double) {
        guard low < high, low.isFinite, high.isFinite else { return }
        var new = display
        new.interval = nil
        new.isLocal = false
        display = new
        cuts = (low, high)
    }

    /// Takes them from another image, with the cuts if they were set by hand.
    func use(_ display: DisplaySettings, cuts: (low: Double, high: Double)) {
        self.display = display
        if display.interval == nil { self.cuts = cuts }
    }

    // MARK: Profile

    /// As the cut moves, only its last position waits to be read.
    private func readProfile() {
        guard cut != nil else {
            profile = nil
            marked = nil
            return
        }
        guard !isReadingProfile else { return }
        isReadingProfile = true
        Task {
            while let wanted = cut {
                let plane = plane, number = correctionNumber
                let result = await read(wanted, plane: plane)
                guard cut != nil else { break }
                profile = result
                if cut == wanted, self.plane == plane, number == correctionNumber { break }
            }
            isReadingProfile = false
        }
    }

    private func readSharedProfile() {
        guard sharedCut != nil else {
            sharedProfile = nil
            return
        }
        guard !isReadingSharedProfile else { return }
        isReadingSharedProfile = true
        Task {
            while let wanted = sharedCut {
                let plane = plane, number = correctionNumber, result = await read(wanted, plane: plane)
                guard sharedCut != nil else { break }
                sharedProfile = result
                if sharedCut == wanted, self.plane == plane, number == correctionNumber { break }
            }
            isReadingSharedProfile = false
        }
    }

    private func read(_ cut: Cut, plane: Int) async -> CutProfile? {
        try? await reader.read { [hdu, correction] file -> CutProfile in
            switch cut {
            case .line(let line):
                let (distances, values) = try file.readProfile(hdu, plane: plane, from: line.from, to: line.to, width: line.width, corrected: correction)
                return .line(line, distances: distances, values: values)
            case .radial(let aperture):
                return .radial(aperture, try file.readRadialProfile(hdu, plane: plane, around: aperture.center, radius: aperture.radius,
                                                                    reach: aperture.isCentering ? aperture.reach : nil, corrected: correction))
            }
        }
    }

    /// The circle as it is to be drawn: around the source, once that is found.
    var centeredAperture: Aperture? {
        guard var aperture = cut?.aperture else { return nil }
        if case .radial(aperture, let profile)? = profile { aperture.center = profile.center }
        return aperture
    }

    /// Degrees in a pixel, by its area.
    func pixelScale(at point: CGPoint) -> Double? {
        guard let sky, let x = sky.separation(from: point, to: CGPoint(x: point.x + 1, y: point.y)),
              let y = sky.separation(from: point, to: CGPoint(x: point.x, y: point.y + 1)) else { return nil }
        return (x * y).squareRoot()
    }

    /// A length in pixels, and on the sky if it is known: in the middle of the image, unless a point is given.
    func text(length: Double, at point: CGPoint? = nil) -> String {
        String(format: "%.3g px", length) + (pixelScale(at: point ?? CGPoint(x: width / 2, y: height / 2)).map { ", " + ProfilePane.text(angle: $0 * length) } ?? "")
    }

    // MARK: Magnitude

    /// What the light in the circle is measured for.
    struct Measured: Equatable {
        let center: CGPoint
        let calibration: UUID
        let plane, correctionNumber: Int
        let gain: Double?
    }
    /// Of the source in the middle of the circle.
    private(set) var magnitude: String?
    /// What it is of, and the radius that this was measured in, or nil if it is by the PSF.
    private(set) var light: (flux: Double, error: Double, radius: Double?)?

    /// Nil if there is nothing to measure, or to calibrate it by.
    var measured: Measured? {
        guard case .radial(_, let profile)? = profile, let result = options.calibration.result, options.calibration.isValid(for: self) else { return nil }
        return Measured(center: profile.center, calibration: result.id, plane: plane, correctionNumber: correctionNumber, gain: detection.gain)
    }

    /// In the circle of the size that the zero point is for, and not in the one shown.
    func measure() async {
        guard let measured, let result = options.calibration.result, let basis = options.calibration.basis else {
            (magnitude, light) = (nil, nil)
            return
        }
        let photometry = result.photometry, psf = options.psf?.psf, objects = options.calibration.objects
        let found = try? await reader.read { [hdu, correction] file -> (flux: Double, error: Double)? in
            if photometry == .psf {
                // Those found are fitted together with their neighbours
                if let light = objects?.light(at: measured.center) { return light }
                return try psf.flatMap { psf in try file.readLight(hdu, plane: measured.plane, at: measured.center, by: psf, gain: measured.gain, corrected: correction) }
            }
            return try file.readAperture(hdu, plane: measured.plane, around: measured.center, radius: basis.aperture, gain: measured.gain, corrected: correction).map { (flux: $0.flux, error: $0.error) }
        }
        guard measured == self.measured else { return }
        guard let found else {
            (magnitude, light) = (nil, nil)
            return
        }
        light = (found.flux, found.error, photometry == .psf ? nil : basis.aperture)
        let isSeen = found.flux > 0 && found.flux >= 3 * found.error, instrumental = -2.5 * log10(isSeen ? found.flux : 3 * found.error)
        let zero = result.zeroPoint(x: measured.center.x + 0.5, y: measured.center.y + 0.5, magnitude: instrumental)
        if isSeen {
            magnitude = String(format: "\(basis.name) = %.3f ± %.3f", zero.value + instrumental, hypot(2.5 / log(10) * found.error / found.flux, zero.error))
        } else {
            magnitude = found.error > 0 ? String(format: "\(basis.name) > %.2f (3σ)", zero.value + instrumental) : nil
        }
    }

    // MARK: Objects

    var detection: Detection { didSet { options.detection = detection } }
    private(set) var isDetecting = false
    private(set) var detectionProblem: String?

    /// Finds objects in the plane shown. Nil if there are none.
    func detect() async -> DetectedObjects? {
        isDetecting = true
        defer { isDetecting = false }
        detectionProblem = nil
        // The corrections may have just been changed
        await wait()
        let source = source
        do {
            let area = try await detectionArea()
            // By the PSF that is known already too
            let psf = options.psf.flatMap { $0.source == source ? $0.psf : nil }
            let found = try await Task.detached { [detection] in
                let found = try area.detect(detection)
                return try psf.map { found.count > 0 ? try area.measured(found, by: $0, gain: detection.gain) : found } ?? found
            }.value
            if found.count > 0 {
                options.found = FoundObjects(objects: found, source: source)
                return found
            }
            detectionProblem = "No objects found"
        } catch {
            detectionProblem = error.localizedDescription
        }
        return nil
    }

    private func detectionArea() async throws -> DetectionArea {
        // In the same cells, if the background is subtracted
        let cell = corrections.effective.subtractsBackground ? corrections.cell : Corrections().cell
        return try await reader.read { [hdu, plane, correction] in try $0.detectionArea(of: hdu, plane: plane, corrected: correction, cell: cell) }
    }

    /// What is known of the image now that the objects would be found in.
    var source: FoundObjects.Source { .init(plane: plane, corrections: corrections.effective, detection: detection) }

    /// Those found already, unless something has changed since then.
    func objects() async -> DetectedObjects? {
        if let found = options.found, found.source == source { return found.objects }
        return await detect()
    }

    /// With what is needed for the fluxes of this kind, which may have to be found.
    func objects(by photometry: Photometry) async -> DetectedObjects? {
        guard let objects = await objects() else { return nil }
        if photometry == .aperture || objects.hasPSF { return objects }
        let psf = await withTaskCancellationHandler { await findPSF() } onCancel: { Task { @MainActor in self.cancelPSF() } }
        return psf == nil ? nil : options.found?.objects
    }

    // MARK: PSF

    var psfOptions: PSFOptions { didSet { options.psfOptions = psfOptions } }
    private(set) var psfProblem: String?
    private var findingPSF: Task<(FoundPSF, DetectedObjects), Error>?
    var isFindingPSF: Bool { findingPSF != nil }

    /// Finds what stars look like in the plane shown, and measures the objects by that. Nil if they are not good enough, or if it was cancelled.
    func findPSF() async -> PSF? {
        guard findingPSF == nil, let objects = await objects(), findingPSF == nil else { return nil }
        psfProblem = nil
        let source = source, options = psfOptions, gain = detection.gain, width = width, height = height
        let task = Task { [self] in
            let area = try await detectionArea(), work = Task.detached {
                let psf = try area.psf(of: objects, options: options)
                return (FoundPSF(psf: psf, source: source, width: width, height: height), try area.measured(objects, by: psf, gain: gain))
            }
            return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        }
        findingPSF = task
        defer { findingPSF = nil }
        do {
            let (found, measured) = try await task.value
            self.options.psf = found
            self.options.found = FoundObjects(objects: measured, source: source)
            return found.psf
        } catch {
            psfProblem = task.isCancelled ? nil : error.localizedDescription
            return nil
        }
    }

    /// Looks for more objects without the light of those known, and fits them all. Tells whether it was done.
    func detectAgain() async -> Bool {
        guard findingPSF == nil, let psf = options.psf, psf.source == source, let found = options.found, found.source == source, found.objects.hasPSF else { return false }
        psfProblem = nil
        let detection = detection
        let task = Task { [self] in
            let area = try await detectionArea(), work = Task.detached { (psf, try area.detectAgain(detection, besides: found.objects, by: psf.psf)) }
            return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        }
        findingPSF = task
        defer { findingPSF = nil }
        do {
            var new = FoundObjects(objects: try await task.value.1, source: found.source)
            new.isSearchedAgain = true
            options.found = new
            return true
        } catch {
            psfProblem = task.isCancelled ? nil : error.localizedDescription
            return false
        }
    }

    func cancelPSF() { findingPSF?.cancel() }

    // MARK: Saving

    /// Whether a picture of it is being made, which may take a while.
    private(set) var isSaving = false

    /// Saves a picture of it, or with it.
    func save(to url: URL, _ picture: () async throws -> CGImage?) async throws {
        isSaving = true
        defer { isSaving = false }
        guard let image = try await picture() else { throw CocoaError(.fileWriteUnknown) }
        try await Task.detached { try ImagePicture.write(image, to: url) }.value
    }

    /// Saves its pixels as they are after the corrections.
    func saveCorrected(to url: URL) async throws {
        guard let correction else { return }
        isSaving = true
        defer { isSaving = false }
        try await reader.read { [hdu, plane] in try $0.save(hdu, plane: plane, corrected: correction, to: url) }
    }

    // MARK: Wavelengths

    /// Whether spectral lines can be marked on it.
    var hasLines: Bool { spectral?.axis.wavelengthUnit.map(LineMarks.canMark) ?? false }

    func markers(_ marks: LineMarks) -> [PlotData.Marker] {
        guard let axis = spectral?.axis, let unit = axis.wavelengthUnit else { return [] }
        return marks.markers(unit: unit, isVacuum: axis.isVacuum)
    }

    /// Along a line that goes more along the spectrum than across it. Nil for others.
    func wavelengths(along line: LineCut, at distances: [Double]) -> [Double]? {
        guard let spectral, line.length > 0 else { return nil }
        let dx = line.to.x - line.from.x, dy = line.to.y - line.from.y
        guard spectral.isHorizontal ? abs(dx) >= abs(dy) : abs(dy) >= abs(dx) else { return nil }
        let start = spectral.isHorizontal ? line.from.x : line.from.y, step = (spectral.isHorizontal ? dx : dy) / line.length
        // FITS has the centre of the first pixel at 1
        return distances.map { spectral.axis.value(pixel: start + $0 * step + 0.5) }
    }

    // MARK: Statistics

    private(set) var statistics: ImageStatistics?

    /// Of the whole plane, in full resolution. Read in pieces, for the image not to wait for it.
    func readStatistics() async {
        let plane = plane, correction = correction
        guard statistics?.plane != plane else { return }
        // The slider may be moving
        try? await Task.sleep(for: .milliseconds(200))
        var result: ImageStatistics?
        while !Task.isCancelled, let next = try? await reader.read({ [hdu, result] in $0.addStatistics(of: hdu, plane: plane, to: result, corrected: correction) }) { result = next }
        guard !Task.isCancelled, var result else { return }
        let task = Task.detached { result.finish(corrected: correction); return result }
        let finished = await task.value
        if !Task.isCancelled { statistics = finished }
    }

    // MARK: Readout

    /// Shows what is at a position, in pixels from the corner of the image; nil for nothing.
    func point(at position: (x: Double, y: Double)?) {
        if let position, position.x >= 0, position.y >= 0, position.x < Double(width), position.y < Double(height) {
            pointer = position
        } else {
            pointer = nil
        }
        readPixel()
    }

    /// The value is from the file, for what is on the screen may be averaged. Only the last position waits for it.
    private func readPixel() {
        guard !isReadingPixel else { return }
        guard let start = pointer else {
            (readout, value) = ("", "")
            return
        }
        isReadingPixel = true
        Task {
            var at = start
            while true {
                let (x, y, plane) = (Int(at.x), Int(at.y), plane)
                let read = try? await reader.read { [hdu, correction] file in
                    let raw = try file.readPixel(hdu, plane: plane, x: x, y: y)
                    return (raw: raw, corrected: try correction.map { try file.readPixel(hdu, plane: plane, x: x, y: y, corrected: $0) } ?? raw)
                }
                guard let now = pointer else {
                    (readout, self.value) = ("", "")
                    break
                }
                let corrected = read?.corrected
                readout = describe(at, corrected, raw: correction == nil ? nil : read?.raw)
                self.value = corrected.map(text) ?? ""
                if now == at { break }
                at = now
            }
            isReadingPixel = false
        }
    }

    /// A value of a pixel, with the digits that it has in the file.
    func text(of value: Double) -> String {
        !value.isFinite ? "undefined"
            : bitpix > 0 && value == value.rounded() ? String(format: "%.0f", value)
            : correction != nil ? String(format: "%.6g", value)
            : String(format: bitpix == -64 ? "%.10g" : "%.7g", value)
    }

    private func describe(_ at: (x: Double, y: Double), _ value: Double?, raw: Double?) -> String {
        // FITS has the centre of the first pixel at 1
        var parts = ["x \(Int(at.x) + 1)  y \(Int(at.y) + 1)"]
        if let text = sky?.text(x: at.x + 0.5, y: at.y + 0.5) { parts.append(text) }
        if let spectral {
            let axis = spectral.axis, value = axis.value(pixel: (spectral.isHorizontal ? at.x : at.y) + 0.5)
            parts.append(String(format: "%.7g", value) + (axis.unitName.map { " " + $0 } ?? ""))
            if let slit = spectral.slit, let name = slit.name { parts.append(name + String(format: " %.4g", slit.value(pixel: (spectral.isHorizontal ? at.y : at.x) + 0.5))) }
        }
        if let value {
            parts.append("= " + text(of: value) + (unit.map { " " + $0 } ?? ""))
        }
        if let raw, raw != value, raw.isFinite { parts.append((value == nil ? "cropped, " : "") + "raw " + String(format: bitpix == -64 ? "%.10g" : "%.7g", raw)) }
        return parts.joined(separator: "   ")
    }
}
