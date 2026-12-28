import FITSKit
import Foundation
import Observation

/// What is chosen in the Settings window: how files and windows are when opened, what is changed there later being for them only.
/// Only how the windows are laid out is remembered by itself.
@MainActor @Observable
final class AppSettings {
    static let shared = AppSettings()

    struct Line: Codable, Identifiable {
        var id = UUID()
        var label = ""
        /// In Angstroms, as for `SpectralLines`. Zero until it is given.
        var wavelength = 0.0
        /// The name of its button.
        var set = Line.usual
        /// The same for all the lines of a set.
        var isFixed = false

        static let usual = "Custom"
    }

    /// As saved, when there were no sets too.
    private struct SavedLine: Decodable {
        let label: String
        let wavelength: Double
        let set: String?
        let isFixed: Bool?
        var line: Line { Line(label: label, wavelength: wavelength, set: set ?? Line.usual, isFixed: isFixed ?? false) }
    }

    @ObservationIgnored private let defaults = UserDefaults.standard

    /// Whether to open the windows of the last time again.
    var reopensWindows: Bool {
        didSet { defaults.set(reopensWindows, forKey: "reopensWindows") }
    }

    /// Whether files are opened in the window that is there, and not each in its own.
    var opensTogether: Bool {
        didSet { defaults.set(opensTogether, forKey: "opensTogether") }
    }

    /// Where catalogues are taken from. Nil for the first one that answers.
    var vizierServer: VizieR.Server? {
        didSet { defaults.set(vizierServer?.rawValue, forKey: "vizierServer") }
    }

    // MARK: Remembered

    /// Whether the inspector was open.
    var showsInspector: Bool {
        didSet { defaults.set(showsInspector, forKey: "showsInspector") }
    }

    /// Of the contents of the last window.
    @ObservationIgnored var windowSize: CGSize? {
        didSet { defaults.set(windowSize.map { [Double($0.width), Double($0.height)] }, forKey: "windowSize") }
    }

    // MARK: Images

    /// Whether images are first shown with the grid of coordinates, and with the arrows to the north and the east.
    var showsGrid: Bool {
        didSet { defaults.set(showsGrid, forKey: "defaultGrid") }
    }
    var showsCompass: Bool {
        didSet { defaults.set(showsCompass, forKey: "defaultCompass") }
    }

    var showsPanner: Bool {
        didSet { defaults.set(showsPanner, forKey: "defaultPanner") }
    }
    /// Of the marks of a catalogue, next to the pointer.
    var showsMarkDetails: Bool {
        didSet { defaults.set(showsMarkDetails, forKey: "defaultMarkDetails") }
    }
    /// Whether circles are to be centred on the source.
    var centersOnSource: Bool {
        didSet { defaults.set(centersOnSource, forKey: "defaultCentering") }
    }
    /// In seconds.
    var blinkInterval: Double {
        didSet { defaults.set(blinkInterval, forKey: "defaultBlinkInterval") }
    }

    /// How images are shown at first.
    var display: DisplaySettings {
        didSet {
            defaults.set(display.interval?.rawValue, forKey: "defaultCuts")
            defaults.set(display.isLocal, forKey: "defaultLocal")
            defaults.set(display.stretch.rawValue, forKey: "defaultStretch")
            defaults.set(display.colormap.rawValue, forKey: "defaultColours")
            defaults.set(display.isInverted, forKey: "defaultInverted")
        }
    }

    // MARK: Plots

    var showsPlotGrid: Bool {
        didSet { defaults.set(showsPlotGrid, forKey: "defaultPlotGrid") }
    }
    /// What is added to the light curves of alerts.
    var showsDates: Bool {
        didSet { defaults.set(showsDates, forKey: "defaultDates") }
    }
    var showsForced: Bool {
        didSet { defaults.set(showsForced, forKey: "defaultForced") }
    }
    var showsLimits: Bool {
        didSet { defaults.set(showsLimits, forKey: "defaultLimits") }
    }
    /// The spectra of a group.
    var overplots: Bool {
        didSet { defaults.set(overplots, forKey: "defaultOverplot") }
    }
    var normalizes: Bool {
        didSet { defaults.set(normalizes, forKey: "defaultNormalize") }
    }
    var spreads: Bool {
        didSet { defaults.set(spreads, forKey: "defaultSpread") }
    }
    /// The profiles of the images side by side.
    var overplotsProfiles: Bool {
        didSet { defaults.set(overplotsProfiles, forKey: "defaultOverplotProfiles") }
    }
    var normalizesProfiles: Bool {
        didSet { defaults.set(normalizesProfiles, forKey: "defaultNormalizeProfiles") }
    }

