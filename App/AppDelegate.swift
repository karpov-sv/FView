import AppKit
import FITSKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
    }

    /// AppKit does not ask for a new document when there are windows to restore, even if they then are not.
    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.async { [self] in
            let hasOpened = (NSDocumentController.shared as? DocumentController)?.hasOpened ?? false
            if !AppSettings.shared.reopensWindows, !hasOffered, !hasOpened { _ = applicationOpenUntitledFile(NSApp) }
        }
    }

    private var hasOffered = false

    /// There are no new documents in a viewer, so offer to open one instead.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        hasOffered = true
        (NSDocumentController.shared as? DocumentController)?.offer()
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    @objc func showSettings(_ sender: Any?) { SettingsWindowController.shared.showWindow(nil) }

    @objc func showOnlineData(_ sender: Any?) {
        OnlineDataWindowController.shared.showWindow(nil)
        (NSDocumentController.shared as? DocumentController)?.withdrawOffer()
    }

    /// Of Parquet or Avro files, to be shown as a single table.
    @objc func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a folder of Parquet or Avro files, to open them as a single table"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
            if let error { NSApp.presentError(error) }
        }
    }

    /// Those chosen together go together.
    @objc func openInNewWindow(_ sender: Any?) {
        guard let documents = NSDocumentController.shared as? DocumentController else { return }
        documents.beginOpenPanel { urls in
            if let urls, !urls.isEmpty { documents.open(urls, in: .init()) }
        }
    }

    // MARK: Saving

    /// The one in front, which may be of a plot.
    private var window: NSWindow? { NSApp.mainWindow ?? NSApp.orderedWindows.first }
    private var viewer: ViewerModel? {
        (window?.windowController as? DocumentWindowController)?.viewer ?? (window?.windowController as? PlotWindowController)?.viewer
    }
    private var fileName: String { (window?.windowController as? PlotWindowController)?.fileName ?? viewer?.current.name ?? "" }

    @objc func saveFile(_ sender: Any?) {
        guard let window, let viewer else { return }
        SavePanel.save(viewer.current, over: window)
    }

    @objc func saveAllFiles(_ sender: Any?) {
        guard let window, let viewer else { return }
        SavePanel.saveAll(viewer.files, over: window)
    }

    @objc func saveTable(_ sender: Any?) {
        guard let window, let table = viewer?.table else { return }
        SavePanel.save(table, name: fileName, over: window)
    }

    @objc func savePlot(_ sender: Any?) {
        guard let window, let plot = PlotView.first(in: window) else { return }
        SavePanel.save(plot, name: fileName, over: window)
    }

    @objc func saveImage(_ sender: Any?) {
        guard let window, let viewer, let image = viewer.image, let canvas else { return }
        viewer.isBlinking = false
        SavePanel.save(image, of: viewer, from: canvas, name: fileName, over: window)
    }

    /// The one with an image in it now, if there is one.
    private var canvas: ImageCanvas? { viewer?.canvas.flatMap { $0.window == nil ? nil : $0 } }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(saveFile(_:)): return viewer != nil && window?.attachedSheet == nil
        case #selector(saveAllFiles(_:)): return (viewer?.files.count ?? 0) > 1 && window?.attachedSheet == nil
        case #selector(saveTable(_:)): return viewer?.table != nil && window?.attachedSheet == nil
        case #selector(saveImage(_:)): return viewer?.image?.overview != nil && canvas?.window == window && window?.attachedSheet == nil
        case #selector(toggleLines(_:)): return lineMarks != nil
        case #selector(hideLines(_:)): return lineMarks?.lines.isEmpty == false
        case #selector(savePlot(_:)): return window.map { PlotView.first(in: $0) != nil && $0.attachedSheet == nil } ?? false
        default: return true
        }
    }

    // MARK: Menu

    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        @discardableResult
        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }

        add("FView", [
            item("About FView", #selector(showAbout(_:))),
            .separator(),
            item("Settings…", #selector(showSettings(_:)), ","),
            .separator(),
            item("Hide FView", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit FView", #selector(NSApplication.terminate(_:)), "q"),
        ])

        // AppKit adds Open Recent by itself, after the item with openDocument
        add("File", [
            item("Open…", #selector(NSDocumentController.openDocument(_:)), "o"),
            item("Open in New Window…", #selector(openInNewWindow(_:)), "o", [.command, .option]),
            item("Open Folder…", #selector(openFolder(_:)), "o", [.command, .shift]),
            item("Online Data…", #selector(showOnlineData(_:)), "d", [.command, .shift]),
            .separator(),
            item("Move File to New Window", #selector(DocumentWindowController.moveFileToNewWindow(_:))),
            item("Close File", #selector(DocumentWindowController.closeFile(_:)), "w", [.command, .shift]),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
            .separator(),
            item("Save File…", #selector(saveFile(_:)), "s", [.command, .control]),
            item("Save All Files…", #selector(saveAllFiles(_:))),
            item("Save Image…", #selector(saveImage(_:)), "s", [.command, .option]),
            item("Save Table…", #selector(saveTable(_:)), "s"),
            item("Save Plot…", #selector(savePlot(_:)), "s", [.command, .shift]),
        ])
        add("Edit", [
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        let catalogues = item("Mark Catalogue", nil)
        catalogues.submenu = NSMenu(title: "Mark Catalogue")
        catalogues.submenu?.delegate = self
        let lines = item("Spectral Lines", nil)
        lines.submenu = linesMenu
        linesMenu.delegate = self
        let matching = item("Match Images", nil)
        matching.submenu = NSMenu(title: "Match Images")
        for way in Matching.allCases {
            let choice = item(way.title, #selector(DocumentWindowController.matchImages(_:)))
            choice.representedObject = way
            matching.submenu?.addItem(choice)
        }
        add("View", [
            item("Zoom In", #selector(DocumentWindowController.zoomImageIn(_:)), "+"),
            item("Zoom Out", #selector(DocumentWindowController.zoomImageOut(_:)), "-"),
            item("Zoom to Fit", #selector(DocumentWindowController.zoomImageToFit(_:)), "0"),
            item("Actual Pixels", #selector(DocumentWindowController.zoomImageToActualPixels(_:)), "1"),
            item("Show Panner", #selector(DocumentWindowController.togglePanner(_:)), "p", [.command, .option]),
            item("North Up", #selector(DocumentWindowController.toggleNorthUp(_:)), "u", [.command, .option]),
            item("Show Coordinate Grid", #selector(DocumentWindowController.toggleSkyGrid(_:)), "g", [.command, .option]),
            item("Show North and East", #selector(DocumentWindowController.toggleCompass(_:)), "n", [.command, .option]),
            catalogues,
            lines,
            .separator(),
            matching,
            item("Use Cuts and Colours for Group", #selector(DocumentWindowController.shareDisplay(_:))),
            item("Use Corrections for Group", #selector(DocumentWindowController.shareCorrections(_:))),
            item("Overplot Group", #selector(DocumentWindowController.toggleOverplotting(_:)), "b", [.command, .option]),
            item("Tile Group", #selector(DocumentWindowController.toggleTiling(_:)), "t"),
            item("Show Group as RGB", #selector(DocumentWindowController.toggleCombining(_:)), "r", [.command, .option]),
            item("Blink Group", #selector(DocumentWindowController.toggleBlinking(_:)), "b"),
            item("Next in Group", #selector(DocumentWindowController.showNextImage(_:)), "]"),
            item("Previous in Group", #selector(DocumentWindowController.showPreviousImage(_:)), "["),
            .separator(),
            item("Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]),
            item("Toggle Inspector", #selector(NSSplitViewController.toggleInspector(_:)), "i", [.command, .option]),
            item("Show Header", #selector(DocumentWindowController.showHeader(_:)), "i", [.command, .shift]),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        NSApp.windowsMenu = add("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
        ])
        return main
    }

    // MARK: Spectral lines

    private let linesMenu = NSMenu(title: "Spectral Lines")

    /// Of the window in front, if what it shows may have lines marked.
    private var lineMarks: LineMarks? {
        guard let viewer, viewer.spectrum?.hasLines ?? viewer.image?.hasLines ?? false else { return nil }
        return viewer.lineMarks
    }

    private func fillLinesMenu() {
        let marks = lineMarks, settings = AppSettings.shared
        func add(_ title: String, _ action: Selector, _ name: String? = nil) {
            let item = linesMenu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = name
            if let name, marks?.lines.contains(name) == true { item.state = .on }
        }
        for groups in [SpectralLines.all, settings.ownLineGroups] where !groups.isEmpty {
            for group in groups { add(group.name, #selector(toggleLines(_:)), group.name) }
            linesMenu.addItem(.separator())
        }
        add("Hide All", #selector(hideLines(_:)))
        add("Edit Lines…", #selector(editLines(_:)))
        let new = LineSet.extended.filter { set in !settings.lineSets.contains { $0.name == set.name } }
        if !new.isEmpty { linesMenu.addItem(.sectionHeader(title: "Add Set")) }
        for set in new { add(set.name, #selector(addLines(_:)), set.name) }
    }

    @objc func toggleLines(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let lineMarks else { return }
        if lineMarks.lines.remove(name) == nil { lineMarks.lines.insert(name) }
    }

    @objc func hideLines(_ sender: Any?) { lineMarks?.lines = [] }

    @objc func editLines(_ sender: Any?) { SettingsWindowController.shared.showLines() }

    /// To the list of the user, and shows them at once.
    @objc func addLines(_ sender: NSMenuItem) {
        guard let set = LineSet.extended.first(where: { $0.name == sender.representedObject as? String }) else { return }
        AppSettings.shared.add([set])
        lineMarks?.lines.insert(set.name)
    }

    /// Fills the menu of the catalogues with those of the files that are open now, and that of the lines with their sets.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === linesMenu { return fillLinesMenu() }
        let current = viewer, controller = DocumentWindowController.all.first { $0.viewer === current }
        func add(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = controller
            return item
        }
        for source in current?.catalogueSources ?? [] {
            menu.addItem(.sectionHeader(title: source.title))
            for hdu in source.file.catalogues {
                add(source.file.menuTitle(of: hdu), #selector(DocumentWindowController.markCatalogue(_:))).representedObject = { [weak current, weak file = source.file] in
                    if let file { current?.mark(hdu, of: file) }
                }
            }
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        _ = add("Other File…", #selector(DocumentWindowController.markCatalogueFromFile(_:)))
        _ = add("Remove", #selector(DocumentWindowController.removeCatalogue(_:)))
    }

    /// With what was built, when and from what, for one copy of the app to be told from another.
    @objc func showAbout(_ sender: Any?) {
        var lines: [String] = []
        if let url = Bundle.main.url(forResource: "BuildInfo", withExtension: "plist"), let info = NSDictionary(contentsOf: url) {
            let time = (info["Time"] as? Date)?.formatted(date: .abbreviated, time: .shortened)
            lines.append((info["Configuration"] as? String ?? "Unknown") + " build" + (time.map { " of " + $0 } ?? ""))
            if let commit = info["Commit"] as? String, !commit.isEmpty { lines.append("Commit " + commit) }
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]
        // The LGPL asks for this
        lines.append("\nIncludes CFITSIO, by NASA, and SEP-X, © E. Bertin and the SEP developers, under the LGPL")
        let text = NSMutableAttributedString(string: lines.joined(separator: "\n"), attributes: attributes)
        if let folder = Bundle.main.url(forResource: "Licences", withExtension: nil) {
            text.append(NSAttributedString(string: "\nLicences", attributes: attributes.merging([.link: folder]) { $1 }))
        }
        NSApp.orderFrontStandardAboutPanel(options: [.credits: text])
    }
}
