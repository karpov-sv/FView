import FITSKit
import SwiftUI

/// Images of a group as the red, the green and the blue of a single one.
extension ViewerModel {
    static let channelNames = ["Red", "Green", "Blue"]
    static let channelColours = [NSColor.systemRed, .systemGreen, .systemBlue]

    /// The images for the three colours, some of which may have none. Empty when images are shown by themselves.
    var assigned: [HDUReference?] {
        guard isCombined, let image, let shown = reference(of: image) else { return [] }
        return assigned(in: images(inGroupOf: shown))
    }

    private func assigned(in group: [HDUReference]) -> [HDUReference?] {
        guard !group.isEmpty else { return [] }
        let chosen = chosenChannels.compactMap { $0 }
        if !chosen.isEmpty, chosen.allSatisfy(group.contains) { return chosenChannels }
        if let foundChannels, foundChannels.group == group { return foundChannels.channels }
        let wavelengths = group.map { hdu in
            files.first { $0.id == hdu.file }.flatMap { Filters.wavelength(header: $0.hdus[hdu.index].header, primary: $0.hdus.first?.header, name: name(inGroup: group, hdu)) }
        }
        let channels = Filters.channels(wavelengths).map { Optional(group[$0]) }
        foundChannels = (group, channels)
        return channels
    }

    /// The same, but empty also while the image shown is none of them, to be seen by itself.
    var channels: [HDUReference?] {
        let assigned = assigned
        guard let image, let shown = reference(of: image) else { return [] }
        return assigned.contains(shown) ? assigned : []
    }

    /// The images of the colours, each of them once.
    var channelImages: [HDUReference] { channels.compactMap { $0 }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }

    /// Those that are read already.
    var combined: [(channel: Int, model: ImageModel)] {
        channels.enumerated().compactMap { i, hdu in hdu.flatMap(known).map { (i, $0) } }
    }

    /// Nil if each has its own.
    var jointStretch: DisplayStretch? { keepsColours && !channels.isEmpty ? combinedStretch : nil }

    /// Whether all the images of the colours have their pixels at the same places.
    var isCombinedAligned: Bool {
        guard let image else { return false }
        let own = layout(of: image)
        return combined.allSatisfy { _, model in
            guard model.width == image.width, model.height == image.height else { return false }
            let its = layout(of: model)
            return its === own || (0...4).allSatisfy { j in
                (0...4).allSatisfy { i in
                    let point = CGPoint(x: Double(model.width * i) / 4, y: Double(model.height * j) / 4), a = own.place(point), b = its.place(point)
                    return hypot(a.x - b.x, a.y - b.y) < 0.1 * own.pixelSize
                }
            }
        }
    }

    /// Called when it is turned on.
    func combine() {
        (isTiled, isBlinking) = (false, false)
        // They have to be over each other
        if matching == .off { matching = image?.sky == nil ? .pixels : .sky }
        let assigned = assigned
        if channels.isEmpty, let first = assigned[safe: 1] ?? assigned.compactMap({ $0 }).first { selection = first }
    }

    func assign(_ hdu: HDUReference?, to channel: Int) {
        var new = assigned
        guard new.indices.contains(channel), new[channel] != hdu else { return }
        let old = new[channel]
        new[channel] = hdu
        guard let left = new.compactMap({ $0 }).first else { return }
        chosenChannels = new
        // The controls would be for one that is not seen
        if old == selection, !new.contains(old) { selection = hdu ?? left }
    }

    /// Of what is plotted for one of the images, which may be in two of the colours.
    static func colour(of hdu: HDUReference, in channels: [HDUReference?]) -> NSColor {
        switch channels.map({ $0 == hdu }) {
        case [true, true, false]: .systemYellow
        case [true, false, true]: .systemPink
        case [false, true, true]: .systemTeal
        case [true, true, true]: .secondaryLabelColor
        case let channels: channelColours[channels.firstIndex(of: true) ?? 0]
        }
    }
}

private extension Array {
    /// Without what is missing.
    subscript<T>(safe i: Int) -> T? where Element == T? { indices.contains(i) ? self[i] : nil }
}

/// Which image each of the colours is, and which of them the controls are for.
struct ChannelBar: View {
    let viewer: ViewerModel

    var body: some View {
        let assigned = viewer.assigned, group = viewer.selection.map(viewer.images(inGroupOf:)) ?? []
        HStack(spacing: 12) {
            ForEach(Array(assigned.enumerated()), id: \.offset) { i, hdu in
                let name = ViewerModel.channelNames[i], isSelected = hdu != nil && hdu == viewer.selection
                HStack(spacing: 4) {
                    Button { if let hdu { viewer.selection = hdu } } label: {
                        HStack(spacing: 4) {
                            Circle().fill(Color(nsColor: ViewerModel.channelColours[i])).frame(width: 8, height: 8)
                            Text(name).fontWeight(isSelected ? .semibold : .regular).foregroundStyle(isSelected ? .primary : .secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(hdu == nil).fixedSize()
                    .help("Adjust the cuts and the stretch of the \(name.lowercased()) image (⌘[ and ⌘] go through them)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    Picker("\(name) Image", selection: Binding(get: { hdu }, set: { viewer.assign($0, to: i) })) {
                        Text("None").tag(HDUReference?.none)
                        Divider()
                        ForEach(group, id: \.self) { Text(viewer.name(inGroup: group, $0)).tag(Optional($0)) }
                    }
                    .labelsHidden().frame(maxWidth: 200)
                }
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
    }
}

/// The values under the pointer in the images of the colours.
struct ChannelValues: View {
    let viewer: ViewerModel

    var body: some View {
        HStack(spacing: 8) {
            ForEach(viewer.combined, id: \.channel) { channel, model in
                HStack(spacing: 3) {
                    Circle().fill(Color(nsColor: ViewerModel.channelColours[channel])).frame(width: 7, height: 7)
                    Text(model.value.isEmpty ? "–" : model.value)
                }
                .accessibilityElement(children: .combine).accessibilityLabel("\(ViewerModel.channelNames[channel]) \(model.value)")
            }
        }
        .padding(.leading, 8)
    }
}

/// Reads the images of the colours, and has them profiled along the cut of the selected one.
struct ChannelReader: View {
    let viewer: ViewerModel

    var body: some View {
        let images = viewer.channelImages
        Color.clear
            .task(id: images) { if !images.isEmpty { await viewer.readTiles(images) } }
            .onChange(of: images.compactMap(viewer.known).map(viewer.profileCut), initial: true) { viewer.shareCuts() }
            .onDisappear { viewer.shareCuts() }
    }
}
