import AppKit
import FITSKit
import Observation
import SwiftUI

/// Gives access to a file from a thread of its own, as CFITSIO needs, one request after another.
final class FileReader: @unchecked Sendable {
    private let file: FITSFile
    private let queue = DispatchQueue(label: "FITS reading", qos: .userInitiated)

    init(_ file: FITSFile) { self.file = file }

    func read<T: Sendable>(_ body: @escaping @Sendable (FITSFile) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self.file) }) }
        }
    }
}

/// What a window shows.
@MainActor @Observable
final class ViewerModel: Identifiable {
    private(set) var files: [OpenFile]
    /// The one with the selected HDU.
    private(set) var current: OpenFile {
        didSet { if current !== oldValue { onFileChange?() } }
    }
    /// The selected HDU as an image, if it is one and is not shown as a spectrum.
    private(set) var image: ImageModel? {
        didSet { if let image { catalogue?.show(on: image) } }
    }
    /// Marked over the images. Stays when going from one to another.
    var catalogue: CatalogueModel?
    /// Marked by hand, whatever the catalogue is.
    let positions = PositionMarks()
    /// The selected HDU as a spectrum or a light curve, if it is one.
    private(set) var spectrum: SpectrumModel?
    /// The selected HDU as a table, if it is one and is not shown as a spectrum.
    private(set) var table: TableModel?
    /// Whether it is not known yet what the selected HDU is.
    private(set) var isLoading = false
    /// Whether to show the image or the table, when it is a spectrum too.
    var showsData = false {
        didSet {
            guard showsData else { return }
            // From the images of a pixel file to its table
            if image != nil, let selected, !selected.isImage { clear() }
            openData()
        }
    }
    /// Whether the selected table has images in it, which are shown at first.
    var hasPixels: Bool { selection.map { current.pixelFiles[$0.index] != nil } ?? false }

    /// Back from the table to them.
    func showPixels() {
        guard hasPixels, showsData else { return }
        clear()
        showsData = false
        openData()
    }

    /// Counts the changes of the selection, for only the last one to have a say.
    @ObservationIgnored private var request = 0
    /// Plots in windows of their own by HDU, with the models of images they are of, for these to stay when another HDU is selected.
    private struct PlotWindow {
        let controller: PlotWindowController
        let image: ImageModel?
    }
    private struct PlotKey: Hashable {
        let hdu: HDUReference
        /// Of its calibration, and not of its data.
        var isCalibration = false
    }
    @ObservationIgnored private var plotWindows: [PlotKey: PlotWindow] = [:]

    /// The model that a window of a plot is of.
    private func detachedImage(of hdu: HDUReference) -> ImageModel? { plotWindows[PlotKey(hdu: hdu)]?.image ?? plotWindows[PlotKey(hdu: hdu, isCalibration: true)]?.image }
    /// For the window to be of the current file.
    @ObservationIgnored var onFileChange: (() -> Void)?
    /// What the list of the files asks of the window.
    @ObservationIgnored var openHere: (([URL]) -> Void)?
    @ObservationIgnored var close: ((OpenFile) -> Void)?
    /// With the point of the screen for its corner, if any.
    @ObservationIgnored var moveToNewWindow: ((OpenFile, NSPoint?) -> Void)?
    /// From wherever it is to a place in this list, as counted with the file still in it.
    @ObservationIgnored var moveHere: ((OpenFile, Int) -> Void)?
    /// The view of the image, for the menu commands to act on.
    @ObservationIgnored weak var canvas: ImageCanvas?

    /// Whether the inspector is open.
    var showsInspector = false
    let lineMarks = LineMarks()
    var tool = ImageTool.pan
    var plotTool = PlotTool.zoom
    /// Whether new circles are to be centred on the source.
    @ObservationIgnored var isCentering = AppSettings.shared.centersOnSource

    /// Whether images are turned for the north to be up.
    var isNorthUp = false {
        didSet { if isNorthUp != oldValue { forgetLayouts() } }
    }
    /// Of the plots.
    var showsPlotGrid = AppSettings.shared.showsPlotGrid
    /// Whether the times of light curves are shown as dates, where it is known what they are counted from.
    var showsDates = AppSettings.shared.showsDates
    /// Off to measure in circles without the plot, until the circle is removed.
    private(set) var showsCirclePlot = true
    /// Which plot of an image is seen when it has both.
    var frontPlot = ImagePlot.profile
    /// Of the coordinates on the sky.
    var showsGrid = AppSettings.shared.showsGrid
    /// Where north and east are.
    var showsCompass = AppSettings.shared.showsCompass
    /// Whether the profiles of all the images side by side are plotted together, and brought to the same level.
    var isOverplottingProfiles = AppSettings.shared.overplotsProfiles
    var isNormalizingProfiles = AppSettings.shared.normalizesProfiles
    var showsPanner = AppSettings.shared.showsPanner
    /// Whether what is in the row of a mark is shown next to the pointer.
    var showsMarkDetails = AppSettings.shared.showsMarkDetails

