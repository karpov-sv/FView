import AppKit
import FITSKit
import SwiftUI

/// A plot in a window of its own, apart from the table or the image it is of.
@MainActor
final class PlotWindowController: NSWindowController, NSWindowDelegate {
    private let name: String
    private let onClose: () -> Void

    init(_ name: String, _ content: some View, onClose: @escaping () -> Void) {
        self.name = name
        self.onClose = onClose
        let controller = NSHostingController(rootView: content)
        controller.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 760, height: 480))
        window.contentMinSize = NSSize(width: 480, height: 240)
        window.center()
        // Its state would be given to the main window of the document, the plot itself not being saved
        window.isRestorable = false
        super.init(window: window)
        window.delegate = self
        shouldCascadeWindows = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func windowTitle(forDocumentDisplayName displayName: String) -> String { "\(displayName) – \(name)" }

    func windowWillClose(_ notification: Notification) { onClose() }
}

/// Moves a plot to a window of its own, and back.
struct PlotWindowButton: View {
    let isDetached: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: isDetached ? "rectangle.bottomthird.inset.filled" : "macwindow.on.rectangle") }
            .buttonStyle(.borderless)
            .help(isDetached ? "Put the plot back into the main window" : "Show the plot in a window of its own")
            .accessibilityLabel(isDetached ? "Attach Plot" : "Detach Plot")
    }
}
