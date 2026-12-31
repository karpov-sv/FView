import AppKit
import FITSKit
import SwiftUI

/// Gets data on a region of the sky from the services that have them. The region is the same for whatever is asked for.
@MainActor
final class OnlineDataWindowController: NSWindowController, NSWindowDelegate {
    static let shared = OnlineDataWindowController()
    private let model = OnlineData()

    private init() {
        let controller = NSHostingController(rootView: OnlineDataView(model: model))
        controller.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 600), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 480, height: 600))
        window.contentMinSize = NSSize(width: 440, height: 420)
        window.title = "Online Data"
        window.isRestorable = false
        window.center()
        super.init(window: window)
        window.delegate = self
        windowFrameAutosaveName = "Online Data"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowDidBecomeKey(_ notification: Notification) { model.followImage() }
}

@MainActor @Observable
final class OnlineData {
    enum Unit: Double, CaseIterable {
        case seconds = 3600, minutes = 60, degrees = 1
        var title: String { self == .seconds ? "arcsec" : self == .minutes ? "arcmin" : "deg" }
    }

    enum Kind: String, CaseIterable {
        case catalogues = "Catalogues", images = "Images", tess = "TESS", tables = "TAP"
    }

    var kind = Kind.catalogues {
        didSet { if kind != oldValue { (status, problem) = ("", nil) } }
    }

    // MARK: Region

    var position = ""
    var radius = 10.0
    var unit = Unit.minutes

    /// What was found by a name, while its position is still the one there.
    var found: String? { object.flatMap { $0.position == position ? $0.about : nil } }
    private var object: (position: String, about: String)?
    var isNamed: Bool { NameService.isName(position) }

    // MARK: Catalogues

    /// Those to get, as written: their numbers in VizieR, with commas between them.
    var catalogue = VizieR.common[0].id
    var constraints = ""
    var limit = 10_000
    var hasAllColumns = false
    /// Whether to mark what was found over the image, instead of going to the table. Of several, it is the first one.
    var marks = true

    // MARK: Tables

    let queries = QueryModel()

    // MARK: TESS

    let tess = TESSData()

    // MARK: Images

    var search = ""
    /// The surveys that have a region, if they were asked for.
    var registry: (region: SkyRegion, surveys: [HiPS.Survey])?
    /// Those to get, as written: identifiers with commas between them.
    var survey = "CDS/P/DSS2/red"
    /// Pixels for a side.
    var imageLimit = 2000
    /// Whether to ask for the pixels of the image in the window, instead of a region.
    var hasSameGrid = false {
        didSet { if hasSameGrid { takeRegion(isQuiet: true) } }
    }
    /// Whether to show it at the same place as the image in the window, in one group with it.
    var compares = true

    // MARK: Fetching

    var status = ""
    var problem: String?
    private(set) var isFetching = false
    @ObservationIgnored private var task: Task<Void, Never>?
    /// What was taken from an image, to be replaced by that of another one unless changed by hand.
    @ObservationIgnored private var taken: (position: String, radius: Double, unit: Unit)?
    /// The one that answered last, to start with. The others may be down.
    private static var working: VizieR.Server?
    private static var workingNames: NameService?

    /// The images that those from the surveys were asked for.
    @ObservationIgnored let origins = NSMapTable<OpenFile, ImageModel>.weakToWeakObjects()

    var window: DocumentWindowController? { DocumentWindowController.all.first }
    /// The image in the window, or the one that it was asked for if it is from a survey: otherwise the region would grow each time.
    var image: ImageModel? {
        guard let viewer = window?.viewer, let shown = viewer.image else { return nil }
        guard let origin = origins.object(forKey: viewer.current), viewer.reference(of: origin) != nil else { return shown }
        return origin
    }

    func followImage() {
        guard !isFetching, position.isEmpty || taken.map({ $0 == (position, radius, unit) }) == true, image?.sky != nil else { return }
        takeRegion(isQuiet: true)
    }

    func takeRegion(isQuiet: Bool = false) {
        guard let image, let sky = image.sky, let region = sky.region(width: image.width, height: image.height) else {
            if !isQuiet { problem = image == nil ? "There is no image in the front window" : "The image has no coordinates in ICRS or J2000" }
            return
        }
        unit = region.radius >= 1 ? .degrees : region.radius * 60 >= 1 ? .minutes : .seconds
        // Not to lose the corners
        let value = region.radius * unit.rawValue, step = pow(10, floor(log10(value)) - 2)
        radius = (value / step).rounded(.up) * step
        position = region.positionText
        taken = (position, radius, unit)
        if !isQuiet { problem = nil }
    }