    // MARK: Groups

    private(set) var groups = HDUGroups()
    /// Those of the group shown so far, for going from one to another to read nothing.
    private var images: [HDUReference: ImageModel] = [:]
    /// The one that the others of the group are matched to: the first one shown, or that shown when this was turned on.
    private(set) var frame: ImageModel?
    /// Told by the canvas. Nil for a group not seen yet.
    @ObservationIgnored var groupView: GroupView?
    /// All the views of images, for them to move together.
    @ObservationIgnored let canvases = NSHashTable<ImageCanvas>.weakObjects()
    /// Whether the images of a group are side by side.
    var isTiled = false {
        didSet {
            guard isTiled != oldValue else { return }
            if isTiled { (isBlinking, isCombined) = (false, false) }
            pointed = nil
        }
    }
    /// Whether images of a group are shown as a single one, in colour.
    var isCombined = false {
        didSet { if isCombined, !oldValue { combine() } }
    }
    /// Whether the three are stretched together, for the ratios between them to stay, and how.
    var keepsColours = false {
        didSet { if keepsColours, !oldValue, let image { combinedStretch = image.display.stretch } }
    }
    var combinedStretch = DisplayStretch.linear
    /// Those chosen for the red, the green and the blue, instead of the ones found by the filters.
    var chosenChannels: [HDUReference?] = []
    /// The ones found, for the group they are of.
    @ObservationIgnored var foundChannels: (group: [HDUReference], channels: [HDUReference?])?
    /// The one under the pointer, of those side by side.
    var pointed: ImageModel?
    @ObservationIgnored private var groupCut: GroupCut?
    /// The one shown last, while another one of its group takes long to read.
    @ObservationIgnored private var hidden: ImageModel?
    @ObservationIgnored private var matched: [UUID: ImageLayout?] = [:]
    var matching = Matching.off {
        didSet {
            guard matching != oldValue else { return }
            // They would be anywhere
            if matching == .off { isCombined = false }
            // From now on the others are to follow this one
            if oldValue == .off, image != nil { frame = image }
            forgetLayouts()
            if oldValue == .off, isTiledTogether { canvases.allObjects.first { $0.shows(image) }?.lead() }
        }
    }
    var isBlinking = false {
        didSet {
            guard isBlinking != oldValue else { return }
            if isBlinking { (isTiled, isCombined) = (false, false) }
            blinking?.cancel()
            blinking = isBlinking ? Task { [weak self] in await Self.blink { self } } : nil
        }
    }
    /// In seconds.
    var blinkInterval = AppSettings.shared.blinkInterval
    @ObservationIgnored private var blinking: Task<Void, Never>?
    /// Whether it is the blinking that changes the selection.
    @ObservationIgnored private var isStepping = false

    /// The spectra of the group shown so far, with the lines fitted in them.
    @ObservationIgnored private var spectra: [HDUReference: SpectrumModel] = [:]
    /// Of the spectra plotted together, whichever is selected.
    @ObservationIgnored private(set) var overplotZoom = PlotZoom()
    /// Whether the other spectra of the group are plotted too.
    var isOverplotting = AppSettings.shared.overplots {
        didSet {
            overplotZoom.y = nil
            overplot()
        }
    }
    var isNormalizing = AppSettings.shared.normalizes {
        didSet {
            overplotZoom.y = nil
            overplot()
        }
    }

    var isSpreading = AppSettings.shared.spreads {
        didSet {
            overplotZoom.y = nil
            overplot()
        }
    }
    /// Where the spectra are not to cross. Nil for everywhere.
    @ObservationIgnored private var spreadRange: ClosedRange<Double>?

    /// Told by the plot, of what is in sight.
    func spread(over range: ClosedRange<Double>?) {
        guard range != spreadRange else { return }
        spreadRange = range
        if isSpreading { overplot() }
    }

    private func overplot() { if let spectrum { overplot(spectrum) } }

