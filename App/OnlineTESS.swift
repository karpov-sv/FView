import FITSKit
import SwiftUI

/// What there is of TESS for a position, and what of it is to be taken.
@MainActor @Observable
final class TESSData {
    static let sizes = [11, 15, 21, 31, 51, 99]

    fileprivate(set) var found: (position: String, sections: [MAST.Section])?
    var chosen: Set<String> = []
    /// Of the cutouts, in pixels.
    var size = 15
    /// Whether to add them to the files of the front window.
    var joins = false

    var products: [MAST.Product] { found?.sections.flatMap(\.products).filter { chosen.contains($0.id) } ?? [] }
}

extension OnlineData {
    /// Asks for all there is for the star at the position.
    func findTESS() { start { [self] in try await listTESS() } }

    private func listTESS() async throws {
        try await resolve()
        guard let at = SkyRegion.position(position) else { throw VizieR.Failure("Give the position as 10:00:36.5 +02:12:00, in degrees, or by the name of an object") }
        let asked = position
        status = "Asking TESScut…"
        tess.chosen = []
        var cutouts: [MAST.Product] = [], failures: [String] = []
        do {
            let sectors = try await Self.get(MAST.sectors(ra: at.ra, dec: at.dec))
            cutouts = try MAST.cutouts(sectors)
            tess.found = (asked, MAST.sections(cutouts))
            // They can do without their dates
            if let url = MAST.images(of: sectors), let images = try? await Self.get(url, timeout: 15) { cutouts = try MAST.cutouts(sectors, images: images) }
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            failures.append("Cutouts: \(error.localizedDescription)")
        }
        // For them to be there while the rest takes long, also if it is cancelled
        tess.found = (asked, MAST.sections(cutouts))
        status = "Looking for light curves in MAST, which may take a minute or two…"
        var curves: [MAST.Product] = []
        do { curves = try await searchMAST(MAST.search(ra: at.ra, dec: at.dec)) } catch {
            try Task.checkCancellation()
            failures.append("Light curves: \(error.localizedDescription)")
        }
        tess.found = (asked, MAST.sections(curves + cutouts))
        let count = curves.count { $0.kind == .lightCurve }, sectors = Set((curves + cutouts).map(\.sector)).count
        status = sectors == 0 ? (failures.isEmpty ? "TESS has not observed this position" : "") : "\(count) light curve\(count == 1 ? "" : "s"), \(sectors) sector\(sectors == 1 ? "" : "s")"
        problem = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    /// Sometimes it does not answer at all, but does when asked again.
    private func searchMAST(_ url: URL) async throws -> [MAST.Product] {
        var failure: Error = VizieR.Failure("MAST takes too long to answer")
        for _ in 0..<3 {
            do {
                for _ in 0..<20 {
                    if let products = try MAST.products(try await Self.get(url, timeout: 90)) { return products }
                    try await Task.sleep(for: .seconds(3))
                }
            } catch {
                try Task.checkCancellation()
                guard (error as? URLError)?.code == .timedOut else { throw error }
                failure = error
            }
        }
        throw failure
    }

    /// Those selected. If nothing was asked for yet, only tells what there is.
    func fetchTESS() {
        start { [self] in
            guard let found = tess.found, found.position == position, let at = SkyRegion.position(position) else { return try await listTESS() }
            let products = tess.products, size = tess.size
            guard !products.isEmpty else { throw VizieR.Failure("Select something in the list") }
            var window = tess.joins ? window : nil, count = 0
            status = products.count == 1 ? "Getting \(products[0].kind == .cutout ? "the cutout" : products[0].name)…" : "Getting \(products.count) files…"
            let failures = try await fetchAll(products.map { $0.kind == .cutout ? "Sector \($0.sector)" : $0.name }) { n in
                let product = products[n]
                let data = try await Self.get(product.url ?? MAST.cutout(product, ra: at.ra, dec: at.dec, size: size), timeout: 600)
                return try await Task.detached { try MAST.read(data, name: product.name) }.value
            } show: { files in
                for file in files {
                    // All of them in one window, to be plotted together
                    Document.show(file, name: file.url.lastPathComponent, in: window, staysBehind: count > 0) { window = window ?? Document.of($0)?.window }
                    count += 1
                }
            }
            status = "\(count) file\(count == 1 ? "" : "s") opened"
            problem = failures.isEmpty ? nil : failures.joined(separator: "\n")
        }
    }
}

struct TESSView: View {
    @Bindable var model: OnlineData
    @Bindable var tess: TESSData

    var body: some View {
        let sections = tess.found.flatMap { $0.position == model.position ? $0.sections : nil } ?? []
        VStack(spacing: 0) {
            List(selection: $tess.chosen) {
                ForEach(sections) { section in
                    Section(section.name) { ForEach(section.products) { row($0).tag($0.id) } }
                }
            }
            .overlay {
                if sections.isEmpty, !model.isFetching {
                    VStack(spacing: 8) {
                        Text(tess.found?.position == model.position ? "Nothing found" : "Light curves and pixels of TESS for the star at the position").foregroundStyle(.secondary)
                        Button("List Data") { model.findTESS() }.disabled(model.position.isEmpty)
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Size of cutouts")
                    Picker("Size of cutouts", selection: $tess.size) { ForEach(TESSData.sizes, id: \.self) { Text("\($0) × \($0) pixels").tag($0) } }.labelsHidden().fixedSize()
                }
                .help("Around the position. A pixel of TESS is 21 arcseconds")
                Toggle("Add to the front window", isOn: $tess.joins).help("Otherwise they are opened in a window of their own, all in the same one, to be plotted together")
                FetchBar(model: model) { model.fetchTESS() }
            }
            .padding(12)
        }
    }

    private func row(_ product: MAST.Product) -> some View {
        HStack {
            Text(product.sectors).monospacedDigit()
            if let exposure = product.exposure { Text("\(exposure.formatted()) s").foregroundStyle(.secondary).monospacedDigit() }
            if product.kind == .cutout, let dates = product.dates { Text(dates).foregroundStyle(.secondary).monospacedDigit() }
            Spacer()
            if product.kind == .cutout, let place = product.place { Text(place).font(.caption).foregroundStyle(.secondary) }
            if let star = product.star { Text(star).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            if let distance = product.distance { Text(String(format: "%.1f″", distance)).font(.caption).foregroundStyle(.tertiary).monospacedDigit() }
        }
        .help(product.kind == .cutout ? "Images of the whole sector around the position" : [product.name, product.dates].compactMap { $0 }.joined(separator: "\n"))
    }
}