    func cancel() { task?.cancel() }

    /// Puts the position of an object in place of its name.
    func find() { start { [self] in try await resolve() } }

    /// Does nothing if there is a position already.
    func resolve() async throws {
        guard isNamed else { return }
        let (answer, service) = try await Self.lookUp(position.trimmingCharacters(in: .whitespaces)) { status = $0 }
        position = SkyRegion(ra: answer.ra, dec: answer.dec, radius: 0).positionText
        object = (position, [answer.name, answer.type].compactMap { $0 }.joined(separator: ", ") + " (\(service.title))")
        status = ""
    }

    /// Finds an object by its name, asking one service after another.
    static func lookUp(_ name: String, tell: (String) -> Void) async throws -> (object: NameService.Object, service: NameService) {
        let services = (workingNames.map { [$0] } ?? []) + NameService.allCases.filter { $0 != workingNames }
        var unknown: [String] = [], failures: [String] = []
        for service in services {
            tell("Asking \(service.title) for \(name)…")
            do {
                // The first one is often down, and there are others
                let answer = try service.read(try await get(service.url(name), timeout: service == .sesame ? 5 : 20))
                workingNames = workingNames ?? service
                guard let answer else {
                    unknown.append(service.title)
                    continue
                }
                workingNames = service
                return (answer, service)
            } catch {
                try Task.checkCancellation()
                failures.append("\(service.title): \(error.localizedDescription)")
            }
        }
        throw VizieR.Failure(((unknown.isEmpty ? [] : ["\(name) is not known to \(unknown.formatted(.list(type: .and)))"]) + failures).joined(separator: "\n"))
    }

    /// As it is written.
    func region() throws -> SkyRegion {
        guard let at = SkyRegion.position(position) else { throw VizieR.Failure("Give the position as 10:00:36.5 +02:12:00, in degrees, or by the name of an object") }
        guard radius > 0, radius / unit.rawValue <= 180 else { throw VizieR.Failure("The radius is wrong") }
        return SkyRegion(ra: at.ra, dec: at.dec, radius: radius / unit.rawValue)
    }

    /// One thing at a time.
    func start(_ body: @escaping @MainActor () async throws -> Void) {
        guard !isFetching else { return }
        (problem, status, isFetching) = (nil, "", true)
        task = Task {
            do { try await body() } catch {
                status = ""
                problem = Task.isCancelled ? nil : error.localizedDescription
            }
            isFetching = false
        }
    }

