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

    func rowSelection(of hdu: FITSHDU) -> RowSelection {
        if let selection = rowSelections[hdu.index] { return selection }
        let selection = RowSelection()
        rowSelections[hdu.index] = selection
        return selection
    }

    func reference(_ index: Int) -> HDUReference { HDUReference(file: id, index: index) }
}

/// An HDU among those of all the files.
struct HDUReference: Hashable {
    let file: ObjectIdentifier
    let index: Int
}

/// All of them, to take catalogues from.
@MainActor @Observable
final class OpenFiles {
    static let shared = OpenFiles()
    var files: [OpenFile] = []
}
