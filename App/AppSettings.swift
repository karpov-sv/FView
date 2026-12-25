import FITSKit
import Foundation
import Observation

/// What is chosen in the Settings window. Other choices, as the grid of the plots, are remembered where they are made.
@MainActor @Observable
final class AppSettings {
    static let shared = AppSettings()

    struct Line: Codable, Identifiable {
        var id = UUID()
        var label = ""
        /// In Angstroms, as for `SpectralLines`. Zero until it is given.
        var wavelength = 0.0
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

    /// Whether new windows have the pane on the right open.
    var showsInspector: Bool {
        didSet { defaults.set(showsInspector, forKey: "showsInspector") }
    }

    /// Whether images are first shown with the grid of coordinates, and with the arrows to the north and the east.
    var showsGrid: Bool {
        didSet { defaults.set(showsGrid, forKey: "defaultGrid") }
    }
    var showsCompass: Bool {
        didSet { defaults.set(showsCompass, forKey: "defaultCompass") }
    }

    /// How the images of a file are shown at first.
    var display: DisplaySettings {
        didSet {
            defaults.set(display.interval?.rawValue, forKey: "defaultCuts")
            defaults.set(display.isLocal, forKey: "defaultLocal")
            defaults.set(display.stretch.rawValue, forKey: "defaultStretch")
            defaults.set(display.colormap.rawValue, forKey: "defaultColours")
            defaults.set(display.isInverted, forKey: "defaultInverted")
        }
    }

    var lines: [Line] {
        didSet { defaults.set(try? JSONEncoder().encode(lines), forKey: "customLines") }
    }

    /// The groups of lines to choose from: those that are always there, and the custom ones.
    var lineGroups: [SpectralLines] {
        let own = lines.filter { $0.wavelength > 0 && $0.wavelength.isFinite }
        return SpectralLines.all + (own.isEmpty ? [] : [SpectralLines(name: "Custom", lines: own.map { ($0.label, $0.wavelength) })])
    }

    private init() {
        let defaults = UserDefaults.standard
        func choice<T: RawRepresentable<String>>(_ key: String, _ other: T) -> T { defaults.string(forKey: key).flatMap(T.init) ?? other }
        reopensWindows = defaults.bool(forKey: "reopensWindows")
        opensTogether = defaults.object(forKey: "opensTogether") as? Bool ?? true
        showsInspector = defaults.bool(forKey: "showsInspector")
        showsGrid = defaults.bool(forKey: "defaultGrid")
        showsCompass = defaults.bool(forKey: "defaultCompass")
        display = DisplaySettings(interval: choice("defaultCuts", DisplayInterval.zscale), isLocal: defaults.bool(forKey: "defaultLocal"), stretch: choice("defaultStretch", .linear),
                                  colormap: choice("defaultColours", .grey), isInverted: defaults.bool(forKey: "defaultInverted"))
        lines = defaults.data(forKey: "customLines").flatMap { try? JSONDecoder().decode([Line].self, from: $0) } ?? []
        // For AppKit to save the windows whatever the settings of the system are. `DocumentController` decides on opening them
        defaults.set(true, forKey: "NSQuitAlwaysKeepsWindows")
    }
}
