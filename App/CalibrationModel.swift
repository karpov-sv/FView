import FITSKit
import Foundation
import Observation

/// The photometric calibration of one image.
@MainActor @Observable
final class CalibrationModel {
    enum Source: Hashable {
        /// The one that suits the band and the place.
        case automatic
        case online(PhotometricCatalogue)
        case table(HDUReference)
    }

    /// Of a table: indices in its columns.
    struct Columns: Equatable {
        var magnitude, error, first, second: Int?
    }

    /// What a result was found with.
    struct Basis {
        let band: PhotometricBand?
        let source: Source
        let columns: Columns
        let objects: FoundObjects.Source
        /// Names of the magnitude and of the colour, and of the catalogue.
        let name: String
        let colour: String?
        let catalogue: String
        /// Radius of the circles that the fluxes are in, in pixels.
        let aperture: Double
        /// That the fluxes are by, if they are.
        var psf: UUID?
    }

    /// Nil until known.
    var band: PhotometricBand?
    /// What is in the header, if anything.
    @ObservationIgnored private(set) var filter: String?
    @ObservationIgnored private var isGuessed = false
    var source = Source.automatic
    var columns = Columns()
    /// These need nothing to be read anew.
    var options = CalibrationOptions() {
        didSet { if options != oldValue, result != nil { refit() } }
    }

    private(set) var result: Calibration?
    private(set) var basis: Basis?
    /// The band that the filter seems to be, if it is another one.
    private(set) var closest: (band: PhotometricBand, colourTerm: Double)?
    private(set) var isWorking = false
    private(set) var status = ""
    private(set) var problem: String?

    // Of the plot
    enum View: String, CaseIterable {
        /// Residuals against these.
        case magnitude = "Magnitude", colour = "Colour"
        /// Over the image, and the signal over the noise of all the objects.
        case map = "Map", depth = "Depth"
    }
    var showsPlot = false
    /// Whether it is in a window of its own.
    var isPlotDetached = false
    var view = View.magnitude
    var quantity = Calibration.Quantity.residual
    @ObservationIgnored let zooms = Dictionary(uniqueKeysWithValues: View.allCases.map { ($0, PlotZoom()) })

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var refitting: Task<Void, Never>?
    /// What it was found from, to do it again with other options.
    private struct Input {
        var objects: DetectedObjects
        var psf: UUID?
        let reference: CalibrationReference
        /// Of a catalogue with all of its bands, to look for the closest one.
        let stars: (PhotometricCatalogue, ReferenceStars)?
        let scale: Double
        weak var image: ImageModel?
        weak var viewer: ViewerModel?
    }
    @ObservationIgnored private var input: Input?

    func guess(_ header: FITSHeader, primary: FITSHeader?) {
        guard !isGuessed else { return }
        isGuessed = true
        filter = PhotometricBand.filter(in: header, primary: primary)
        band = filter.flatMap(PhotometricBand.init(filter:))
    }

    /// Whether what is chosen, or the image, is not as it was then.
    func isOutdated(for image: ImageModel) -> Bool {
        guard let basis else { return false }
        return basis.band != band || basis.source != source || basis.columns != columns || result?.photometry != options.photometry || !isValid(for: image)
    }

    /// Whether it is good for what is measured in the image now, whatever is chosen to calibrate by next.
    func isValid(for image: ImageModel) -> Bool {
        guard let result, let basis else { return false }
        return basis.objects == image.source && (result.photometry == .aperture || basis.psf == image.options.psf?.psf.id)
    }

    /// For the objects measured by another PSF, or by none, or with more of them. Tells whether the zero point is to be found anew for that.
    func replace(_ found: FoundObjects, psf: UUID?) -> Bool {
        guard let result, basis?.objects == found.source, result.photometry == .aperture || psf != nil else { return false }
        let isOther = input?.objects.count != found.objects.count
        input?.objects = found.objects
        input?.psf = psf
        guard result.photometry == .psf || isOther, options.photometry == result.photometry, !isWorking else { return false }
        refit()
        return true
    }

    /// Those that the zero point was found with.
    var objects: DetectedObjects? { result == nil ? nil : input?.objects }

    /// Keeps what is chosen.
    func clear() {
        task?.cancel()
        refitting?.cancel()
        (result, basis, closest, input, problem) = (nil, nil, nil, nil, nil)
    }