    /// Those not read yet come later.
    private func overplot(_ model: SpectrumModel) {
        let group = isOverplotting ? group : []
        guard let selection, group.count > 1 else {
            if model.overplot != nil { model.show(nil) }
            return
        }
        var members: [Overplot.Member] = [], missing: [(OpenFile, FITSHDU)] = []
        for (i, hdu) in group.enumerated() {
            guard let file = files.first(where: { $0.id == hdu.file }) else { continue }
            let its = file.hdus[hdu.index]
            guard hdu == selection || file.knownPlot(of: its) != nil else {
                missing.append((file, its))
                continue
            }
            let plot = hdu == selection ? model.plot : file.knownPlot(of: its)?.flatMap { $0.converted(to: model.plot) }
            members.append(.init(id: hdu, name: name(inGroup: group, hdu), colour: Overplot.colour(i), plot: plot))
        }
        model.show(Overplot(members: members, selected: selection, isNormalized: isNormalizing, isSpread: isSpreading, range: spreadRange))
        guard !missing.isEmpty else { return }
        Task {
            await withTaskGroup(of: Void.self) { tasks in for (file, hdu) in missing { tasks.addTask { _ = await file.plot(of: hdu) } } }
            if spectrum === model { overplot(model) }
        }
    }

    /// Adds an image or a spectrum to the group of the selected one, or of another, or takes it from there.
    func toggleInGroup(_ hdu: HDUReference, of other: HDUReference? = nil) {
        guard let other = other ?? selection else { return }
        groups.toggle(hdu, inGroupOf: other)
        shareCurveChoice()
        overplot()
    }

    func resetGroup(_ hdu: HDUReference) {
        groups.reset(hdu)
        overplot()
    }

    private func updateGroups() {
        groups.update(files.map { ($0.id, $0.hdus, $0.graphs) })
        shareCurveChoice()
        overplot()
    }

    // MARK: Points of light curves

    private func file(of hdu: HDUReference) -> OpenFile? { files.first { $0.id == hdu.file } }

    /// Columns to choose from for the light curve shown: those that all of its group have, but for light curves with nothing to choose from. None if there is only one.
    var brightnessColumns: [FITSFile.BrightnessColumn] {
        guard let selection, let hdu = selected else { return [] }
        var columns = FITSFile.brightnessColumns(of: hdu)
        for other in group where other != selection {
            let its = file(of: other).map { FITSFile.brightnessColumns(of: $0.hdus[other.index]) } ?? []
            if its.count > 1 { columns.removeAll { column in !its.contains { $0.key == column.key } } }
        }
        return columns.count > 1 ? columns : []
    }

    /// What may be left out by the flags of the light curve shown. Empty if it has none.
    var flagLevels: [FlagLevel] { selection.map { current.flagLevels(of: $0.index) } ?? [] }

    func choose(brightness: String) { if spectrum?.plot.brightness != brightness { choose(.init(brightness: brightness)) } }
    func choose(flags: FlagLevel) { if spectrum?.plot.flagLevel != flags { choose(.init(flags: flags)) } }

    /// For all of the group, as light curves of different quantities are not to be mixed.
    private func choose(_ choice: OpenFile.CurveChoice) {
        guard let selection, let spectrum, spectrum.plot.isLightCurve else { return }
        spectrum.removeAllFits()
        let changed = (group.isEmpty ? [selection] : group).filter { file(of: $0)?.choose(choice, of: $0.index) == true }
        overplotZoom.y = nil
        for hdu in changed { spectra[hdu] = nil }
        Task {
            await withTaskGroup(of: Void.self) { tasks in
                for hdu in changed { if let file = file(of: hdu) { tasks.addTask { _ = await file.plot(of: file.hdus[hdu.index]) } } }
            }
            guard self.selection == selection, self.spectrum === spectrum, let plot = current.knownPlot(of: current.hdus[selection.index]) ?? nil else { return }
            spectra[selection] = nil
            show(plot, isSameGroup: true)
        }
    }

    /// For those that came to a group later.
    private func shareCurveChoice() {
        for file in files {
            for index in file.graphs.keys where file.graphs[index] == .time {
                let hdu = file.reference(index), own = file.curveChoice(of: index), others = groups.group(of: hdu).compactMap { self.file(of: $0)?.curveChoice(of: $0.index) }
                let missing = OpenFile.CurveChoice(brightness: own.brightness == nil ? others.lazy.compactMap(\.brightness).first : nil, flags: own.flags == nil ? others.lazy.compactMap(\.flags).first : nil)
                guard file.choose(missing, of: index) else { continue }
                spectra[hdu] = nil
            }
        }
    }

