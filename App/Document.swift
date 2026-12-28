import AppKit
import FITSKit
import SwiftUI

/// Decides which window a file goes to. Opens those of the last time only if that is chosen in the settings.
final class DocumentController: NSDocumentController {
    /// Where files opened together are to go.
    @MainActor
    final class Place {
        /// Nil for a new window, until there is one.
        weak var window: DocumentWindowController?
        init(_ window: DocumentWindowController? = nil) { self.window = window }
    }

    /// Whether any other was asked for.
    private(set) var hasOpened = false
    /// Of the files being opened, unless it is up to the settings.
    @MainActor private var places: [URL: Place] = [:]

    override func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
        hasOpened = true
        super.openDocument(withContentsOf: url, display: display, completionHandler: completionHandler)
    }

    override func reopenDocument(for url: URL?, withContentsOf contents: URL, display: Bool,
                                 completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
        guard AppSettings.shared.reopensWindows else { return completionHandler(nil, false, CocoaError(.userCancelled)) }
        // Each window by itself. It then opens the other files it had
        places[contents.standardizedFileURL] = Place()
        super.reopenDocument(for: url, withContentsOf: contents, display: display, completionHandler: completionHandler)
    }

    // MARK: Offering to open a file

    private var isOffering = false
    /// The panel shown by itself, and not asked for.
    private weak var offered: NSOpenPanel?

    /// Asks what to open, when there is nothing else to show.
    func offer() {
        isOffering = true
        openDocument(nil)
    }

    /// Something else was chosen instead.
    func withdrawOffer() {
        offered?.cancel(nil)
        offered = nil
    }

    override func beginOpenPanel(_ openPanel: NSOpenPanel, forTypes inTypes: [String]?, completionHandler: @escaping (Int) -> Void) {
        if isOffering { (offered, isOffering) = (openPanel, false) }
        super.beginOpenPanel(openPanel, forTypes: inTypes) { [weak self] answer in
            if self?.offered === openPanel { self?.offered = nil }
            completionHandler(answer)
        }
    }

    // MARK: Windows

    /// - Parameter isQuiet: Whether to leave out those that cannot be opened without a word.
    @MainActor
    func open(_ urls: [URL], in place: Place, isQuiet: Bool = false, then: (() -> Void)? = nil) {
        var left = urls.count
        for url in urls {
            places[url.standardizedFileURL] = place
            openDocument(withContentsOf: url, display: true) { [weak self] document, wasOpen, error in
                self?.places[url.standardizedFileURL] = nil
                if let error, !isQuiet { NSApp.presentError(error) }
                if wasOpen, let document = document as? Document, let window = document.window {
                    // It may have the window for itself already
                    if window !== place.window, place.window != nil || window.documents.count > 1 { document.move(to: place.window) }
                    place.window = document.window
                }
                left -= 1
                if left == 0 { then?() }
            }
        }
    }

    /// Gives a file that was just opened its window.
    @MainActor
    fileprivate func place(_ document: Document) {
        withdrawOffer()
        let place = document.fileURL.flatMap { places.removeValue(forKey: $0.standardizedFileURL) }
        let window = document.wanted ?? (place == nil && AppSettings.shared.opensTogether ? DocumentWindowController.all.first : place?.window)
        if let window { window.add(document) } else { _ = DocumentWindowController(document) }
        place?.window = document.window
    }
}

/// A file. Its window may be shared with others, and AppKit is told that it is of the current one only.
@objc(Document)
final class Document: NSDocument {
    private var opened: FITSFile?
    private var origin: TableOrigin?
    private(set) var file: OpenFile?
    fileprivate(set) weak var window: DocumentWindowController?
    /// The one to go to, if it is not up to the settings.
    fileprivate weak var wanted: DocumentWindowController?
    /// Whether it is only added to the files there, for what is shown to stay.
    fileprivate var staysBehind = false
    var viewer: ViewerModel? { window?.viewer }

    override class var autosavesInPlace: Bool { false }

    /// Tables of text may take seconds.
    override class func canConcurrentlyReadDocuments(ofType typeName: String) -> Bool { true }

    override func read(from url: URL, ofType typeName: String) throws {
        opened = try FITSFile(url: url)
    }

