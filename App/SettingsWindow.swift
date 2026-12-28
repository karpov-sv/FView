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
        add("Spectral Lines", "waveform.path.ecg", 460, LineSettings(settings: settings))

        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isRestorable = false
        window.center()
        super.init(window: window)
    }

    func showLines() {
        showWindow(nil)
        if let tabs = contentViewController as? NSTabViewController { tabs.selectedTabViewItemIndex = tabs.tabViewItems.count - 1 }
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
    /// The set to be cleared once that is confirmed, or an empty name for all of them.
    @State private var clearing: String?
    @State private var problem: String?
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
                TableColumn("Set") { line in
                    TextField("Set", text: binding(line, \.set), prompt: Text(AppSettings.Line.usual)).labelsHidden()
                }
                TableColumn("Fixed") { line in
                    Toggle("Fixed", isOn: Binding(get: { line.isFixed }, set: { fix(line.set, $0) })).labelsHidden()
                        .help("Whether the lines of this set stay in place whatever the redshift, as those of the sky and of lamps")
                }
                .width(40)
            }
            HStack {
                Button { add() } label: { Image(systemName: "plus").frame(width: 14, height: 14) }.help("Add a line")
                Button { remove() } label: { Image(systemName: "minus").frame(width: 14, height: 14) }
                    .help("Remove the selected lines")
                    .disabled(selection.isEmpty)
                Menu("Add Set") {
                    ForEach(LineSet.extended, id: \.name) { set in
                        Button("\(set.name) (\(set.lines.count))") { settings.add([set]) }.disabled(names.contains(set.name))
                    }
                }
                .fixedSize()
                .help("Add a set of common lines, which can then be changed")
                Spacer()
                Button("Load…") { load() }.help("Add the lines of a text file: a wavelength and a name in each row, as in the lists of IRAF")
                Button("Save…") { save() }.disabled(settings.lineSets.isEmpty).help("Save all the lines to a text file")
                Menu("Clear") {
                    ForEach(names, id: \.self) { name in Button(name) { clearing = name } }
                    Divider()
                    Button("All") { clearing = "" }
                }
                .fixedSize()
                .disabled(settings.lines.isEmpty)
            }
            Text("Each set has a button over spectra, in the menu More if there are many. Wavelengths are at rest: in air, or in vacuum below 2000 Å.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .confirmationDialog(clearing.map { $0.isEmpty ? "Remove all the lines?" : "Remove the lines of “\($0)”?" } ?? "", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
                            presenting: clearing) { name in
            Button("Remove", role: .destructive) {
                settings.lines.removeAll { name.isEmpty || self.name(of: $0) == name }
                selection = []
            }
        } message: { _ in Text("Those changed by hand are lost, unless they are saved to a file.") }
        .alert("The lines could not be read or saved", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }), presenting: problem) { _ in } message: { Text($0) }
    }

    private func name(of line: AppSettings.Line) -> String { line.set.isEmpty ? AppSettings.Line.usual : line.set }

    /// Of the sets, in their order.
    private var names: [String] {
        var known: Set<String> = []
        return settings.lines.map(name).filter { known.insert($0).inserted }
    }

    private func fix(_ set: String, _ isFixed: Bool) {
        var lines = settings.lines
        for i in lines.indices where lines[i].set == set { lines[i].isFixed = isFixed }
        settings.lines = lines
    }

    /// By the identifier, as a field may still be there after its line is removed.
    private func binding<T>(_ line: AppSettings.Line, _ path: WritableKeyPath<AppSettings.Line, T>) -> Binding<T> {
        Binding(get: { (settings.lines.first { $0.id == line.id } ?? line)[keyPath: path] }, set: { new in
            if let i = settings.lines.firstIndex(where: { $0.id == line.id }) { settings.lines[i][keyPath: path] = new }
        })
    }

    private func add() {
        // In the set of the one selected
        let near = settings.lines.last { selection.contains($0.id) }
        let line = AppSettings.Line(set: near?.set ?? AppSettings.Line.usual, isFixed: near?.isFixed ?? false)
        settings.lines.insert(line, at: near.flatMap { near in settings.lines.firstIndex { $0.id == near.id } }.map { $0 + 1 } ?? settings.lines.count)
        selection = [line.id]
        // Once its field is there
        DispatchQueue.main.async { named = line.id }
    }

    private func remove() {
        settings.lines.removeAll { selection.contains($0.id) }
        selection = []
    }

    // MARK: Files

    private func load() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.message = "Choose lists of lines"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            do {
                let data = try Data(contentsOf: url), text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                let sets = LineSet.parse(text, name: url.deletingPathExtension().lastPathComponent)
                if sets.isEmpty { problem = "There are no lines in \(url.lastPathComponent)." } else { settings.add(sets) }
            } catch { problem = error.localizedDescription }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Spectral lines.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Data(LineSet.text(settings.lineSets).utf8).write(to: url, options: .atomic) } catch { problem = error.localizedDescription }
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
