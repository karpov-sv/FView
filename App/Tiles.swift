import FITSKit
import SwiftUI

extension ViewerModel {
    /// The images side by side now. Empty when there is one only.
    var tiles: [HDUReference] {
        // Of the image shown, as the one selected may still be on its way
        guard isTiled, let image, let shown = reference(of: image) else { return [] }
        return images(inGroupOf: shown)
    }

    /// The group of an image, without what is seen as spectra. Empty when it is alone.
    func images(inGroupOf shown: HDUReference) -> [HDUReference] {
        let group = groups.group(of: shown).filter { hdu in
            files.first { $0.id == hdu.file }.map { ($0.knownPlot(of: $0.hdus[hdu.index]) ?? nil) == nil } ?? false
        }
        return group.count > 1 ? group : []
    }

    /// The usual shape of the images, whichever is selected, for them not to be moved by a click.
    func aspect(of tiles: [HDUReference]) -> CGFloat {
        let logs = tiles.compactMap { hdu -> Double? in
            guard let file = files.first(where: { $0.id == hdu.file }), case .image(let axes, _) = file.hdus[hdu.index].content, axes.count > 1 else { return nil }
            return log(Double(axes[0]) / Double(axes[1]))
        }
        return exp(logs.reduce(0, +) / Double(max(logs.count, 1)))
    }

    /// Whether what is done to one of the images is done to all of them.
    var isTiledTogether: Bool { matching != .off && !tiles.isEmpty }

    /// The images that have the same cut, being side by side or making a colour one.
    var together: [HDUReference] { isTiledTogether ? tiles : channelImages }

    /// Whether an image has the cut of the selected one, and not its own.
    private func isSharing(_ model: ImageModel) -> Bool {
        guard let image, image !== model, !together.isEmpty else { return false }
        return !image.isPlotDetached && !model.isPlotDetached
    }

    /// The cut of the selected image at the same place of another one. Nil if that has its own.
    private func sharedCut(on model: ImageModel) -> Cut? {
        guard isSharing(model), let image else { return nil }
        return (image.centeredAperture.map(Cut.radial) ?? image.cut).map { carry($0, from: image, to: model) }
    }

    /// What is to be drawn over an image.
    func shownCut(on model: ImageModel) -> (line: LineCut?, aperture: Aperture?) {
        guard isSharing(model) else { return (model.cut?.line, model.centeredAperture) }
        let cut = sharedCut(on: model)
        // Around the same source as found in this one
        if case .radial(var aperture, let profile)? = model.sharedProfile, aperture == cut?.aperture {
            aperture.center = profile.center
            return (nil, aperture)
        }
        return (cut?.line, cut?.aperture)
    }

    /// What the images side by side are to have profiles of.
    func profileCut(on model: ImageModel) -> Cut? { isOverplottingProfiles ? sharedCut(on: model) : nil }

    /// Images plotted together with the selected one, itself included, by their places among the tiles, or as the colours that they are.
    var overplotted: [(name: String, colour: NSColor, model: ImageModel)] {
        let together = together, channels = channels
        guard isOverplottingProfiles, let image, image.cut != nil, !together.isEmpty, !image.isPlotDetached else { return [] }
        return together.enumerated().compactMap { i, hdu in
            known(hdu).flatMap { $0 === image || isSharing($0) ? (name(inGroup: together, hdu), channels.isEmpty ? Overplot.colour(i) : Self.colour(of: hdu, in: channels), $0) : nil }
        }
    }
}