    /// Without holding the window, which may be closed meanwhile.
    private static func blink(_ viewer: @MainActor () -> ViewerModel?) async {
        // All at once, being of different files
        if let model = viewer() { for hdu in model.group { Task { _ = await model.prepare(hdu) } } }
        var next = ContinuousClock.now
        while let interval = viewer()?.blinkInterval {
            next = max(next + .seconds(interval), .now)
            try? await Task.sleep(until: next, clock: .continuous)
            guard !Task.isCancelled, let model = viewer() else { return }
            let group = model.group
            guard let selection = model.selection, let i = group.firstIndex(of: selection) else {
                model.isBlinking = false
                return
            }
            // Those that cannot be shown as the selected one is are passed by
            for n in 1..<group.count {
                let hdu = group[(i + n) % group.count]
                guard await model.prepare(hdu) else { continue }
                guard !Task.isCancelled, model.selection == selection else { return }
                model.isStepping = true
                model.selection = hdu
                model.isStepping = false
                break
            }
        }
    }

    /// Reads another one of the group, to be shown at once then. Whether it can be.
    private func prepare(_ hdu: HDUReference) async -> Bool {
        if spectrum != nil, !showsData {
            guard let file = files.first(where: { $0.id == hdu.file }) else { return false }
            return await file.plot(of: file.hdus[hdu.index]) != nil
        }
        guard let image = await image(of: hdu) else { return false }
        await image.wait()
        return true
    }

    /// Of the group shown, being read if it was not shown yet. Nil for what is seen as a spectrum.
    private func image(of hdu: HDUReference) async -> ImageModel? {
        if let known = images[hdu] { return known }
        guard let file = files.first(where: { $0.id == hdu.file }), file.hdus[hdu.index].isImage, let first = frame else { return nil }
        let its = file.hdus[hdu.index], isPlot = await file.plot(of: its) != nil
        // Asked for twice, or no longer of the same group
        if let known = images[hdu] { return known }
        guard !isPlot, frame === first else { return nil }
        let image = detachedImage(of: hdu) ?? ImageModel(hdu: its, primary: file.hdus.first, reader: file.reader, options: file.options(of: its))
        images[hdu] = image
        return image
    }

    /// Shows another image of the group.
    private func replaceImage(by new: ImageModel) {
        if let old = image ?? hidden, old !== new {
            passPlane(of: old, to: new)
            if matching != .off { carryCut(from: old, to: new) }
        }
        spectrum = nil
        showsData = false
        image = new
        hidden = nil
    }

    private func passPlane(of old: ImageModel, to new: ImageModel) {
        if matching != .off, new.planeCount == old.planeCount, new.plane != old.plane { new.plane = old.plane }
    }

    /// Shows the other images of the group with the cuts and the colours of the selected one, for this once: each has its own.
    func shareDisplay() {
        guard let image else { return }
        for hdu in group where hdu != selection {
            guard let file = files.first(where: { $0.id == hdu.file }) else { continue }
            if let known = images[hdu] ?? detachedImage(of: hdu) {
                known.use(image.display, cuts: image.cuts)
            } else {
                let options = file.options(of: file.hdus[hdu.index])
                (options.display, options.cuts) = (image.display, image.cuts)
            }
        }
    }

    /// Has the corrections of the selected image made to the others of the group.
    func shareCorrections() {
        guard let image else { return }
        for hdu in group where hdu != selection {
            guard let file = files.first(where: { $0.id == hdu.file }) else { continue }
            if let known = images[hdu] ?? detachedImage(of: hdu) {
                known.corrections = image.corrections
            } else {
                file.options(of: file.hdus[hdu.index]).corrections = image.corrections
            }
        }
    }

    /// Of a group shown, if it was read already.
    func known(_ hdu: HDUReference) -> ImageModel? { images[hdu] }

    func reference(of image: ImageModel) -> HDUReference? { images.first { $0.value === image }?.key }

    func readTiles(_ tiles: [HDUReference]) async {
        // All at once, being of different files
        await withTaskGroup(of: Void.self) { tasks in for hdu in tiles { tasks.addTask { _ = await self.image(of: hdu) } } }
        updateTiles()
    }

    /// Has the images shown together profiled along the cut of the selected one, and no others.
    func shareCuts() {
        let together = together
        for (hdu, image) in images { image.sharedCut = together.contains(hdu) ? profileCut(on: image) : nil }
    }

    /// Goes to the plane of the selected one in the others.
    func updateTiles() {
        guard let image else { return }
        for hdu in tiles + combined.compactMap({ reference(of: $1) }) { if let other = images[hdu], other !== image { passPlane(of: image, to: other) } }
    }