    func cancel() { task?.cancel() }

    // MARK: Finding it

    func calibrate(_ image: ImageModel, in viewer: ViewerModel) {
        guard !isWorking else { return }
        (isWorking, problem, status) = (true, nil, "Finding objects…")
        let band = band, source = source, columns = columns, photometry = options.photometry
        task = Task {
            do {
                guard let sky = image.sky, let region = sky.region(width: image.width, height: image.height) else { throw VizieR.Failure("The image has no coordinates in ICRS or J2000") }
                guard let scale = image.pixelScale(at: CGPoint(x: image.width / 2, y: image.height / 2)) else { throw VizieR.Failure("The coordinates of the image are not good enough") }
                guard await image.objects() != nil else { throw VizieR.Failure(image.detectionProblem ?? "No objects found") }
                if photometry == .psf { status = "Finding the PSF…" }
                let before = image.options.psf?.psf.id
                guard let objects = await image.objects(by: photometry) else { throw VizieR.Failure(image.psfProblem ?? "The PSF was not found") }
                let its = image.source, psf = image.options.psf?.psf
                if let psf, psf.id != before { viewer.publishPSF(psf, of: image) }
                try Task.checkCancellation()

                let reference: CalibrationReference, name: String, colour: String?, catalogue: String
                var stars: (PhotometricCatalogue, ReferenceStars)?
                if case .table(let table) = source {
                    guard let file = OpenFiles.shared.files.first(where: { $0.id == table.file }), file.hdus.indices.contains(table.index) else { throw VizieR.Failure("The table was closed") }
                    status = "Reading the table…"
                    (reference, name, colour) = try await Self.read(file, file.hdus[table.index], columns, band: band)
                    let its = file.name(of: file.hdus[table.index])
                    catalogue = its == file.name ? its : "\(file.name) – \(its)"
                } else {
                    guard let band else { throw VizieR.Failure("Choose the band") }
                    let found = try await self.stars(band, source, region)
                    guard let known = CalibrationReference(found.1, band: band) else { throw VizieR.Failure("\(found.0.name) has no \(band.rawValue)") }
                    (reference, stars) = (known, found)
                    (name, colour, catalogue) = (band.rawValue, band.colourName, found.0.name)
                }
                try Task.checkCancellation()

                status = "Fitting…"
                refitting?.cancel()
                let input = Input(objects: objects, psf: psf?.id, reference: reference, stars: stars, scale: scale, image: image, viewer: viewer)
                let (new, closest) = try await Self.fit(input, options, band)
                try Task.checkCancellation()
                self.input = input
                basis = Basis(band: band, source: source, columns: columns, objects: its, name: name, colour: colour, catalogue: catalogue, aperture: objects.radius, psf: psf?.id)
                (result, self.closest) = (new, closest)
                viewer.showCalibrationPlot(true, of: image)
                viewer.publishCalibration(of: image, isNew: true)
            } catch {
                // The last one is still there, to go back to what it was found with
                problem = Task.isCancelled ? nil : error.localizedDescription
            }
            (isWorking, status) = (false, "")
        }
    }

    private static func fit(_ input: Input, _ options: CalibrationOptions, _ band: PhotometricBand?) async throws -> (Calibration, (band: PhotometricBand, colourTerm: Double)?) {
        let objects = input.objects, reference = input.reference, scale = input.scale, stars = input.stars
        return try await Task.detached {
            let result = try Calibration(objects, by: reference, scale: scale, options: options)
            let closest = band.flatMap { band in stars.flatMap { $0.0.closest(to: band, result, objects, by: $0.1, scale: scale, options: options) } }
            return (result, closest)
        }.value
    }

    /// With other options, from the same objects and stars.
    private func refit() {
        guard let input, let basis, !isWorking else { return }
        refitting?.cancel()
        if options.photometry == .psf, !input.objects.hasPSF {
            // To be found first
            if let image = input.image, let viewer = input.viewer, basis.objects == image.source { calibrate(image, in: viewer) }
            return
        }
        let options = options
        refitting = Task {
            do {
                let (new, closest) = try await Self.fit(input, options, basis.band)
                guard !Task.isCancelled else { return }
                (result, self.closest, problem) = (new, closest, nil)
                self.basis?.psf = input.psf
                if let viewer = input.viewer, let image = viewer.image.flatMap({ $0.options.calibration === self ? $0 : nil }) ?? input.image { viewer.publishCalibration(of: image, isNew: false) }
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                if let image = input.image, !isValid(for: image) { input.viewer?.publishObjects(of: image) }
            }
        }
    }