    /// Shows a file that is only in the memory.
    /// - Parameter ready: Called before it is shown.
    static func show(_ file: FITSFile, name: String, origin: TableOrigin? = nil, in window: DocumentWindowController? = nil, staysBehind: Bool = false, ready: ((OpenFile) -> Void)? = nil) {
        let document = Document()
        document.wanted = window
        document.staysBehind = staysBehind && window != nil
        document.opened = file
        document.origin = origin
        document.displayName = name
        NSDocumentController.shared.addDocument(document)
        document.makeWindowControllers()
        if let file = document.file { ready?(file) }
        if !staysBehind || window == nil { document.showWindows() }
    }

    /// That of an open file.
    static func of(_ file: OpenFile) -> Document? { NSDocumentController.shared.documents.lazy.compactMap { $0 as? Document }.first { $0.file === file } }

    /// Takes the file out of its window, and closes it.
    func leave() {
        window?.release(self)
        close()
    }

    override func makeWindowControllers() {
        guard file == nil, let opened else { return }
        let file = OpenFile(opened, name: displayName, origin: origin)
        self.file = file
        OpenFiles.shared.files.append(file)
        (NSDocumentController.shared as? DocumentController)?.place(self)
    }

    /// Also when it is opened once more.
    override func showWindows() {
        guard let window, let file else { return }
        window.viewer.select(file)
        window.showWindow(nil)
        window.becomeFirst()
    }

    /// Together with the tables made of it.
    /// - Parameter other: Nil for a new one.
    func move(to other: DocumentWindowController?) {
        let before = window, parts = window?.parts(of: self) ?? []
        // It has one already, or is there
        if other == nil ? before?.documents.count == parts.count + 1 : other === before { return showWindows() }
        parts.forEach { before?.release($0) }
        before?.release(self)
        if let other { other.add(self) } else { _ = DocumentWindowController(self) }
        for part in parts {
            part.staysBehind = true
            window?.add(part)
        }
        showWindows()
    }

    override func close() {
        OpenFiles.shared.files.removeAll { $0 === file }
        file.map(HeaderWindowController.close)
        super.close()
    }
}