    static func get(_ url: URL, timeout: Double = 60) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        if let code = (response as? HTTPURLResponse)?.statusCode, code != 200 { throw VizieR.Failure(HiPS.problem(data) ?? "The server is not available (\(code))") }
        return data
    }

    // MARK: Several at once

    static func identifiers(_ text: String) -> [String] {
        var known = Set<String>()
        return text.split { $0 == "," || $0.isWhitespace }.map(String.init).filter { known.insert($0).inserted }
    }

    /// What is selected in a list, being the same as what is written. Those written may be out of the list, as after a search.
    func selection(of text: ReferenceWritableKeyPath<OnlineData, String>, among listed: [String]) -> Binding<Set<String>> {
        Binding {
            Set(Self.identifiers(self[keyPath: text]))
        } set: { new in
            // These keys keep the others. They are those of the click, and not what is pressed by now
            let keys = NSApp.currentEvent?.modifierFlags ?? [], isAdding = !keys.isDisjoint(with: [.command, .shift]), before = Self.identifiers(self[keyPath: text])
            guard new != Set(before).intersection(listed), isAdding || !new.isEmpty else { return }
            let kept = before.filter { new.contains($0) || isAdding && !listed.contains($0) }
            self[keyPath: text] = (kept + listed.filter { new.contains($0) && !kept.contains($0) }).joined(separator: ", ")
        }
    }

    /// Gets several things, a few at a time not to load the servers, and shows them in their order.
    /// - Returns: What went wrong, for those that did.
    func fetchAll<Answer>(_ names: [String], _ fetch: @escaping @MainActor (Int) async throws -> Answer, show: (Answer) -> Void) async throws -> [String] {
        var results: [Int: Result<Answer, Error>] = [:], failures: [String] = [], shown = 0, asked = 0
        await withTaskGroup(of: (Int, Result<Answer, Error>).self) { tasks in
            func ask() {
                guard asked < names.count, !Task.isCancelled else { return }
                let n = asked
                asked += 1
                tasks.addTask { @MainActor in
                    do { return (n, .success(try await fetch(n))) } catch { return (n, .failure(error)) }
                }
            }
            for _ in 0..<3 { ask() }
            for await (n, result) in tasks {
                if Task.isCancelled { break }
                results[n] = result
                while let next = results.removeValue(forKey: shown) {
                    switch next {
                    case .success(let answer): show(answer)
                    case .failure(let error): failures.append((names.count == 1 ? "" : names[shown] + ": ") + error.localizedDescription)
                    }
                    shown += 1
                    if names.count > 1 { status = "\(shown) of \(names.count)…" }
                }
                ask()
            }
            tasks.cancelAll()
        }
        try Task.checkCancellation()
        return failures
    }

    func fetch() {
        start { [self] in
            try await resolve()
            let ids = Self.identifiers(catalogue), region = try region(), window = window
            guard !ids.isEmpty else { throw VizieR.Failure("Choose a catalogue") }
            let queries = try ids.map { try VizieR.Query(catalogue: $0, region: region, constraints: constraints, limit: limit, hasAllColumns: hasAllColumns) }
            if ids.count > 1 { status = "Asking for \(ids.count) catalogues…" }
            var abouts: [String] = [], partial: [String] = [], isFirst = true
            let failures = try await fetchAll(queries.map(\.name)) { n in
                let (answer, server) = try await Self.ask(queries[n]) { if ids.count == 1 { self.status = $0 } }
                return (answer, server, queries[n])
            } show: { answer, server, query in
                let isNamed = ids.count > 1
                abouts.append((isNamed && answer.count > 0 ? query.name + ": " : "") + describe(answer, query, server))
                if let problem = answer.problem { partial.append((isNamed ? query.name + ": " : "") + "Some may be missing: \(problem)") }
                if let file = answer.file {
                    show(file, name: file.url.lastPathComponent, in: window, isMarked: isFirst)
                    isFirst = false
                }
            }
            status = abouts.joined(separator: "\n")
            problem = failures.isEmpty && partial.isEmpty ? nil : (partial + failures).joined(separator: "\n")
        }
    }

    private func describe(_ answer: VizieR.Answer, _ query: VizieR.Query, _ server: VizieR.Server) -> String {
        if answer.count == 0 { return "Nothing found in \(query.name) (\(server.name))" }
        let rows = "\(answer.count) row\(answer.count == 1 ? "" : "s") from \(server.name)"
        return answer.isCut ? rows + (query.isOrdered ? ", the brightest ones. There are more" : ". There are more") : rows
    }

    /// Of the servers that may answer the first one that does.
    static func ask(_ query: VizieR.Query, timeout: Double = 60, tell: (String) -> Void) async throws -> (VizieR.Answer, VizieR.Server) {
        let chosen = AppSettings.shared.vizierServer
        let servers = chosen.map { [$0] } ?? (working.map { [$0] } ?? []) + VizieR.Server.allCases.filter { $0 != working }
        var failures: [String] = []
        for server in servers {
            tell("Asking \(server.name)…")
            do {
                let data = try await get(query.url(on: server), timeout: timeout)
                let name = query.name
                let answer = try await Task.detached { try VizieR.read(data, name: name) }.value
                working = server
                return (answer, server)
            } catch {
                try Task.checkCancellation()
                if (error as? VizieR.Failure)?.isMistake == true { throw error }
                failures.append(servers.count == 1 ? error.localizedDescription : "\(server.name): \(error.localizedDescription)")
            }
        }
        throw VizieR.Failure(failures.joined(separator: "\n"))
    }

    func show(_ file: FITSFile, name: String, in window: DocumentWindowController?, isMarked: Bool) {
        func hasPositions(_ hdu: FITSHDU) -> Bool {
            guard case .table(_, let columns) = hdu.content else { return false }
            return PositionKind.sky.columns(in: columns) != nil
        }
        guard marks, let window, let viewer = Optional(window.viewer), viewer.image?.sky != nil, file.hdus.contains(where: hasPositions) else { return Document.show(file, name: name) }
        Document.show(file, name: name, in: window, staysBehind: true) { file in
            guard isMarked else { return }
            let tables = file.catalogues
            if let hdu = tables.first(where: hasPositions) ?? tables.first { viewer.mark(hdu, of: file) }
        }
    }
}

