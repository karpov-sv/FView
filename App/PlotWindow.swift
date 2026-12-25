import AppKit
import FITSKit
import SwiftUI

/// A plot in a window of its own, apart from the table or the image it is of.
@MainActor
final class PlotWindowController: NSWindowController, NSWindowDelegate {
    /// Of the window it came from.
    private(set) weak var viewer: ViewerModel?
    let fileName: String
    private let onClose: () -> Void

    init(viewer: ViewerModel, fileName: String, name: String, _ content: some View, onClose: @escaping () -> Void) {
        self.viewer = viewer
        self.fileName = fileName
        self.onClose = onClose
        let controller = NSHostingController(rootView: content)
        controller.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 760, height: 480))
        window.contentMinSize = NSSize(width: 480, height: 240)
        window.center()
        window.title = fileName == name ? name : "\(fileName) – \(name)"
        // The plot itself is not saved
        window.isRestorable = false
        super.init(window: window)
        window.delegate = self
        shouldCascadeWindows = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        onClose()
        // Nothing else may hold it now, and the window is still closing
        DispatchQueue.main.async { withExtendedLifetime(self) {} }
    }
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