    private func carryCut(from old: ImageModel, to new: ImageModel) {
        guard !old.isPlotDetached, !new.isPlotDetached else { return }
        guard let cut = old.cut else {
            groupCut = nil
            if new.cut != nil { new.cut = nil }
            return
        }
        // Unless moved meanwhile
        if groupCut?.cuts[old.id] != cut { groupCut = GroupCut(source: old.id, cuts: [old.id: cut]) }
        guard var shared = groupCut else { return }
        if shared.cuts[new.id] == nil {
            let source = images.values.first { $0.id == shared.source } ?? old
            shared.cuts[new.id] = carry(shared.cuts[source.id] ?? cut, from: source, to: new)
            groupCut = shared
        }
        if new.cut != shared.cuts[new.id] { new.cut = shared.cuts[new.id] }
        // It is the same plot
        new.options.isProfileLogarithmic = old.options.isProfileLogarithmic
    }

    /// Where an image is over the first one by the sky. Nil if it is that one, or cannot be.
    func matchedLayout(of image: ImageModel) -> ImageLayout? {
        guard matching == .sky, let frame, frame !== image else { return nil }
        let isNorthUp = isNorthUp
        if let known = matched[image.id] { return known }
        let new = frame.northUp.flatMap { upright in
            image.sky.flatMap { ImageLayout.matching(upright, isNorthUp: isNorthUp, $0, width: image.width, height: image.height) }
        }
        matched[image.id] = .some(new)
        return new
    }

    private func forgetLayouts() {
        matched = [:]
        groupCut = nil
    }

    private func leaveGroup() {
        // For coming back to it
        spectrum?.options.groupZoom = (overplotZoom, spreadRange)
        images = [:]
        spectra = [:]
        overplotZoom = PlotZoom()
        spreadRange = nil
        frame = nil
        hidden = nil
        groupView = nil
        forgetLayouts()
    }

    /// Images that the canvas is to keep what it has of.
    var imagesKept: Set<UUID> { Set(images.values.map(\.id)) }

    // MARK: Selection

    var selection: HDUReference? {
        didSet {
            guard selection != oldValue else { return }
            if !isStepping { isBlinking = false }
            if let selection, let file = files.first(where: { $0.id == selection.file }) {
                file.selection = selection.index
                current = file
            }
            select(after: oldValue)
        }
    }

    var selected: FITSHDU? { selection.map { current.hdus[$0.index] } }

    init(file: OpenFile) {
        files = [file]
        current = file
        updateGroups()
        select(file)
    }

    // MARK: Files

    func add(_ file: OpenFile, isSelected: Bool = true) {
        files = ordered(files + [file])
        updateGroups()
        if isSelected { select(file) }
    }

    /// There has to be another one left.
    func remove(_ file: OpenFile) {
        guard files.count > 1, let i = files.firstIndex(where: { $0 === file }) else { return }
        let origin = origin(of: file)
        closePlotWindows(of: file)
        // Another one side by side with it, for the rest to stay as they are
        let tiles = tiles
        if file === current, let n = tiles.firstIndex(where: { $0.file == file.id }),
           let next = (tiles[n...] + tiles[..<n].reversed()).first(where: { $0.file != file.id }) { selection = next }
        files.remove(at: i)
        updateGroups()
        images = images.filter { $0.key.file != file.id }
        if file === current { select(origin ?? files[min(i, files.count - 1)]) }
    }

    /// What a table was made from, if that is in this window too.
    func origin(of file: OpenFile) -> OpenFile? { file.origin?.file.flatMap { origin in origin.origin == nil && files.contains { $0 === origin } ? origin : nil } }

    /// The files without the tables made of them.
    var roots: [OpenFile] { files.filter { origin(of: $0) == nil } }

    /// The tables made of an HDU.
    func parts(of file: OpenFile, hdu: Int) -> [OpenFile] { files.filter { $0.origin?.hdu == hdu && origin(of: $0) === file } }

    /// Whether there would be anything left in the window.
    func canMove(_ file: OpenFile) -> Bool { origin(of: file) != nil || roots.count > 1 }

    /// With the tables after what they were made from.
    private func ordered(_ new: [OpenFile]) -> [OpenFile] {
        files = new
        return roots.flatMap { root in
            [root] + new.filter { origin(of: $0) === root }.sorted { ($0.origin!.hdu, $0.origin!.order) < ($1.origin!.hdu, $1.origin!.order) }
        }
    }

    /// With the folder, if there is another one of the same name.
    func title(of file: OpenFile) -> String {
        files.contains { $0 !== file && $0.name == file.name } ? "\(file.name) – \(file.url.deletingLastPathComponent().lastPathComponent)" : file.name
    }