    // MARK: Spectral lines

    var lines: [Line] {
        didSet {
            defaults.set(try? JSONEncoder().encode(lines), forKey: "customLines")
            lineSets = Self.sets(of: lines)
        }
    }
    /// The same lines by their sets.
    private(set) var lineSets: [LineSet]

    private static func sets(of lines: [Line]) -> [LineSet] {
        var sets: [LineSet] = [], places: [String: Int] = [:]
        for line in lines where line.wavelength > 0 && line.wavelength.isFinite {
            let name = line.set.isEmpty ? Line.usual : line.set, i = places[name] ?? sets.count
            if i == sets.count {
                sets.append(LineSet(name: name, isFixed: line.isFixed))
                places[name] = i
            }
            sets[i].lines.append((line.label, line.wavelength))
        }
        return sets
    }

    /// Those that are there already are left out.
    func add(_ sets: [LineSet]) {
        var known = Set(lines.map { "\($0.set)\n\($0.label)\n\($0.wavelength)" }), new = lines
        for set in sets {
            let isFixed = new.first { $0.set == set.name }?.isFixed ?? set.isFixed
            for line in set.lines where known.insert("\(set.name)\n\(line.label)\n\(line.wavelength)").inserted {
                new.append(Line(label: line.label, wavelength: line.wavelength, set: set.name, isFixed: isFixed))
            }
        }
        lines = new
    }

    /// The groups of lines to choose from: those that are always there, and those of the user.
    var lineGroups: [SpectralLines] { SpectralLines.all + ownLineGroups }

    var ownLineGroups: [SpectralLines] {
        // Groups are known by their names
        lineSets.map { set in SpectralLines(name: SpectralLines.all.contains { $0.name == set.name } ? set.name + " (own)" : set.name, isSky: set.isFixed, lines: set.lines) }
    }

    private init() {
        let defaults = UserDefaults.standard
        func choice<T: RawRepresentable<String>>(_ key: String, _ other: T) -> T { defaults.string(forKey: key).flatMap(T.init) ?? other }
        func flag(_ key: String, _ other: Bool = false) -> Bool { defaults.object(forKey: key) as? Bool ?? other }
        reopensWindows = defaults.bool(forKey: "reopensWindows")
        opensTogether = defaults.object(forKey: "opensTogether") as? Bool ?? true
        vizierServer = defaults.string(forKey: "vizierServer").flatMap(VizieR.Server.init)
        showsInspector = defaults.bool(forKey: "showsInspector")
        showsGrid = defaults.bool(forKey: "defaultGrid")
        showsCompass = defaults.bool(forKey: "defaultCompass")
        showsPanner = flag("defaultPanner", true)
        showsMarkDetails = flag("defaultMarkDetails", true)
        centersOnSource = flag("defaultCentering", true)
        let interval = defaults.double(forKey: "defaultBlinkInterval")
        blinkInterval = ViewerModel.blinkIntervals.contains(interval) ? interval : 0.5
        showsPlotGrid = flag("defaultPlotGrid", true)
        showsDates = flag("defaultDates", false)
        showsForced = flag("defaultForced", true)
        showsLimits = flag("defaultLimits", true)
        overplots = flag("defaultOverplot")
        normalizes = flag("defaultNormalize")
        spreads = flag("defaultSpread")
        overplotsProfiles = flag("defaultOverplotProfiles", true)
        normalizesProfiles = flag("defaultNormalizeProfiles")
        if let size = defaults.array(forKey: "windowSize") as? [Double], size.count == 2, size.allSatisfy({ $0 >= 200 && $0 < 100_000 }) {
            windowSize = CGSize(width: size[0], height: size[1])
        }
        display = DisplaySettings(interval: choice("defaultCuts", DisplayInterval.zscale), isLocal: defaults.bool(forKey: "defaultLocal"), stretch: choice("defaultStretch", .linear),
                                  colormap: choice("defaultColours", .grey), isInverted: defaults.bool(forKey: "defaultInverted"))
        let lines = defaults.data(forKey: "customLines").flatMap { try? JSONDecoder().decode([SavedLine].self, from: $0) }?.map(\.line) ?? []
        self.lines = lines
        lineSets = Self.sets(of: lines)
        // For AppKit to save the windows whatever the settings of the system are. `DocumentController` decides on opening them
        defaults.set(true, forKey: "NSQuitAlwaysKeepsWindows")
    }
}
