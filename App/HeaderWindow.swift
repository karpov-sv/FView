import AppKit
import FITSKit
import SwiftUI

/// The header of an HDU in a window of its own, which stays with it whatever is selected, for headers to be compared.
@MainActor
final class HeaderWindowController: NSWindowController, NSWindowDelegate {
    private static var all: [HDUReference: HeaderWindowController] = [:]
    private static let frameName = "Header"
    /// Where the next one goes, not to cover the others.
    private static var corner = NSPoint.zero

    private let reference: HDUReference

    /// The one that is there already comes to the front.
    static func show(_ hdu: FITSHDU, of file: OpenFile) {
        let reference = file.reference(hdu.index), controller = all[reference] ?? HeaderWindowController(hdu, of: file)
        all[reference] = controller
        controller.showWindow(nil)
    }

    static func close(of file: OpenFile) {
        for (reference, controller) in all where reference.file == file.id { controller.close() }
    }

    private init(_ hdu: FITSHDU, of file: OpenFile) {
        reference = file.reference(hdu.index)
        let controller = NSHostingController(rootView: HeaderPane(hdu: hdu, isConverted: file.isConverted))
        controller.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 680, height: 640))
        window.contentMinSize = NSSize(width: 360, height: 240)
        window.center()
        // As the last one was left
        window.setFrameUsingName(Self.frameName)
        Self.corner = window.cascadeTopLeft(from: Self.all.isEmpty ? .zero : Self.corner)
        window.title = file.isConverted && file.listed.count == 1 ? file.name : "\(file.name) – \(file.title(of: hdu))"
        window.isRestorable = false
        super.init(window: window)
        window.delegate = self
        shouldCascadeWindows = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowDidEndLiveResize(_ notification: Notification) { window?.saveFrame(usingName: Self.frameName) }

    func windowWillClose(_ notification: Notification) {
        // The window is still closing
        DispatchQueue.main.async { withExtendedLifetime(self) {} }
        Self.all[reference] = nil
    }
}

/// The records as they are in the file. Files of other formats have only their columns.
private struct HeaderPane: View {
    let hdu: FITSHDU
    let isConverted: Bool
    @State private var search = ""

    var body: some View {
        if isConverted { ColumnsView(hdu: hdu) } else {
            VStack(spacing: 0) {
                TextField("Search the header", text: $search).textFieldStyle(.roundedBorder).padding(8)
                Divider()
                HeaderText(text: hdu.header.cards.filter { $0.contains(search) }.flatMap { [$0.raw] + $0.continuations }.joined(separator: "\n"))
            }
        }
    }
}

/// To be selected and copied over any number of lines.
private struct HeaderText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView(), view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isRichText = false
        view.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .regular)
        view.textContainerInset = NSSize(width: 4, height: 6)
        // The records stay whole in a narrow window
        scroll.hasHorizontalScroller = true
        view.isHorizontallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.textStorage?.setAttributedString(Self.coloured(text, font: view.font))
        view.scroll(.zero)
    }

    private static func coloured(_ text: String, font: NSFont?) -> NSAttributedString {
        let all = NSMutableAttributedString(string: text, attributes: [.foregroundColor: NSColor.labelColor, .font: font ?? .monospacedSystemFont(ofSize: 12, weight: .regular)])
        var start = 0
        for line in text.components(separatedBy: "\n") {
            for (part, range) in HeaderSyntax.parts(of: line) {
                var place = NSRange(range, in: line)
                place.location += start
                all.addAttribute(.foregroundColor, value: part.color, range: place)
            }
            start += line.utf16.count + 1
        }
        return all
    }
}

extension HeaderSyntax.Part {
    var color: NSColor {
        switch self {
        case .keyword: .headerKeyword
        case .commentaryKeyword, .sign: .secondaryLabelColor
        case .value: .labelColor
        case .comment: .headerComment
        }
    }
}

extension NSColor {
    static let headerKeyword = shade(light: (0.04, 0.35, 0.80), dark: (0.45, 0.70, 1))
    static let headerComment = shade(light: (0, 0.44, 0.50), dark: (0.40, 0.80, 0.86))

    private static func shade(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> NSColor {
        NSColor(name: nil) { appearance in
            let (red, green, blue) = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        }
    }
}
