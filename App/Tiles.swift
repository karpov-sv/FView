import FITSKit
import SwiftUI

extension ViewerModel {
    /// The images side by side now. Empty when there is one only.
    var tiles: [HDUReference] {
        // Of the image shown, as the one selected may still be on its way
        guard isTiled, let image, let shown = reference(of: image) else { return [] }
        let group = groups.group(of: shown).filter { hdu in
            // Seen as spectra
            files.first { $0.id == hdu.file }.map { ($0.knownPlot(of: $0.hdus[hdu.index]) ?? nil) == nil } ?? false
        }
        return group.count > 1 ? group : []
    }

    /// Whether what is done to one of the images is done to all of them.
    var isTiledTogether: Bool { matching != .off && !tiles.isEmpty }

    /// What is to be drawn over an image: its own cut, or that of the selected one at the same place.
    func shownCut(on model: ImageModel) -> (line: LineCut?, aperture: Aperture?) {
        guard let image, image !== model, isTiledTogether, !image.isPlotDetached, !model.isPlotDetached else { return (model.cut?.line, model.centeredAperture) }
        let cut = (image.centeredAperture.map(Cut.radial) ?? image.cut).map { carry($0, from: image, to: model) }
        return (cut?.line, cut?.aperture)
    }
}

/// The images of a group side by side. The one clicked is what the controls are for.
struct TileGrid: View {
    let viewer: ViewerModel
    let tiles: [HDUReference]

    var body: some View {
        let extent = viewer.image.map { viewer.layout(of: $0).extent } ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let images = tiles.compactMap(viewer.known)
        TileLayout(aspect: extent.width / extent.height) {
            ForEach(tiles, id: \.self) { hdu in
                let model = viewer.known(hdu), isSelected = model != nil && model === viewer.image
                ZStack {
                    Color(nsColor: .windowBackgroundColor)
                    if let model { ImageCanvasView(viewer: viewer, model: model) }
                    if model?.isReady != true { ProgressView().controlSize(.small) }
                    if let problem = model?.problem, model?.overview == nil { Text(problem).font(.callout).foregroundStyle(.secondary).padding() }
                }
                .overlay(alignment: .topLeading) { TileCaption(viewer: viewer, name: viewer.name(inGroup: tiles, hdu), model: model) }
                .overlay { if isSelected { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false) } }
                .clipped()
                .accessibilityElement(children: .contain)
                .accessibilityLabel(viewer.name(inGroup: tiles, hdu))
            }
        }
        .background(Color(nsColor: .separatorColor))
        .task(id: tiles) { await viewer.readTiles(tiles) }
        .onChange(of: images.map(\.id) + [viewer.catalogue.map { $0.id }].compactMap { $0 }, initial: true) { viewer.catalogue?.alongside = images }
        .onDisappear {
            viewer.catalogue?.alongside = []
            viewer.pointed = nil
        }
    }
}

/// The name of an image, and its value at the pointer.
private struct TileCaption: View {
    let viewer: ViewerModel
    let name: String
    let model: ImageModel?

    var body: some View {
        HStack(spacing: 6) {
            Text(name).lineLimit(1).truncationMode(.middle)
            if let model {
                if !viewer.isMatched(model) { Text("by pixels").foregroundStyle(.secondary) }
                if !model.value.isEmpty { Text(model.value).monospacedDigit().lineLimit(1).layoutPriority(1) }
            }
        }
        .font(.caption)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
        .padding(6)
        .allowsHitTesting(false)
    }
}

private struct TileLayout: Layout {
    let aspect: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, Tiling.frames(subviews.count, in: bounds.size, aspect: aspect, gap: 1)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }
}