private struct OnlineDataView: View {
    @Bindable var model: OnlineData

    var body: some View {
        VStack(spacing: 0) {
            RegionView(model: model).padding(12).disabled(model.kind == .images && model.hasSameGrid)
            Picker("Data", selection: $model.kind) { ForEach(OnlineData.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.bottom, 10).disabled(model.isFetching)
            Divider()
            switch model.kind {
            case .catalogues: CataloguesView(model: model)
            case .images: ImagesView(model: model)
            case .tess: TESSView(model: model, tess: model.tess)
            case .tables: QueryView(model: model, queries: model.queries)
            }
        }
    }
}

/// What part of the sky to ask about.
private struct RegionView: View {
    @Bindable var model: OnlineData

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, verticalSpacing: 8) {
            GridRow {
                Text("Position").gridColumnAlignment(.trailing)
                HStack {
                    TextField("Position", text: $model.position, prompt: Text("10:00:36.5 +02:12:00 or M 31")).textFieldStyle(.roundedBorder).labelsHidden()
                        .help("Right ascension and declination in ICRS, as 10:00:36.5 +02:12:00 or 150.152 2.2, or the name of an object")
                    Button("Find") { model.find() }.disabled(!model.isNamed || model.isFetching)
                        .help("Find the position of the object by its name, in Sesame (SIMBAD, NED and VizieR), MAST or NED. Fetching does that too")
                    Button("From Image") { model.takeRegion() }.help("The circle around the image in the front window")
                }
            }
            if let found = model.found {
                GridRow {
                    Text("")
                    Text(found).font(.callout).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                }
            }
            // Of TESS, it is for a single star
            if model.kind != .tess { GridRow {
                Text("Radius")
                HStack {
                    TextField("Radius", value: $model.radius, format: .number.grouping(.never).precision(.significantDigits(1...5))).textFieldStyle(.roundedBorder).labelsHidden().frame(width: 70)
                    Picker("Unit", selection: $model.unit) { ForEach(OnlineData.Unit.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().fixedSize()
                }
            } }
        }
    }
}

private struct CataloguesView: View {
    @Bindable var model: OnlineData

    var body: some View {
        VStack(spacing: 0) {
            List(VizieR.common, selection: model.selection(of: \.catalogue, among: VizieR.common.map(\.id))) { catalogue in
                HStack {
                    Text(catalogue.name)
                    Text(catalogue.about).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text(catalogue.id).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leadingFirstTextBaseline, verticalSpacing: 8) {
                    GridRow {
                        Text("Catalogues").gridColumnAlignment(.trailing)
                        TextField("Catalogues", text: $model.catalogue, prompt: Text("J/A+A/600/A1")).textFieldStyle(.roundedBorder).labelsHidden()
                            .help("Those selected in the list, with ⌘ or ⇧ for several. Any catalogue of VizieR can be given, or one of its tables, as II/246 or II/246/out, with commas between them")
                    }
                    GridRow {
                        Text("Only with")
                        TextField("Only with", text: $model.constraints, prompt: Text("Gmag<18, Plx>1")).textFieldStyle(.roundedBorder).labelsHidden()
                            .help("Conditions on the columns, separated by commas. If there are several catalogues, all have to have these columns")
                    }
                    GridRow {
                        Text("At most")
                        HStack {
                            Picker("At most", selection: $model.limit) { ForEach([1000, 10_000, 100_000, 1_000_000], id: \.self) { Text("\($0) rows").tag($0) } }.labelsHidden().fixedSize()
                            Toggle("All columns", isOn: $model.hasAllColumns).help("And not only those that VizieR shows by default")
                        }
                    }
                }
                Toggle("Mark over the image", isOn: $model.marks).help("In the front window, if it has an image with coordinates. The table is added to its files. If there are several, the first one is marked, and the others can be chosen in the menu of catalogues")
                FetchBar(model: model) { model.fetch() }
            }
            .padding(12)
        }
    }
}

/// How it goes, and what starts and stops it.
struct FetchBar: View {
    let model: OnlineData
    let fetch: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if model.isFetching { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 2) {
                if !model.status.isEmpty { Text(model.status).foregroundStyle(.secondary) }
                if let problem = model.problem { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if model.isFetching { Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction) } else { Button("Fetch", action: fetch).keyboardShortcut(.defaultAction) }
        }
    }
}
