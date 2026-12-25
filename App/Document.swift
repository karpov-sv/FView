import AppKit
import FITSKit
import SwiftUI

/// Opens the documents of the last time only if that is chosen in the settings.
final class DocumentController: NSDocumentController {
    /// Whether any other was asked for.
    private(set) var hasOpened = false

    override func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
        hasOpened = true
        super.openDocument(withContentsOf: url, display: display, completionHandler: completionHandler)
    }

    override func reopenDocument(for url: URL?, withContentsOf contents: URL, display: Bool,
                                 completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
        guard AppSettings.shared.reopensWindows else { return completionHandler(nil, false, CocoaError(.userCancelled)) }
        super.reopenDocument(for: url, withContentsOf: contents, display: display, completionHandler: completionHandler)
    }
}

@objc(Document)
final class Document: NSDocument {
    private var file: FITSFile?
    private(set) var viewer: ViewerModel?

    override class var autosavesInPlace: Bool { false }

    /// Tables of text may take seconds.
    override class func canConcurrentlyReadDocuments(ofType typeName: String) -> Bool { true }

    override func read(from url: URL, ofType typeName: String) throws {
        file = try FITSFile(url: url)
    }

    /// Shows a file that is only in the memory.
    static func show(_ file: FITSFile, name: String) {
        let document = Document()
        document.file = file
        document.displayName = name
        NSDocumentController.shared.addDocument(document)
        document.makeWindowControllers()
        // There would be nothing to open next time
        document.windowControllers.forEach { $0.window?.isRestorable = false }
        document.showWindows()
    }

    override func makeWindowControllers() {
        guard let file else { return }
        let model = ViewerModel(file: file, name: displayName), main = DocumentWindowController(model: model)
        viewer = model
        OpenFiles.shared.viewers.append(model)
        // And the windows of the plots with it
        main.shouldCloseDocument = true
        addWindowController(main)
        model.addWindow = { [weak self] controller in
            self?.addWindowController(controller)
            controller.showWindow(nil)
        }
    }

    override func close() {
        OpenFiles.shared.viewers.removeAll { $0 === viewer }
        super.close()
    }
}

/// The HDUs on the left, the data in the middle and the header, or the columns, on the right.
@MainActor
final class DocumentWindowController: NSWindowController, NSToolbarDelegate, NSMenuItemValidation {
    private let model: ViewerModel
    private var inspection: NSKeyValueObservation?
    var viewer: ViewerModel { model }

    init(model: ViewerModel) {
        self.model = model
        let split = NSSplitViewController()
        func controller(_ view: some View) -> NSViewController {
            let controller = NSHostingController(rootView: view)
            // The window is to decide on the sizes, not the content
            controller.sizingOptions = []
            return controller
        }
        let sidebar = NSSplitViewItem(sidebarWithViewController: controller(SidebarView(model: model)))
        sidebar.minimumThickness = 160
        sidebar.maximumThickness = 320
        let content = NSSplitViewItem(viewController: controller(ContentView(model: model)))
        content.minimumThickness = 400
        let inspector = NSSplitViewItem(inspectorWithViewController: controller(InspectorView(model: model)))
        inspector.minimumThickness = 280
        inspector.maximumThickness = 800
        inspector.isCollapsed = !AppSettings.shared.showsInspector
        [sidebar, content, inspector].forEach(split.addSplitViewItem)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1200, height: 760))
        window.center()
        super.init(window: window)
        shouldCascadeWindows = true
        inspection = inspector.observe(\.isCollapsed, options: .initial) { [weak model] item, _ in
            MainActor.assumeIsolated { model?.showsInspector = !item.isCollapsed }
        }

        let toolbar = NSToolbar(identifier: "Document")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, .inspectorTrackingSeparator, .flexibleSpace, .toggleInspector]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    /// Without this method the toolbar stays empty, even though the system makes all the items itself.
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? { nil }

    // MARK: Zoom

    @objc func zoomImageIn(_ sender: Any?) { model.canvas?.zoom(by: 2) }
    @objc func zoomImageOut(_ sender: Any?) { model.canvas?.zoom(by: 0.5) }
    @objc func zoomImageToFit(_ sender: Any?) { model.canvas?.zoomToFit() }
    @objc func zoomImageToActualPixels(_ sender: Any?) { model.canvas?.zoomToActualPixels() }

    @objc func togglePanner(_ sender: Any?) { model.showsPanner.toggle() }
    @objc func toggleNorthUp(_ sender: Any?) { model.isNorthUp.toggle() }
    @objc func toggleSkyGrid(_ sender: Any?) { model.showsGrid.toggle() }
    @objc func toggleCompass(_ sender: Any?) { model.showsCompass.toggle() }

    // MARK: Catalogues

    @objc func markCatalogue(_ sender: NSMenuItem) { (sender.representedObject as? () -> Void)?() }
    @objc func markCatalogueFromFile(_ sender: Any?) { model.markFromFile() }
    @objc func removeCatalogue(_ sender: Any?) { model.catalogue = nil }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(removeCatalogue(_:)), model.catalogue == nil { return false }
        if item.action == #selector(togglePanner(_:)) { item.state = model.showsPanner ? .on : .off }
        if item.action == #selector(toggleNorthUp(_:)) {
            item.state = model.isNorthUp ? .on : .off
            return model.canvas != nil && model.image?.northUp != nil
        }
        if item.action == #selector(toggleSkyGrid(_:)) || item.action == #selector(toggleCompass(_:)) {
            item.state = (item.action == #selector(toggleSkyGrid(_:)) ? model.showsGrid : model.showsCompass) ? .on : .off
            return model.canvas != nil && model.image?.sky != nil
        }
        return model.canvas != nil
    }
}
