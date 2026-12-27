import AppKit
import FITSKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private init() {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        func add(_ title: String, _ symbol: String, _ height: CGFloat, _ view: some View) {
            let controller = NSHostingController(rootView: view.frame(width: 460, height: height))
            controller.title = title
            controller.preferredContentSize = NSSize(width: 460, height: height)
            let item = NSTabViewItem(viewController: controller)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            tabs.addTabViewItem(item)
        }
        let settings = AppSettings.shared
        add("General", "gearshape", 225, GeneralSettings(settings: settings))
        add("Images", "photo", 540, ImageSettings(settings: settings))
        add("Plots", "chart.xyaxis.line", 565, PlotSettings(settings: settings))
        add("Spectral Lines", "waveform.path.ecg", 380, LineSettings(settings: settings))

        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isRestorable = false
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

private struct GeneralSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Toggle(isOn: $settings.opensTogether) {
                Text("Open files in the same window")
                Text("Otherwise each gets a window of its own")
            }
            Toggle(isOn: $settings.reopensWindows) {
                Text("Reopen windows when starting")
                Text("Those that were open when FView was quit")
            }
            Picker(selection: $settings.vizierServer) {
                Text("Automatic").tag(VizieR.Server?.none)
                ForEach(VizieR.Server.allCases, id: \.self) { Text($0.name).tag(VizieR.Server?.some($0)) }
            } label: {
                Text("VizieR server")
                Text("Automatic takes the first one that answers")
            }
        }
        .formStyle(.grouped)
    }
}

private struct ImageSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Section {
                Picker("Cuts", selection: $settings.display.interval) { CutsChoices() }
                Toggle(isOn: $settings.display.isLocal) {
                    Text("Local")
                    Text("Cuts for the part of the image in sight")
                }
                Picker("Stretch", selection: $settings.display.stretch) { StretchChoices() }
                Picker("Colours", selection: $settings.display.colormap) { ColourChoices() }
                Toggle("Invert", isOn: $settings.display.isInverted)
            } footer: {
                Text("For images not shown yet. Each then has its own").font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Coordinate grid", isOn: $settings.showsGrid)
                Toggle("North and east arrows", isOn: $settings.showsCompass)
                Toggle("Panner", isOn: $settings.showsPanner)
                Toggle("Details of marks at the pointer", isOn: $settings.showsMarkDetails)
                Toggle("Centre circles on the source", isOn: $settings.centersOnSource)
                Picker("Blink every", selection: $settings.blinkInterval) { BlinkChoices() }
            } footer: {
                Text("For windows opened from now on").font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct PlotSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Section {
                Toggle("Grid", isOn: $settings.showsPlotGrid)
                Toggle("Dates in light curves", isOn: $settings.showsDates)
            }
            Section("Light curves of alerts") {
                Toggle("Forced photometry", isOn: $settings.showsForced)
                Toggle("Upper limits", isOn: $settings.showsLimits)
            }
            Section("Spectra and light curves of a group") {
                Toggle("Overplot", isOn: $settings.overplots)
                Toggle("Normalise", isOn: $settings.normalizes)
                Toggle("Spread", isOn: $settings.spreads)
            }
            Section {
                Toggle("Overplot", isOn: $settings.overplotsProfiles)
                Toggle("Normalise", isOn: $settings.normalizesProfiles)
            } header: {
                Text("Profiles of images side by side")
            } footer: {
                Text("For windows and plots opened from now on").font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct LineSettings: View {
    let settings: AppSettings
    @State private var selection: Set<UUID> = []
    /// The line whose name is being typed.
    @FocusState private var named: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Table(settings.lines, selection: $selection) {
                TableColumn("Name") { line in
                    TextField("Name", text: binding(line, \.label), prompt: Text("Name")).labelsHidden().focused($named, equals: line.id)
                }
                TableColumn("Wavelength, Å") { line in
                    TextField("Wavelength", value: binding(line, \.wavelength), format: DecimalStyle(digits: 4))
                        .labelsHidden()
                        .monospacedDigit()
                }
            }
            HStack {
                Button { add() } label: { Image(systemName: "plus").frame(width: 14, height: 14) }.help("Add a line")
                Button { remove() } label: { Image(systemName: "minus").frame(width: 14, height: 14) }
                    .help("Remove the selected lines")
                    .disabled(selection.isEmpty)
            }
            Text("Shown on spectra by the button Custom, and moved with the object. Wavelengths are at rest: in air, or in vacuum below 2000 Å.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
    }

    /// By the identifier, as a field may still be there after its line is removed.
    private func binding<T>(_ line: AppSettings.Line, _ path: WritableKeyPath<AppSettings.Line, T>) -> Binding<T> {
        Binding(get: { (settings.lines.first { $0.id == line.id } ?? line)[keyPath: path] }, set: { new in
            if let i = settings.lines.firstIndex(where: { $0.id == line.id }) { settings.lines[i][keyPath: path] = new }
        })
    }

    private func add() {
        let line = AppSettings.Line()
        settings.lines.append(line)
        selection = [line.id]
        // Once its field is there
        DispatchQueue.main.async { named = line.id }
    }

    private func remove() {
        settings.lines.removeAll { selection.contains($0.id) }
        selection = []
    }
}

// The same in the window of an image

struct CutsChoices: View {
    var body: some View {
        ForEach(DisplayInterval.allCases, id: \.self) { Text($0.title).tag(DisplayInterval?.some($0)) }
    }
}

extension DisplayInterval {
    var title: String {
        switch self {
        case .zscale: "Zscale"
        case .percentile: "99%"
        case .minmax: "Full"
        }
    }
}

struct StretchChoices: View {
    var body: some View { ForEach(DisplayStretch.allCases, id: \.self) { Text($0.rawValue.capitalized) } }
}

struct ColourChoices: View {
    var body: some View { ForEach(Colormap.allCases, id: \.self) { Text($0.rawValue.capitalized) } }
}