    /// From an HDU to the name of a file by the arrow keys, which is not to stop there.
    func step(to file: OpenFile) {
        let files = roots, now = origin(of: current) ?? current
        guard let i = files.firstIndex(where: { $0 === file }), let before = files.firstIndex(where: { $0 === now }) else { return }
        if before < i, file.isExpanded, let first = file.listed.first {
            selection = file.reference(first.index)
        } else if before > i || !file.isExpanded {
            select(file)
        } else if i > 0 {
            let previous = files[i - 1]
            guard previous.isExpanded, let last = previous.listed.last else { return select(previous) }
            if let part = parts(of: previous, hdu: last.index).last, let table = part.listed.first { selection = part.reference(table.index) } else { selection = previous.reference(last.index) }
        }
    }

    /// Puts the same files in another order.
    func arrange(_ new: [OpenFile]) {
        files = ordered(new)
        updateGroups()
    }

    /// Goes to what was shown of it last, or to what is worth showing first.
    func select(_ file: OpenFile) {
        guard file !== current || selection == nil else { return }
        if let known = file.selection {
            selection = file.reference(known)
            return
        }
        let first = file.hdus.firstIndex(where: \.hasData)
        guard let first, file.image(of: file.hdus[first]) == nil else {
            selection = file.reference(first ?? file.listed.first?.index ?? 0)
            return
        }
        selection = nil
        current = file
        _ = expect(isGrouped: false)
        Task { await selectFirst(of: file, startingAt: first) }
    }

    /// Selects the first image, spectrum or light curve, whichever is met first.
    private func selectFirst(of file: OpenFile, startingAt first: Int) async {
        var found = first
        for hdu in file.hdus[first...] where hdu.hasData {
            let isShown: Bool
            if file.image(of: hdu) != nil { isShown = true } else { isShown = await file.plot(of: hdu) != nil }
            if isShown {
                found = hdu.index
                break
            }
        }
        // Unless something was selected by hand meanwhile
        if selection == nil, current === file { selection = file.reference(found) }
    }

    private func select(after old: HDUReference?) {
        // The data of a spectrum, without going back to its plot
        if showsData {
            spectrum = nil
            showsData = false
        }
        request += 1
        // Being looked for
        guard let selection else { return }
        guard let hdu = selected, hdu.hasData else {
            isLoading = false
            clear()
            return
        }
        // There is no image while one is taking long, but its group stays
        let isGrouped = frame != nil && old.map(groups.group(of: selection).contains) ?? false
        if isGrouped, let known = images[selection], known.isReady {
            isLoading = false
            replaceImage(by: known)
            return
        }
        let isSameGroup = old.map(groups.group(of: selection).contains) ?? false
        if let plot = current.knownPlot(of: hdu) ?? nil {
            isLoading = false
            show(plot, isSameGroup: isSameGroup)
            return
        }
        let asked = expect(isGrouped: isGrouped), file = current
        Task {
            if isGrouped, let new = await image(of: selection) {
                await new.wait()
                guard asked == request else { return }
                isLoading = false
                replaceImage(by: new)
                return
            }
            let plot = await file.plot(of: hdu)
            guard asked == request else { return }
            if plot == nil, !showsData, file.image(of: hdu) != nil, image != nil || spectrum != nil || table != nil {
                let new = imageModel(of: hdu, selection)
                await new.wait()
                guard asked == request else { return }
                if !showsData {
                    isLoading = false
                    clear(for: new)
                    return
                }
            }
            isLoading = false
            if let plot {
                show(plot, isSameGroup: isSameGroup)
            } else {
                // The data may have been asked for meanwhile
                if !showsData { clear() }
                openData()
            }
        }
    }

    private func show(_ plot: Plot, isSameGroup: Bool) {
        guard let selection else { return }
        let before = spectrum, known = isSameGroup ? spectra : [:], zoom = overplotZoom, range = spreadRange.flatMap { range in spectrum?.plot.converted(range, to: plot) }
        // On the axis of the new one, which may be in other units
        if let before = before?.plot, zoom.x != nil {
            zoom.x = zoom.x.flatMap { before.converted($0, to: plot) }
            if let full = before.converted(zoom.full, to: plot) { zoom.full = full }
        }
        if !showsData { clear() }
        spectra = known
        let options = current.options(of: current.hdus[selection.index])
        if isSameGroup {
            (overplotZoom, spreadRange) = (zoom, range)
            before?.options.groupZoom = nil
        } else if let known = options.groupZoom {
            (overplotZoom, spreadRange) = known
        }
        // Plotted together, they have the same axes whichever is selected
        if isSameGroup, isOverplotting, let before { options.isLogarithmic = before.options.isLogarithmic }
        let model = spectra[selection] ?? SpectrumModel(plot, marks: lineMarks, options: options, earth: EarthMotion([current.hdus[selection.index].header, current.hdus[0].header]))
        spectra[selection] = model
        overplot(model)
        spectrum = model
    }

