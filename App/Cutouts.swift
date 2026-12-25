import FITSKit
import SwiftUI

/// The images in the cells of a row, as alerts have them.
struct CutoutsPane: View {
    let model: TableModel

    private struct Cutout: Identifiable {
        let column: FITSColumn
        var image: CGImage?
        var size = ""
        var problem = ""
        var id: Int { column.index }
    }

    @State private var cutouts: [Cutout] = []

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(cutouts) { cutout in
                    VStack(spacing: 4) {
                        Group {
                            if let image = cutout.image {
                                Image(decorative: image, scale: 1).interpolation(.none).resizable().aspectRatio(contentMode: .fit)
                                    .onTapGesture(count: 2) { open(cutout.column) }
                                    .help("\(cutout.size). Double-click to open it in a window")
                            } else {
                                Text(cutout.problem).foregroundStyle(.secondary).frame(maxHeight: .infinity).frame(minWidth: 120)
                            }
                        }
                        .frame(maxHeight: .infinity)
                        Text(cutout.column.name).font(.callout).lineLimit(1)
                    }
                }
            }
            .padding(8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: model.currentRow) { await load() }
    }

    private func load() async {
        guard let row = model.currentRow else {
            cutouts = []
            return
        }
        // Going fast over many rows, only the last one is worth reading
        if !cutouts.isEmpty { try? await Task.sleep(for: .milliseconds(30)) }
        guard !Task.isCancelled else { return }
        let hdu = model.hdu, columns = model.imageColumns
        let new = try? await model.reader.read { file in
            columns.map { column -> Cutout in
                do {
                    guard let plane = try file.readImage(column, of: hdu, row: row) else { return Cutout(column: column, problem: "Empty") }
                    return Cutout(column: column, image: Self.picture(plane), size: "\(plane.width) × \(plane.height)")
                } catch {
                    return Cutout(column: column, problem: "Cannot be read")
                }
            }
        }
        if !Task.isCancelled, let new { cutouts = new }
    }

    /// In grey, by the zscale cuts of its own, with undefined pixels left out.
    private nonisolated static func picture(_ plane: FITSPlane) -> CGImage? {
        let (low, high) = plane.limits(.zscale), width = plane.width, height = plane.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let value = plane.pixels[row * width + column]
                guard !value.isNaN else { continue }
                // Rows of a picture go from the top
                let to = ((height - 1 - row) * width + column) * 4, grey = UInt8(min(max((value - low) / (high - low), 0), 1) * 255)
                (bytes[to], bytes[to + 1], bytes[to + 2], bytes[to + 3]) = (grey, grey, grey, 255)
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    /// With all that there is for images.
    private func open(_ column: FITSColumn) {
        guard let row = model.currentRow else { return }
        let hdu = model.hdu
        Task {
            // It is used by one thread at a time, first there and then in the new window
            struct Opened: @unchecked Sendable { let file: FITSFile? }
            guard let file = try? await model.reader.read({ Opened(file: try $0.readFile(column, of: hdu, row: row)) }).file else { return }
            Document.show(file, name: "\(column.name), row \(row + 1)")
        }
    }
}
