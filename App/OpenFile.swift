import FITSKit
import Foundation
import Observation

/// What is chosen for one HDU only. At first as in the Settings window, and then kept while its file is open.
@MainActor @Observable
final class HDUOptions {
    @ObservationIgnored var display = AppSettings.shared.display
    /// The last ones, to be used again when they do not follow from `display`.
    @ObservationIgnored var cuts: (low: Double, high: Double)?
    /// What the pixels of an image are changed by before they are shown.
    @ObservationIgnored var corrections = Corrections()
    /// How to find objects in it.
    @ObservationIgnored var detection = Detection()
    /// Those found last, and in what.
    var found: FoundObjects?
    /// What stars look like in it, found by those.
    var psf: FoundPSF?
    @ObservationIgnored var psfOptions = PSFOptions()
    /// Whether the image is shown without those fitted by it.
    var hidesStars = false
    /// The tables made of it that are among the files.
    @ObservationIgnored var tables: [MadeKind: MadeFile] = [:]
    @ObservationIgnored let calibration = CalibrationModel()
    /// Of a table with the pixels around a star, that is seen as an image.
    @ObservationIgnored fileprivate(set) var pixels: PixelModel?
    /// Of a light curve.
    @ObservationIgnored let period = PeriodModel()
    /// Cuts set by hand, by the level that the corrections bring the values to.
    @ObservationIgnored var manualCuts: [Int: (low: Double, high: Double)] = [:]
    /// The scale of a spectrum, and of the profiles of an image.
    var isLogarithmic = false
    var isProfileLogarithmic = false
    /// How an image was last seen: the point of it in the middle, and the points of the screen for a pixel. Nil for the whole of it.
    @ObservationIgnored var view: (middle: CGPoint, scale: CGFloat)?
    /// Rows of the catalogue selected then.
    @ObservationIgnored var seenRows = IndexSet()
    /// The plane of an image, what there is a profile of, and the part of it seen.
    @ObservationIgnored var plane: Int?
    @ObservationIgnored var cut: Cut?
    @ObservationIgnored let profileZoom = PlotZoom()
    /// Of a spectrum.
    @ObservationIgnored let plotZoom = PlotZoom()
    /// The same when it was plotted with others of its group, and the range to spread them for.
    @ObservationIgnored var groupZoom: (zoom: PlotZoom, spreadRange: ClosedRange<Double>?)?
    /// The lines fitted in a spectrum, the one selected, and what to fit next.
    @ObservationIgnored var fittedLines: [FittedLine] = []
    @ObservationIgnored var selectedLine: UUID?
    @ObservationIgnored var lineModel = LineFit.Model()
    var continuum = ContinuumOptions()
    var lineSearch = LineSearch.Options()
    /// Those suggested by the lines with these centres.
    var redshifts: (centers: [Double], matches: [RedshiftSearch.Match])?
    @ObservationIgnored let correlation = CorrelationModel()
    /// Whether their velocities are corrected for the motion of the Earth.
    var correctsMotion = false
    /// The table of them, if it was made.
    @ObservationIgnored weak var linesTable: OpenFile?
    /// Of the next line and of the next circle: the last ones used.
    @ObservationIgnored var lineWidth = 1
    @ObservationIgnored var apertureRadius = 20.0
}

/// What a table was made from. In the list it is under that, by its short title.
struct TableOrigin {
    weak var file: OpenFile?
    let hdu: Int
    let title: String
    /// Among those of the same HDU.
    var order = 0
}

/// A file that is open, whatever window it is in.
@MainActor @Observable
final class OpenFile: Identifiable {
    let name: String
    let url: URL
    let hdus: [FITSHDU]
    /// Whether the file is not a FITS one, and has nothing but tables.
    let isConverted: Bool
    let problem: String?
    /// Nil unless it was made here.
    let origin: TableOrigin?
    /// In bytes. Nil for a folder.
    let size: Int?
    let reader: FileReader
    /// Those that are likely to be plotted, by HDU.
    let graphs: [Int: FITSFile.GraphKind]
    /// Tables that are to be seen as images, by HDU.
    let pixelFiles: [Int: PixelFile]
    /// Read so far, and nil for what cannot be plotted.
    @ObservationIgnored private var plots: [Int: Plot?] = [:]
    /// What light curves are made of, where chosen by hand: the column, and the points to leave out by their flags.
    struct CurveChoice: Equatable { var brightness: String?, flags: FlagLevel? }
    @ObservationIgnored private var curves: [Int: CurveChoice] = [:]
    /// By HDU. Stay when going from one to another.
    @ObservationIgnored private var rowSelections: [Int: RowSelection] = [:]
    @ObservationIgnored private var options: [Int: HDUOptions] = [:]
    /// Those shown so far, with their plots, filters and order.
    @ObservationIgnored private var tables: [Int: TableModel] = [:]
    /// The HDU shown last, to come back to.
    @ObservationIgnored var selection: Int?
    /// Whether its HDUs are seen in the list.
    var isExpanded = true

