import FITSKit
import SwiftUI

/// Spectra of a group plotted together: the selected one, and the others behind it.
struct Overplot {
    struct Member: Identifiable {
        let id: HDUReference
        let name: String
        let colour: NSColor
        /// With the axis of the selected one. Nil if that makes no sense.
        let plot: Plot?
    }

    /// The selected one as well, in the order of the group.
    let members: [Member]
    let selected: HDUReference
    let isNormalized: Bool
    /// Whether they are one above another, as in the list, and where they are not to cross. Nil for everywhere.
    var isSpread = false
    var range: ClosedRange<Double>?

    static func colour(_ i: Int) -> NSColor {
        let all: [NSColor] = [.controlAccentColor, .systemOrange, .systemGreen, .systemPurple, .systemRed, .systemTeal, .systemBrown, .systemPink]
        return all[i % all.count]
    }

    var own: Member? { members.first { $0.id == selected } }
    var others: [Member] { members.filter { $0.id != selected && $0.plot != nil } }
}

extension ViewerModel {
    /// What to call a member of a group: by its file, unless there are more of the same one.
    func name(inGroup group: [HDUReference], _ hdu: HDUReference) -> String {
        guard let file = files.first(where: { $0.id == hdu.file }) else { return "" }
        let own = file.name(of: file.hdus[hdu.index]), isAlone = group.filter { $0.file == hdu.file }.count == 1
        return isAlone ? title(of: file) : Set(group.map(\.file)).count == 1 ? own : "\(title(of: file)) \(own)"
    }
}

/// The colours of the spectra plotted together. A click goes to one of them.
struct OverplotBar: View {
    @Bindable var viewer: ViewerModel
    let overplot: Overplot
    /// How each is moved, for those that are.
    let shifts: [HDUReference: String]
    @State private var height: CGFloat = 16

    var body: some View {
        HStack(alignment: .top) {
            // A few rows at most, to leave place for the plot
            ScrollView {
                Flow(spacing: 12, rowSpacing: 4) {
                    ForEach(overplot.members) { member in
                        let isSelected = member.id == overplot.selected
                        Button { viewer.selection = member.id } label: {
                            HStack(spacing: 4) {
                                Circle().fill(member.plot == nil ? .clear : Color(nsColor: member.colour)).stroke(.secondary, lineWidth: member.plot == nil ? 1 : 0).frame(width: 7, height: 7)
                                Text(member.name).fontWeight(isSelected ? .semibold : .regular).foregroundStyle(member.plot == nil ? .tertiary : isSelected ? .primary : .secondary)
                                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 220).fixedSize(horizontal: true, vertical: false)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(member.plot == nil ? "\(member.name) cannot be plotted together with the selected one: it has another axis" : member.name + (shifts[member.id].map { " \($0)" } ?? ""))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(height, 76))
            Toggle("Spread", isOn: $viewer.isSpreading)
                .help("Put them one above another, in the order of the list. They are shifted, or multiplied on a logarithmic scale, for those in sight not to cross")
            Toggle("Normalise", isOn: $viewer.isNormalizing)
                .help("Divide each one by its median, where all of them have data. Magnitudes have it subtracted")
        }
    }
}

/// Views one after another, in as many rows as they need.
private struct Flow: Layout {
    let spacing: CGFloat, rowSpacing: CGFloat

    private func place(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { (x, y, row) = (0, y + row + rowSpacing, 0) }
            origins.append(CGPoint(x: x, y: y))
            widest = max(widest, x + size.width)
            row = max(row, size.height)
            x += size.width + spacing
        }
        return (origins, CGSize(width: widest, height: y + row))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { place(subviews, width: proposal.width ?? .infinity).size }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, origin) in zip(subviews, place(subviews, width: bounds.width).origins) {
            view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }
}
