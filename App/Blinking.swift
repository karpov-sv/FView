import FITSKit
import SwiftUI

/// By what the images of a group are put over each other.
enum Matching: String, CaseIterable {
    /// Each is seen on its own.
    case off
    case sky, pixels

    var title: String {
        switch self {
        case .off: return "Off"
        case .sky: return "Sky"
        case .pixels: return "Pixels"
        }
    }

    var symbol: String {
        switch self {
        case .off: return "square.on.square.dashed"
        case .sky: return "globe"
        case .pixels: return "square.on.square"
        }
    }
}

/// How an image is seen, or all of a group for them to be seen the same.
struct GroupView {
    /// In the layouts, which have the same units.
    var center: CGPoint, scale: CGFloat
    /// The image that is seen whole, if any.
    var fitted: UUID?
}

/// A profile taken along the same place in all the images of a group.
struct GroupCut {
    /// The image where it was drawn, as going back and forth would shift it bit by bit.
    let source: UUID
    /// For each of the images, by its pixels.
    var cuts: [UUID: Cut]
}

extension ViewerModel {
    static let blinkIntervals = [0.1, 0.2, 0.3, 0.5, 1, 2, 5]

    /// Images or spectra to compare, including the selected one. None if there is nothing to compare it to.
    var group: [HDUReference] {
        let group = selection.map(groups.group) ?? []
        return group.count > 1 ? group : []
    }

    /// Goes to another one of the group, and stops the blinking.
    func step(by count: Int) {
        let group = channelImages.isEmpty ? group : channelImages
        guard let selection, let i = group.firstIndex(of: selection) else { return }
        self.selection = group[(i + count + group.count) % group.count]
    }

    /// How the pixels of an image go to the screen.
    func layout(of image: ImageModel) -> ImageLayout {
        matchedLayout(of: image) ?? (isNorthUp ? image.northUp ?? image.plain : image.plain)
    }

    /// Whether the image is over the others by the sky, if it is to be.
    func isMatched(_ image: ImageModel) -> Bool { matching != .sky || image === frame || matchedLayout(of: image) != nil }

    /// The same place of an image in another one, on the screen.
    func carry(_ cut: Cut, from: ImageModel, to: ImageModel) -> Cut {
        let a = layout(of: from), b = layout(of: to), size = a.pixelSize / b.pixelSize
        func moved(_ point: CGPoint) -> CGPoint { a === b ? point : b.imagePoint(a.place(point)) }
        switch cut {
        case .line(var line):
            (line.from, line.to) = (moved(line.from), moved(line.to))
            line.width = min(max(Int((Double(line.width) * size).rounded()), LineCut.widths.lowerBound), LineCut.widths.upperBound)
            return .line(line)
        case .radial(var aperture):
            aperture.center = moved(aperture.center)
            aperture.radius = min(max(aperture.radius * size, Aperture.radii.lowerBound), Aperture.radii.upperBound)
            aperture.reach *= size
            return .radial(aperture)
        }
    }
}

/// Over the list of the files, for going through a group.
struct BlinkBar: View {
    @Bindable var viewer: ViewerModel

    /// There may be nothing to go to now, but the list is not to move for that.
    static func isNeeded(_ viewer: ViewerModel) -> Bool { viewer.groups.count > 1 }

    var body: some View {
        HStack(spacing: 2) {
            Button { viewer.step(by: -1) } label: { Image(systemName: "chevron.left") }
                .help("Previous in the group (⌘[)").accessibilityLabel("Previous in Group")
            Toggle(isOn: $viewer.isBlinking) { Image(systemName: viewer.isBlinking ? "pause.fill" : "play.fill").frame(width: 12) }
                .toggleStyle(.button)
                .help("Blink: show the group one after another (⌘B). Those in it have filled circles in the list: click them to change that")
                .accessibilityLabel("Blink")
            Button { viewer.step(by: 1) } label: { Image(systemName: "chevron.right") }
                .help("Next in the group (⌘])").accessibilityLabel("Next in Group")
            Toggle(isOn: $viewer.isTiled) { Image(systemName: "square.grid.2x2") }
                .toggleStyle(.button).disabled(viewer.image == nil)
                .help("Tile: show the images of the group side by side (⌘T). With Match on they move together").accessibilityLabel("Tile")
            Toggle(isOn: $viewer.isCombined) { Text("RGB").font(.caption2.weight(.semibold)).fixedSize() }
                .toggleStyle(.button).disabled(viewer.image == nil)
                .help("RGB: show three images of the group as a single one, in colour (⌥⌘R)").accessibilityLabel("RGB")
            Spacer(minLength: 0)
            Picker("Every", selection: $viewer.blinkInterval) {
                BlinkChoices()
            }
            .labelsHidden()
            .fixedSize()
            .help("How long to show each one when blinking")
        }
        .controlSize(.small)
        .disabled(viewer.group.isEmpty)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }
}

struct BlinkChoices: View {
    var body: some View { ForEach(ViewerModel.blinkIntervals, id: \.self) { Text("\($0.formatted()) s").tag($0) } }
}

/// What the images of a group are matched by.
struct MatchMenu: View {
    @Bindable var viewer: ViewerModel

    var body: some View {
        Menu {
            Picker("Match", selection: $viewer.matching) {
                ForEach(Matching.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Use These Cuts and Colours for the Group") { viewer.shareDisplay() }.disabled(viewer.group.isEmpty)
        } label: {
            Label("Match", systemImage: viewer.matching.symbol).labelStyle(.iconOnly)
        }
        .fixedSize()
        .help("Match: \(viewer.matching.title). What is to be at the same place of the screen in all the images of a group. By the sky, they are turned and scaled as the one shown when this is chosen; when off, each is seen on its own")
    }
}