/// A window with one or more files: the HDUs on the left, the data in the middle and the inspector on the right.
@MainActor
final class DocumentWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    /// Those there are, the last used one first.
    private(set) static var all: [DocumentWindowController] = []

    private(set) var documents: [Document]
    private let model: ViewerModel
    private var inspection: NSKeyValueObservation?
    /// Its size then is not one to remember.
    private var isFullScreen = false
    var viewer: ViewerModel { model }

    /// The document has to have its file already.
    init(_ first: Document) {
        let model = ViewerModel(file: first.file!)
        self.model = model
        documents = [first]
        let split = NSSplitViewController()
        func controller(_ view: some View) -> NSViewController {
            let controller = NSHostingController(rootView: view)
            // The window is to decide on the sizes, not the content
            controller.sizingOptions = []
            return controller
        }
        let sidebar = NSSplitViewItem(sidebarWithViewController: controller(SidebarView(model: model)))
        sidebar.minimumThickness = 190
        sidebar.maximumThickness = 320
        let content = NSSplitViewItem(viewController: controller(ContentView(model: model)))
        content.minimumThickness = 400
        let inspector = NSSplitViewItem(inspectorWithViewController: controller(InspectorView(model: model)))
        inspector.minimumThickness = 280
        inspector.maximumThickness = 800
        [sidebar, content, inspector].forEach(split.addSplitViewItem)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.contentViewController = split
        // As the last one was left, if it still fits
        let known = AppSettings.shared.windowSize ?? NSSize(width: 1200, height: 760), most = NSScreen.main?.visibleFrame.size ?? known
        window.setContentSize(NSSize(width: min(known.width, most.width), height: min(known.height, most.height)))
        window.center()
        // The widths of the panes, and which are open
        split.splitView.autosaveName = "Document"
        // Only after that: opened later, it would take most of the window if it was hidden when its width was set
        inspector.isCollapsed = !AppSettings.shared.showsInspector
        super.init(window: window)
        shouldCascadeWindows = true
        inspection = inspector.observe(\.isCollapsed, options: .initial) { [weak model] item, _ in
            MainActor.assumeIsolated {
                model?.showsInspector = !item.isCollapsed
                AppSettings.shared.showsInspector = !item.isCollapsed
            }
        }

        let toolbar = NSToolbar(identifier: "Document")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.delegate = self
        // There would be nothing to open next time
        window.isRestorable = first.fileURL != nil

        shouldCloseDocument = true
        first.window = self
        first.addWindowController(self)
        Self.all.insert(self, at: 0)
        model.onFileChange = { [weak self] in self?.follow() }
        model.openHere = { [weak self] in (NSDocumentController.shared as? DocumentController)?.open($0, in: .init(self)) }
        model.close = { [weak self] in self?.close($0) }
        model.moveToNewWindow = { [weak self] file, corner in
            guard let document = self?.documents.first(where: { $0.file === file }) else { return }
            document.move(to: nil)
            if let corner { document.window?.window?.setFrameTopLeftPoint(corner) }
        }
        model.moveHere = { [weak self] in self?.take($0, at: $1) }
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

    // MARK: Files

    func add(_ document: Document) {
        guard let file = document.file else { return }
        documents.append(document)
        document.window = self
        model.add(file, isSelected: !document.staysBehind)
        followOrder()
        document.staysBehind = false
        invalidateRestorableState()
    }

    /// The tables made of a file that are here.
    fileprivate func parts(of document: Document) -> [Document] { documents.filter { $0.file.flatMap(model.origin) === document.file } }

    /// The model keeps those made of a file after it.
    private func followOrder() { documents = model.files.compactMap { file in documents.first { $0.file === file } } }

    /// Moves a file to a place in the list, maybe from another window.
    private func take(_ file: OpenFile, at index: Int) {
        guard let document = NSDocumentController.shared.documents.lazy.compactMap({ $0 as? Document }).first(where: { $0.file === file }) else { return }
        // Those after it stay so
        let next = documents.dropFirst(index).first { $0 !== document && $0.file.flatMap(model.origin) !== file }
        if document.window !== self { document.move(to: self) }
        documents.removeAll { $0 === document }
        documents.insert(document, at: next.flatMap { next in documents.firstIndex { $0 === next } } ?? documents.count)
        model.arrange(documents.compactMap(\.file))
        followOrder()
        invalidateRestorableState()
    }

    /// Lets go of a file without closing it.
    fileprivate func release(_ document: Document) {
        document.window = nil
        if documents.count > 1, let file = document.file {
            documents.removeAll { $0 === document }
            model.remove(file)
            invalidateRestorableState()
        } else {
            document.file.map(model.closePlotWindows)
            document.removeWindowController(self)
            documents = []
            close()
        }
    }

    private func close(_ file: OpenFile) {
        guard let document = documents.first(where: { $0.file === file }) else { return }
        let parts = parts(of: document)
        if documents.count == parts.count + 1 {
            window?.performClose(nil)
        } else {
            (parts + [document]).forEach { $0.leave() }
        }
    }

    /// Makes the window that of the current file, for its name to be in the title.
    private func follow() {
        guard let document = documents.first(where: { $0.file === model.current }), document !== self.document else { return }
        (self.document as? NSDocument)?.removeWindowController(self)
        document.addWindowController(self)
        window?.isRestorable = document.fileURL != nil
        invalidateRestorableState()
    }

    @objc func closeFile(_ sender: Any?) { close(model.current) }
    @objc func moveFileToNewWindow(_ sender: Any?) { model.moveToNewWindow?(model.current, nil) }

    func windowDidBecomeMain(_ notification: Notification) { becomeFirst() }

    /// The one that the next files go to.
    fileprivate func becomeFirst() {
        Self.all.removeAll { $0 === self }
        Self.all.insert(self, at: 0)
    }

    func windowDidResize(_ notification: Notification) {
        guard let window, !isFullScreen else { return }
        AppSettings.shared.windowSize = window.contentRect(forFrameRect: window.frame).size
    }

    func windowWillEnterFullScreen(_ notification: Notification) { isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { isFullScreen = false }

    func windowWillClose(_ notification: Notification) {
        Self.all.removeAll { $0 === self }
        model.isBlinking = false
        documents.compactMap(\.file).forEach(model.closePlotWindows)
        // AppKit closes the one that it knows of
        documents.filter { $0 !== document }.forEach { $0.close() }
    }

    // The current file is saved by AppKit
    private static let filesKey = "files"

    override func encodeRestorableState(with coder: NSCoder) {
        super.encodeRestorableState(with: coder)
        coder.encode(documents.compactMap(\.fileURL?.path) as NSArray, forKey: Self.filesKey)
    }

    override func restoreState(with coder: NSCoder) {
        super.restoreState(with: coder)
        guard let paths = coder.decodeObject(of: [NSArray.self, NSString.self], forKey: Self.filesKey) as? [String], let current = documents.first?.fileURL?.path else { return }
        let others = paths.filter { $0 != current }.map { URL(fileURLWithPath: $0) }, file = model.current
        guard !others.isEmpty else { return }
        (NSDocumentController.shared as? DocumentController)?.open(others, in: .init(self), isQuiet: true) { [weak self] in
            self?.arrange(paths)
            self?.model.select(file)
        }
    }

    /// Files are not always read in the order asked for.
    private func arrange(_ paths: [String]) {
        documents.sort { a, b in (paths.firstIndex(of: a.fileURL?.path ?? "") ?? paths.count) < (paths.firstIndex(of: b.fileURL?.path ?? "") ?? paths.count) }
        model.arrange(documents.compactMap(\.file))
        followOrder()
    }

    // MARK: Zoom

    @objc func zoomImageIn(_ sender: Any?) { model.canvas?.zoom(by: 2) }
    @objc func zoomImageOut(_ sender: Any?) { model.canvas?.zoom(by: 0.5) }
    @objc func zoomImageToFit(_ sender: Any?) { model.canvas?.zoomToFit() }
    @objc func zoomImageToActualPixels(_ sender: Any?) { model.canvas?.zoomToActualPixels() }

    @objc func togglePanner(_ sender: Any?) { model.showsPanner.toggle() }
    @objc func toggleNorthUp(_ sender: Any?) { model.isNorthUp.toggle() }
    @objc func toggleSkyGrid(_ sender: Any?) { model.showsGrid.toggle() }
    @objc func toggleCompass(_ sender: Any?) { model.showsCompass.toggle() }

    @objc func matchImages(_ sender: NSMenuItem) { if let matching = sender.representedObject as? Matching { model.matching = matching } }
    func showInspector() {
        guard !model.showsInspector else { return }
        (contentViewController as? NSSplitViewController)?.toggleInspector(nil)
    }

    @objc func showHeader(_ sender: Any?) { if let hdu = model.selected { HeaderWindowController.show(hdu, of: model.current) } }
    @objc func shareDisplay(_ sender: Any?) { model.shareDisplay() }
    @objc func shareCorrections(_ sender: Any?) { model.shareCorrections() }
    @objc func toggleOverplotting(_ sender: Any?) { model.isOverplotting.toggle() }
    @objc func toggleTiling(_ sender: Any?) { model.isTiled.toggle() }
    @objc func toggleCombining(_ sender: Any?) { model.isCombined.toggle() }
    @objc func toggleBlinking(_ sender: Any?) { model.isBlinking.toggle() }
    @objc func showNextImage(_ sender: Any?) { model.step(by: 1) }
    @objc func showPreviousImage(_ sender: Any?) { model.step(by: -1) }

    // MARK: Catalogues

    @objc func markCatalogue(_ sender: NSMenuItem) { (sender.representedObject as? () -> Void)?() }
    @objc func markCatalogueFromFile(_ sender: Any?) { model.markFromFile() }
    @objc func removeCatalogue(_ sender: Any?) { model.catalogue = nil }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(closeFile(_:)) { return true }
        if item.action == #selector(showHeader(_:)) {
            item.title = model.current.isConverted ? "Show Columns" : "Show Header"
            return model.selected != nil
        }
        if item.action == #selector(moveFileToNewWindow(_:)) { return model.canMove(model.current) }
        if item.action == #selector(removeCatalogue(_:)), model.catalogue == nil { return false }
        if item.action == #selector(matchImages(_:)) {
            item.state = item.representedObject as? Matching == model.matching ? .on : .off
            return true
        }
        if item.action == #selector(toggleBlinking(_:)) { item.state = model.isBlinking ? .on : .off }
        if [#selector(toggleBlinking(_:)), #selector(showNextImage(_:)), #selector(showPreviousImage(_:))].contains(item.action) {
            return !model.group.isEmpty
        }
        if item.action == #selector(shareDisplay(_:)) || item.action == #selector(shareCorrections(_:)) { return model.image != nil && !model.group.isEmpty }
        if item.action == #selector(toggleTiling(_:)) {
            item.state = model.isTiled ? .on : .off
            return model.image != nil && !model.group.isEmpty
        }
        if item.action == #selector(toggleCombining(_:)) {
            item.state = model.isCombined ? .on : .off
            return model.image != nil && !model.group.isEmpty
        }
        if item.action == #selector(toggleOverplotting(_:)) {
            item.state = model.isOverplotting ? .on : .off
            return model.spectrum != nil && !model.showsData && !model.group.isEmpty
        }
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