extension ViewerModel {
    /// All the images side by side as they are in the window, with their names.
    func tilesPicture() async -> CGImage? {
        let tiles = tiles, overplotted = overplotted
        let canvases = canvases.allObjects.filter { canvas in canvas.window != nil && !canvas.bounds.isEmpty && canvas.tile.map(tiles.contains) == true }
        guard let first = canvases.first, let scale = first.window?.backingScaleFactor else { return nil }
        let frames = canvases.map { $0.convert($0.bounds, to: nil) }, whole = frames.dropFirst().reduce(frames[0]) { $0.union($1) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int((whole.width * scale).rounded()), height: Int((whole.height * scale).rounded()), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        func draw(_ body: () -> Void) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            first.effectiveAppearance.performAsCurrentDrawingAppearance(body)
            NSGraphicsContext.restoreGraphicsState()
        }
        draw {
            NSColor.windowBackgroundColor.setFill()
            CGRect(origin: .zero, size: whole.size).fill()
        }
        for (canvas, frame) in zip(canvases, frames) {
            // At whole pixels, for the image to stay as it is
            let corner = CGPoint(x: ((frame.minX - whole.minX) * scale).rounded() / scale, y: ((frame.minY - whole.minY) * scale).rounded() / scale)
            if let picture = await canvas.picture(isCropped: false) {
                context.draw(picture, in: CGRect(x: corner.x, y: corner.y, width: CGFloat(picture.width) / scale, height: CGFloat(picture.height) / scale))
            }
            guard let hdu = canvas.tile, let model = known(hdu) else { continue }
            let colour = overplotted.first { $0.model === model }?.colour
            let caption = name(inGroup: tiles, hdu) + (colour.flatMap { _ in TileCaption.width(of: model) }.map { "  " + $0 } ?? "")
            draw {
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingMiddle
                let text = NSAttributedString(string: caption, attributes: [.font: NSFont.preferredFont(forTextStyle: .caption1), .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
                let dot: CGFloat = colour == nil ? 0 : 13, size = text.size(), width = min(ceil(size.width), max(frame.width - 24 - dot, 0))
                let box = CGRect(x: corner.x + 6, y: corner.y + frame.height - 6 - ceil(size.height) - 4, width: width + dot + 12, height: ceil(size.height) + 4)
                NSColor.windowBackgroundColor.withAlphaComponent(0.8).setFill()
                NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
                if let colour {
                    colour.setFill()
                    NSBezierPath(ovalIn: CGRect(x: box.minX + 6, y: box.midY - 3.5, width: 7, height: 7)).fill()
                }
                text.draw(with: CGRect(x: box.minX + 6 + dot, y: box.minY + 2, width: width, height: ceil(size.height)), options: .usesLineFragmentOrigin)
            }
        }
        return context.makeImage()
    }
}

/// The images of a group side by side. The one clicked is what the controls are for.
struct TileGrid: View {
    let viewer: ViewerModel
    let tiles: [HDUReference]

    var body: some View {
        let images = tiles.compactMap(viewer.known), cuts = images.map(viewer.profileCut), overplotted = viewer.overplotted
        TileLayout(aspect: viewer.aspect(of: tiles)) {
            ForEach(tiles, id: \.self) { hdu in
                let model = viewer.known(hdu), isSelected = model != nil && model === viewer.image
                ZStack {
                    Color(nsColor: .windowBackgroundColor)
                    if let model { ImageCanvasView(viewer: viewer, model: model) }
                    if model?.isReady != true { ProgressView().controlSize(.small) }
                    if let problem = model?.problem, model?.overview == nil { Text(problem).font(.callout).foregroundStyle(.secondary).padding() }
                }
                .overlay(alignment: .topLeading) { TileCaption(viewer: viewer, name: viewer.name(inGroup: tiles, hdu), model: model, colour: overplotted.first { $0.model === model }?.colour) }
                .overlay { if isSelected { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false) } }
                .clipped()
                .accessibilityElement(children: .contain)
                .accessibilityLabel(viewer.name(inGroup: tiles, hdu))
            }
        }
        .background(Color(nsColor: .separatorColor))
        .task(id: tiles) { await viewer.readTiles(tiles) }
        .onChange(of: images.map(\.id) + [viewer.catalogue.map { $0.id }].compactMap { $0 }, initial: true) { viewer.catalogue?.alongside = images }
        .onChange(of: cuts, initial: true) { for (image, cut) in zip(images, cuts) { image.sharedCut = cut } }
        .onDisappear {
            for image in images { image.sharedCut = nil }
            viewer.catalogue?.alongside = []
            viewer.pointed = nil
        }
    }
}

/// The name of an image, its value at the pointer, and the width of the source in the circle.
private struct TileCaption: View {
    let viewer: ViewerModel
    let name: String
    let model: ImageModel?
    /// Of its profile, if it is plotted with the others.
    let colour: NSColor?

    var body: some View {
        HStack(spacing: 6) {
            if let colour { Circle().fill(Color(nsColor: colour)).frame(width: 7, height: 7) }
            Text(name).lineLimit(1).truncationMode(.middle)
            if let model {
                if !viewer.isMatched(model) { Text("by pixels").foregroundStyle(.secondary) }
                if colour != nil, let width = Self.width(of: model) { Text(width).monospacedDigit().lineLimit(1).layoutPriority(1) }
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

    static func width(of model: ImageModel) -> String? {
        guard case .radial(_, let profile)? = model.sharedProfile ?? model.profile, let fit = profile.fit else { return nil }
        // On the sky, if known, for those with other pixels to be compared
        return "FWHM " + (model.pixelScale(at: profile.center).map { ProfilePane.text(angle: $0 * fit.fwhm) } ?? String(format: "%.2f px", fit.fwhm))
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