    // MARK: Stars

    private struct Wanted: Equatable {
        let catalogue: PhotometricCatalogue
        let ra, dec, radius: Double
    }
    /// The last ones got, for all the images: those of a field are often calibrated one after another.
    private static var known: [(Wanted, ReferenceStars)] = []
    private static let depth = 20.0, limit = 50_000

    private func stars(_ band: PhotometricBand, _ source: Source, _ region: SkyRegion) async throws -> (PhotometricCatalogue, ReferenceStars) {
        if case .online(let catalogue) = source { return (catalogue, try await stars(catalogue, region) ?? { throw VizieR.Failure("\(catalogue.name) has nothing there") }()) }
        let choices = PhotometricCatalogue.choices(for: band, dec: region.dec)
        for catalogue in choices { if let stars = try await stars(catalogue, region) { return (catalogue, stars) } }
        throw VizieR.Failure("There is nothing there in \(choices.map(\.name).formatted(.list(type: .and)))")
    }

    /// Nil if there are none.
    private func stars(_ catalogue: PhotometricCatalogue, _ region: SkyRegion) async throws -> ReferenceStars? {
        let wanted = Wanted(catalogue: catalogue, ra: region.ra, dec: region.dec, radius: region.radius)
        if let known = Self.known.first(where: { $0.0 == wanted }) { return known.1 }
        let name = catalogue.name, answer: VizieR.Answer
        var isFallback = false
        do {
            answer = try await OnlineData.ask(catalogue.query(region, depth: Self.depth, limit: Self.limit), timeout: 30) { status = "\(name): \($0)" }.0
        } catch {
            try Task.checkCancellation()
            guard let (service, query) = catalogue.fallback(region, depth: Self.depth), let url = URL(string: service) else { throw error }
            isFallback = true
            status = "\(name): asking \(url.host() ?? "")…"
            do {
                let data = try await QueryModel.run(query, at: url, limit: Self.limit) { status = "\(name): \($0)" }
                let limit = Self.limit
                answer = try await Task.detached { try TAP.read(data, name: name, limit: limit) }.value
            } catch let other {
                try Task.checkCancellation()
                throw VizieR.Failure("\(error.localizedDescription)\n\(url.host() ?? ""): \(other.localizedDescription)")
            }
        }
        guard let file = answer.file else { return nil }
        let stars = try catalogue.stars(in: file, isFallback: isFallback)
        // A part of them is not to be used again
        if answer.problem == nil { Self.known = [(wanted, stars)] + Self.known.prefix(5) }
        return stars
    }

    private static func read(_ file: OpenFile, _ hdu: FITSHDU, _ chosen: Columns, band: PhotometricBand?) async throws -> (CalibrationReference, String, String?) {
        guard case .table(_, let columns) = hdu.content, let at = PositionKind.sky.columns(in: columns) else { throw VizieR.Failure("There are no positions on the sky in the table") }
        guard let magnitude = chosen.magnitude, columns.indices.contains(magnitude) else { throw VizieR.Failure("Choose the column with the magnitudes") }
        let reference = try await file.reader.read { file in
            func angles(_ i: Int, isRightAscension: Bool) throws -> [Double] {
                let column = columns[i]
                if column.isText { return try file.readAngles(column, of: hdu, isRightAscension: isRightAscension) }
                let factor = CatalogueMarks.degrees(column.unit)
                return try file.readValues(column, of: hdu).map { $0 * factor }
            }
            func values(_ i: Int?) throws -> [Double] { try i.map { try file.readValues(columns[$0], of: hdu) } ?? [] }
            let ra = try angles(at.x, isRightAscension: true), first = try values(chosen.first)
            return CalibrationReference(ra: ra, dec: try angles(at.y, isRightAscension: false), magnitudes: try values(magnitude), errors: try values(chosen.error),
                                        first: first, second: chosen.second == nil ? first.map { _ in 0 } : try values(chosen.second))
        }
        let colour = chosen.first.map { first in columns[first].name + (chosen.second.map { " − " + columns[$0].name } ?? "") }
        return (reference, columns[magnitude].name, colour)
    }
}