    /// What was shown stays until there is something else, unless that takes long: going from one to another is not to flicker.
    ///
    /// - Parameter isGrouped: Whether it is of the group of the image shown, which is not to be forgotten then.
    private func expect(isGrouped: Bool) -> Int {
        isLoading = true
        let asked = request
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard asked == request, isLoading, !showsData else { return }
            if isGrouped, frame != nil { (hidden, image) = (image ?? hidden, nil) } else { clear() }
        }
        return asked
    }

    /// For an image to come in place of another one, both are changed at once.
    private func clear(for new: ImageModel? = nil, keepingSpectrum: Bool = false) {
        leaveGroup()
        if !keepingSpectrum { spectrum = nil }
        table = nil
        if let new, let selection {
            images = [selection: new]
            frame = new
        }
        if image !== new { image = new }
    }

    private func imageModel(of hdu: FITSHDU, _ reference: HDUReference) -> ImageModel {
        detachedImage(of: reference) ?? ImageModel(hdu: current.image(of: hdu) ?? hdu, primary: current.hdus.first, reader: current.reader, options: current.options(of: hdu))
    }

    private func openData() {
        // Still of what was selected before
        if isLoading { clear() }
        guard image == nil, table == nil, let selection, let hdu = selected, hdu.hasData else { return }
        if hdu.isImage || hasPixels && !showsData {
            clear(for: imageModel(of: hdu, selection), keepingSpectrum: true)
        } else {
            table = current.table(of: hdu)
        }
    }

    /// As a table, even if it is a spectrum too.
    func show(table index: Int, of file: OpenFile) {
        selection = file.reference(index)
        showsData = true
    }

    // MARK: Plot windows

    /// Closing the window by itself removes the plot, unless it is no longer marked as detached.
    func togglePlotWindow(of table: TableModel) {
        // The view that the pointer was over goes away without telling that it left
        table.plot?.hovered = nil
        let of = reference(of: table.reader, table.hdu)
        if closePlotWindow(of) {
            table.isPlotDetached = false
            return
        }
        guard let plot = table.plot else { return }
        table.isPlotDetached = true
        table.onPlotRemoved = { [weak self] in self?.closePlotWindow(of) }
        let content = ColumnPlotPane(viewer: self, model: plot, isDetached: true) { [weak self, weak table] in
            if let table { self?.togglePlotWindow(of: table) }
        }
        openPlotWindow(of, content) { [weak table] in
            guard let table, table.isPlotDetached else { return }
            table.isPlotDetached = false
            if table.plot != nil { table.togglePlot() }
        }
    }

    func togglePlotWindow(of image: ImageModel) {
        image.marked = nil
        let of = reference(of: image.reader, image.hdu)
        if closePlotWindow(of) {
            image.isPlotDetached = false
            frontPlot = .profile
            return
        }
        guard image.cut != nil else { return }
        image.isPlotDetached = true
        image.onPlotRemoved = { [weak self] in self?.closePlotWindow(of) }
        openPlotWindow(of, ProfilePane(viewer: self, model: image), image: image) { [weak self, weak image] in
            guard let image, image.isPlotDetached else { return }
            image.isPlotDetached = false
            self?.removeCut(of: image)
        }
    }

    private func showsProfile(of image: ImageModel) -> Bool { image.cut != nil && (showsCirclePlot || image.cut?.aperture == nil) }

    /// Those under the image, which share the place there. The ones in windows of their own are not among them.
    func plots(of image: ImageModel) -> [ImagePlot] {
        let calibration = image.options.calibration
        return (image.options.pixels?.showsPlot == true ? [.pixels] : []) + (showsProfile(of: image) && !image.isPlotDetached ? [.profile] : []) + (calibration.showsPlot && !calibration.isPlotDetached && calibration.result != nil ? [.calibration] : [])
    }

    /// Whether a plot can be seen now, here or in its window.
    func isSeen(_ plot: ImagePlot, of image: ImageModel) -> Bool {
        let plots = plots(of: image), isDetached = plot == .profile ? image.isPlotDetached : plot == .calibration && image.options.calibration.isPlotDetached
        return isDetached || plots.contains(plot) && (plots.count == 1 || frontPlot == plot)
    }

    /// Shows the plot of the circle, or closes it wherever it is. The circle stays.
    func showCirclePlot(_ shows: Bool, of image: ImageModel) {
        if !shows, image.isPlotDetached { togglePlotWindow(of: image) }
        image.marked = nil
        showsCirclePlot = shows
        if shows { frontPlot = .profile }
    }

    /// With its plot. The next one is plotted again.
    func removeCut(of image: ImageModel) {
        image.cut = nil
        showsCirclePlot = true
    }

    func toggleCalibrationWindow(of image: ImageModel) {
        let of = reference(of: image.reader, image.hdu), model = image.options.calibration
        if closePlotWindow(of, isCalibration: true) {
            model.isPlotDetached = false
            frontPlot = .calibration
            return
        }
        guard model.result != nil else { return }
        (model.showsPlot, model.isPlotDetached) = (true, true)
        openPlotWindow(of, CalibrationPane(viewer: self, image: image, model: model), isCalibration: true, image: image) { [weak model] in
            guard let model, model.isPlotDetached else { return }
            (model.showsPlot, model.isPlotDetached) = (false, false)
        }
    }

    /// Shows the plot of the calibration, or closes it wherever it is.
    func showCalibrationPlot(_ shows: Bool, of image: ImageModel) {
        let model = image.options.calibration
        if !shows, model.isPlotDetached { toggleCalibrationWindow(of: image) }
        model.showsPlot = shows
        if shows { frontPlot = .calibration }
    }

    /// The reader is what a model knows its file by.
    private func reference(of reader: FileReader, _ hdu: FITSHDU) -> HDUReference {
        (files.first { $0.reader === reader } ?? current).reference(hdu.index)
    }

    private func openPlotWindow(_ of: HDUReference, _ content: some View, isCalibration: Bool = false, image: ImageModel? = nil,
                                onClose: @escaping () -> Void) {
        guard let file = files.first(where: { $0.id == of.file }) else { return }
        let key = PlotKey(hdu: of, isCalibration: isCalibration)
        let controller = PlotWindowController(viewer: self, fileName: file.name, name: file.name(of: file.hdus[of.index]) + (isCalibration ? " calibration" : ""), content) { [weak self] in
            // First, for removing the plot not to close the window once more
            self?.plotWindows[key] = nil
            onClose()
        }
        plotWindows[key] = PlotWindow(controller: controller, image: image)
        controller.showWindow(nil)
    }

    /// Whether there was one.
    @discardableResult
    private func closePlotWindow(_ of: HDUReference, isCalibration: Bool = false) -> Bool {
        guard let controller = plotWindows[PlotKey(hdu: of, isCalibration: isCalibration)]?.controller else { return false }
        // What closes it may be a button in it
        DispatchQueue.main.async { controller.close() }
        return true
    }

    func closePlotWindows(of file: OpenFile) {
        for (of, window) in plotWindows where of.hdu.file == file.id { window.controller.close() }
    }
}

