import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Moving files by the mouse: within the list of a window, to another window, or out of them all for a new one.
@MainActor
enum FileDrag {
    /// What is being dragged now. Only its name is on the pasteboard, the file itself being of this app.
    fileprivate(set) static weak var file: OpenFile?
    static let type = UTType(exportedAs: "io.github.karpov-sv.fview.open-file")
}

/// Over a row in the list of the files, to drag its file by.
struct FileHandle: NSViewRepresentable {
    let file: OpenFile
    let model: ViewerModel

    func makeNSView(context: Context) -> FileHandleView { FileHandleView() }
    func updateNSView(_ view: FileHandleView, context: Context) { (view.file, view.model) = (file, model) }
}

final class FileHandleView: NSView, NSDraggingSource {
    weak var file: OpenFile?
    weak var model: ViewerModel?

    /// Those on the screen, to tell which files a drop is between.
    private static let all = NSHashTable<FileHandleView>.weakObjects()

    override init(frame: NSRect) {
        super.init(frame: frame)
        Self.all.add(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Everything but the left button is for what is under it.
    override func hitTest(_ point: NSPoint) -> NSView? { NSApp.currentEvent?.type == .leftMouseDown ? super.hitTest(point) : nil }

    override func mouseDown(with event: NSEvent) {
        guard let window, let file else { return super.mouseDown(with: event) }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                // A click, for the list to take as if nothing was here
                window.postEvent(next, atStart: true)
                super.mouseDown(with: event)
                return
            }
            let start = event.locationInWindow, now = next.locationInWindow
            if hypot(now.x - start.x, now.y - start.y) > 4 { break }
        }
        let item = NSPasteboardItem()
        item.setString(file.name, forType: .init(FileDrag.type.identifier))
        let dragged = NSDraggingItem(pasteboardWriter: item), label = NSAttributedString(string: file.name, attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.labelColor])
        let size = label.size(), at = convert(event.locationInWindow, from: nil)
        let picture = NSImage(size: NSSize(width: size.width + 16, height: size.height + 8), flipped: false) { rect in
            NSColor.controlBackgroundColor.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
            label.draw(at: NSPoint(x: 8, y: 4))
            return true
        }
        dragged.setDraggingFrame(NSRect(x: at.x - 8, y: at.y - picture.size.height / 2, width: picture.size.width, height: picture.size.height), contents: picture)
        FileDrag.file = file
        beginDraggingSession(with: [dragged], event: event, source: self)
    }

    /// Nowhere outside of the app, for the file itself not to be moved or copied.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    private static func isOverWindow(_ point: NSPoint) -> Bool { NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.windowController != nil && $0.frame.contains(point) } }

    func draggingSession(_ session: NSDraggingSession, movedTo point: NSPoint) {
        // It does not come back when it gets a window
        session.animatesToStartingPositionsOnCancelOrFail = Self.isOverWindow(point)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        let file = FileDrag.file
        FileDrag.file = nil
        // With the button still down it was cancelled by Escape
        guard operation == [], NSEvent.pressedMouseButtons & 1 == 0, !Self.isOverWindow(point), let file, let model else { return }
        DispatchQueue.main.async { model.moveToNewWindow?(file, point) }
    }

    /// Between which files of a window a point of the screen is.
    static func index(in model: ViewerModel, at point: NSPoint = NSEvent.mouseLocation) -> Int {
        for (i, file) in model.files.enumerated() where model.origin(of: file) == nil {
            let rows = all.allObjects.filter { $0.model === model && ($0.file === file || $0.file.flatMap(model.origin) === file) && $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
                .map { $0.window!.convertToScreen($0.convert($0.bounds, to: nil)) }
            guard let first = rows.first else { continue }
            if point.y > rows.dropFirst().reduce(first, { $0.union($1) }).midY { return i }
        }
        return model.files.count
    }
}

/// Takes files from the lists, and those from other apps.
struct FileDrop: DropDelegate {
    let model: ViewerModel
    /// Where the line is to be drawn: before the file of this number, or after all.
    @Binding var index: Int?

    func validateDrop(info: DropInfo) -> Bool { FileDrag.file != nil || info.hasItemsConforming(to: [.fileURL]) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard FileDrag.file != nil else { return DropProposal(operation: .copy) }
        let new = FileHandleView.index(in: model)
        if new != index { index = new }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { index = nil }

    func performDrop(info: DropInfo) -> Bool {
        index = nil
        if let file = FileDrag.file {
            let at = FileHandleView.index(in: model)
            // It may close the window that the drag has come from
            DispatchQueue.main.async { model.moveHere?(file, at) }
            return true
        }
        let urls = (NSPasteboard(name: .drag).readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty { model.openHere?(urls) }
        return !urls.isEmpty
    }
}
