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
    /// The selected HDU as an image, if it is one and is not shown as a spectrum.
    private(set) var image: ImageModel?
    /// The selected HDU as a spectrum or a light curve, if it is one.
    private(set) var spectrum: SpectrumModel?
    /// Whether it is not known yet what the selected HDU is.
    private(set) var isLoading = false
    /// Whether to show the image, when it is a spectrum too.
    var showsImage = false {
        didSet { if showsImage { openImage() } }
    }
    @ObservationIgnored private var display = DisplaySettings()
    /// The view of the image, for the menu commands to act on.
    @ObservationIgnored weak var canvas: ImageCanvas?

    var tool = ImageTool.pan
    var plotTool = PlotTool.zoom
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
        guard let first = hdus.firstIndex(where: \.hasData), !hdus[first].isImage else {
            selection = hdus.firstIndex(where: \.hasData) ?? 0
            select()
            return
        }
        isLoading = true
        Task { await selectFirst(startingAt: first) }
    }

    /// Selects the first image, spectrum or light curve, whichever is met first.
    private func selectFirst(startingAt first: Int) async {
        var found = first
        for hdu in hdus[first...] where hdu.hasData {
            let isShown: Bool
            if hdu.isImage { isShown = true } else { isShown = (try? await reader.read { $0.plot(for: hdu) != nil }) ?? false }
            if isShown {
                found = hdu.index
                break
            }
        }
        // Unless something was selected by hand meanwhile
        if selection == nil { selection = found }
    }

    private func select() {
        // Kept for the next image
        if let image { display = image.display }
        image = nil
        spectrum = nil
        showsImage = false
        isLoading = false
        guard let hdu = selected, hdu.hasData else { return }
        isLoading = true
        Task {
            // For images it takes the header only to tell that they are no spectra
            let plot = try? await reader.read { $0.plot(for: hdu) }
            guard hdu.index == selected?.index else { return }
            isLoading = false
            if let plot { spectrum = SpectrumModel(plot) } else { openImage() }
        }
    }

    private func openImage() {
        guard image == nil, let hdu = selected, hdu.isImage else { return }
        image = ImageModel(hdu: hdu, reader: reader, display: display)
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