enum ImagePlot {
    case profile, calibration, pixels
}

extension FITSHDU {
    /// Whether there is something with two dimensions to show.
    var isImage: Bool {
        if case .image(let axes, _) = content { return axes.count >= 2 && hasData }
        return false
    }

    var isTable: Bool { if case .table = content { return true } else { return false } }

    var summary: String {
        switch content {
        case .image(let axes, let bitpix):
            guard hasData else { return "No data" }
            return axes.map(String.init).joined(separator: " × ") + (bitpix < 0 ? ", float\(-bitpix)" : ", int\(bitpix)")
        case .table(let rows, let columns):
            return "\(rows) row\(rows == 1 ? "" : "s") × \(columns.count) column\(columns.count == 1 ? "" : "s")"
        }
    }

    var symbol: String {
        switch content {
        case .image: return isImage ? "photo" : hasData ? "waveform.path.ecg" : "doc.plaintext"
        case .table: return "tablecells"
        }
    }
}

extension FITSColumn {
    /// Of a column in a table that was converted, which has only these.
    var typeName: String {
        if isBinary { return "binary" }
        let type = format.prefix { $0 != "(" }.suffix(1), isList = format.contains("Q")
        let name = ["J": "int32", "K": "int64", "E": "float32", "D": "float64", "L": "logical", "A": "text"][type] ?? format
        return isList ? "\(name) list" : isText || repeatCount == 1 ? name : "\(name) × \(repeatCount)"
    }
}