    init(_ file: FITSFile, name: String, origin: TableOrigin? = nil) {
        self.name = name
        self.origin = origin
        url = file.url
        hdus = file.hdus
        isConverted = file.isConverted
        problem = file.problem
        let known = try? file.url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        size = known?.isDirectory == true ? nil : known?.fileSize
        graphs = Dictionary(uniqueKeysWithValues: file.hdus.compactMap { hdu in file.graphKind(of: hdu).map { (hdu.index, $0) } })
        pixelFiles = Dictionary(uniqueKeysWithValues: file.hdus.compactMap { hdu in PixelFile(hdu, primary: file.hdus.first).map { (hdu.index, $0) } })
        reader = FileReader(file)
    }

    /// An HDU as an image, if it can be one.
    func image(of hdu: FITSHDU) -> FITSHDU? { hdu.isImage ? hdu : pixelFiles[hdu.index]?.image }

    /// Those to choose from.
    var listed: [FITSHDU] { isConverted ? Array(hdus.dropFirst()) : hdus }

    var catalogues: [FITSHDU] { hdus.filter { $0.isTable && $0.hasData } }

    /// With the number, if it has one in the file.
    func title(of hdu: FITSHDU) -> String {
        isConverted ? self.name(of: hdu) : "\(hdu.index)  \(hdu.name ?? (hdu.isTable ? "Table" : ""))"
    }

    /// In a menu, under the name of the file.
    func menuTitle(of hdu: FITSHDU) -> String { isConverted && listed.count == 1 ? "Table" : title(of: hdu) }

    /// The only table of a file is known by the name of the file.
    func name(of hdu: FITSHDU) -> String {
        isConverted && listed.count == 1 ? name : hdu.name ?? "HDU \(hdu.index)"
    }

    /// Nil if it was not read yet.
    func knownPlot(of hdu: FITSHDU) -> Plot?? { plots[hdu.index] }

    func plot(of hdu: FITSHDU) async -> Plot? {
        if let known = plots[hdu.index] { return known }
        // For images it takes the header only to tell that they are no spectra
        let choice = curves[hdu.index], plot = (try? await reader.read { $0.plot(for: hdu, brightness: choice?.brightness, flags: choice?.flags ?? .severe) }) ?? nil
        // Another one may have been chosen meanwhile
        guard choice == curves[hdu.index] else { return await self.plot(of: hdu) }
        plots[hdu.index] = .some(plot)
        return plot
    }

    func curveChoice(of hdu: Int) -> CurveChoice { curves[hdu] ?? CurveChoice() }
    func flagLevels(of hdu: Int) -> [FlagLevel] { FITSFile.flagLevels(of: hdus[hdu], primary: hdus.first) }

    /// Of what is given, and is there. The light curve is to be read anew then: tells whether anything is another one now.
    func choose(_ new: CurveChoice, of hdu: Int) -> Bool {
        var choice = curveChoice(of: hdu)
        if let key = new.brightness, FITSFile.brightnessColumns(of: hdus[hdu]).contains(where: { $0.key == key }) { choice.brightness = key }
        if let level = new.flags, !flagLevels(of: hdu).isEmpty { choice.flags = level }
        guard choice != curveChoice(of: hdu) else { return false }
        curves[hdu] = choice
        plots[hdu] = nil
        // These were of the other points
        let options = options(of: hdus[hdu])
        (options.fittedLines, options.selectedLine) = ([], nil)
        for zoom in [options.plotZoom, options.groupZoom?.zoom, options.period.foldedZoom] { zoom?.y = nil }
        return true
    }

    func rowSelection(of hdu: FITSHDU) -> RowSelection {
        if let selection = rowSelections[hdu.index] { return selection }
        let selection = RowSelection()
        rowSelections[hdu.index] = selection
        return selection
    }

    /// Nil if it is not a table.
    func table(of hdu: FITSHDU) -> TableModel? {
        if let known = tables[hdu.index] { return known }
        guard case .table(let rows, let columns) = hdu.content else { return nil }
        let new = TableModel(hdu: hdu, rowCount: rows, columns: columns, reader: reader, selection: rowSelection(of: hdu))
        tables[hdu.index] = new
        return new
    }

    func options(of hdu: FITSHDU) -> HDUOptions {
        if let known = options[hdu.index] { return known }
        let new = HDUOptions()
        new.pixels = pixelFiles[hdu.index].map { PixelModel($0, reader: reader) }
        options[hdu.index] = new
        return new
    }

    func reference(_ index: Int) -> HDUReference { HDUReference(file: id, index: index) }
}

/// All of them, to take catalogues from.
@MainActor @Observable
final class OpenFiles {
    static let shared = OpenFiles()
    var files: [OpenFile] = []
}
