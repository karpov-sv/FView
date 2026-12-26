import FITSKit
import Foundation
import Observation

/// A file that is open, whatever window it is in.
@MainActor @Observable
final class OpenFile: Identifiable {
    let name: String
    let url: URL
    let hdus: [FITSHDU]
    /// Whether the file is not a FITS one, and has nothing but tables.
    let isConverted: Bool
    let problem: String?
    let reader: FileReader
    /// Those that are likely to be plotted, by HDU.
    let graphs: [Int: FITSFile.GraphKind]
    /// Read so far, and nil for what cannot be plotted.
    @ObservationIgnored private var plots: [Int: Plot?] = [:]
    /// By HDU. Stay when going from one to another.
    @ObservationIgnored private var rowSelections: [Int: RowSelection] = [:]
    /// The HDU shown last, to come back to.
    @ObservationIgnored var selection: Int?
    /// Whether its HDUs are seen in the list.
    var isExpanded = true

    init(_ file: FITSFile, name: String) {
        self.name = name
        url = file.url
        hdus = file.hdus
        isConverted = file.isConverted
        problem = file.problem
        graphs = Dictionary(uniqueKeysWithValues: file.hdus.compactMap { hdu in file.graphKind(of: hdu).map { (hdu.index, $0) } })
        reader = FileReader(file)
    }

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
        let plot = (try? await reader.read { $0.plot(for: hdu) }) ?? nil
        plots[hdu.index] = .some(plot)
        return plot
    }

    func rowSelection(of hdu: FITSHDU) -> RowSelection {
        if let selection = rowSelections[hdu.index] { return selection }
        let selection = RowSelection()
        rowSelections[hdu.index] = selection
        return selection
    }

    func reference(_ index: Int) -> HDUReference { HDUReference(file: id, index: index) }
}

/// All of them, to take catalogues from.
@MainActor @Observable
final class OpenFiles {
    static let shared = OpenFiles()
    var files: [OpenFile] = []
}
