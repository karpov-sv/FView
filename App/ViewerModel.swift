import FITSKit
import Foundation
import Observation

/// Gives access to a file from a thread of its own, as CFITSIO needs, one request after another.
final class FileReader: @unchecked Sendable {
    private let file: FITSFile
    private let queue = DispatchQueue(label: "FITS reading", qos: .userInitiated)

    init(_ file: FITSFile) { self.file = file }

    func read<T: Sendable>(_ body: @escaping @Sendable (FITSFile) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self.file) }) }
        }
    }
}

/// What a window shows.
@MainActor @Observable
final class ViewerModel {
    let hdus: [FITSHDU]
    let problem: String?
    private let reader: FileReader
    /// The model of the selected HDU, if it is an image.
    private(set) var image: ImageModel?
    /// The view of the image, for the menu commands to act on.
    @ObservationIgnored weak var canvas: ImageCanvas?

    var tool = ImageTool.pan
    /// Of the next line: the last one used.
    @ObservationIgnored var lineWidth = 1
    /// Of the next circle: the last one used.
    @ObservationIgnored var apertureRadius = 20.0
    /// Whether new circles are to be centred on the source.
    @ObservationIgnored var isCentering = UserDefaults.standard.object(forKey: "centersOnSource") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isCentering, forKey: "centersOnSource") }
    }

    /// Remembered for the windows opened later.
    var showsPanner = UserDefaults.standard.object(forKey: "showsPanner") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsPanner, forKey: "showsPanner") }
    }

    var selection: Int? {
        didSet { if selection != oldValue { select() } }
    }

    var selected: FITSHDU? { selection.map { hdus[$0] } }

    init(file: FITSFile) {
        hdus = file.hdus
        problem = file.problem
        reader = FileReader(file)
        // Property observers do not run in an initializer
        selection = hdus.firstIndex(where: \.isImage) ?? hdus.firstIndex(where: \.hasData) ?? 0
        select()
    }

    private func select() {
        guard let hdu = selected, hdu.isImage else {
            image = nil
            return
        }
        image = ImageModel(hdu: hdu, reader: reader, display: image?.display ?? DisplaySettings())
    }
}

extension FITSHDU {
    /// Whether there is something with two dimensions to show.
    var isImage: Bool {
        if case .image(let axes, _) = content { return axes.count >= 2 && hasData }
        return false
    }

    var summary: String {
        switch content {
        case .image(let axes, let bitpix):
            guard hasData else { return "No data" }
            return axes.map(String.init).joined(separator: " × ") + (bitpix < 0 ? ", float\(-bitpix)" : ", int\(bitpix)")
        case .table(let rows, let columns):
            return "\(rows) rows × \(columns.count) columns"
        }
    }

    var symbol: String {
        switch content {
        case .image: return isImage ? "photo" : hasData ? "waveform.path.ecg" : "doc.plaintext"
        case .table: return "tablecells"
        }
    }
}
