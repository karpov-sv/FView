import AppKit
import FITSKit
import SwiftUI

/// Tables of the services that are asked in ADQL: what they have, and the query.
@MainActor @Observable
final class QueryModel {
    /// Of the common ones. Empty for that written by hand.
    var service = TAP.common[0].id {
        didSet { if service != oldValue { forget() } }
    }
    var address = ""
    var search = ""
    /// The one whose columns are listed.
    var table: String? {
        didSet {
            guard table != oldValue else { return }
            (chosen, search) = ([], "")
            if table != nil { forgetQuery() }
        }
    }
    /// Columns to ask for. Empty for all of them.
    var chosen = Set<String>()
    var query = ""
    /// The last one made here: what is changed by hand stays as it is.
    @ObservationIgnored private var made = ""

    private(set) var isLoading = false
    private(set) var problem: String?
    private var tables: [URL: [TAP.Table]] = [:]
    private struct Place: Hashable { let service: URL, table: String }
    private var columns: [Place: [TAP.Column]] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?

    var url: URL? { TAP.address(service.isEmpty ? address : service) }

    private func matches(_ texts: String...) -> Bool {
        let text = texts.joined(separator: " ").lowercased()
        return search.lowercased().split(separator: " ").allSatisfy { text.contains($0) }
    }
    var listedTables: [TAP.Table] { (url.flatMap { tables[$0] } ?? []).filter { matches($0.name, $0.about) } }
    private var allColumns: [TAP.Column] { url.flatMap { url in table.flatMap { columns[Place(service: url, table: $0)] } } ?? [] }
    var listedColumns: [TAP.Column] { allColumns.filter { matches($0.name, $0.about, $0.ucd) } }

    private func forget() {
        (table, search, problem) = (nil, "", nil)
        forgetQuery()
    }

    /// Unless it was changed by hand, as it would be of another table.
    private func forgetQuery() { if query == made { (query, made) = ("", "") } }

    /// After another address is written.
    func open() {
        forget()
        load()
    }

    /// Asks what there is, unless it is known.
    func load(again: Bool = false) {
        task?.cancel()
        (isLoading, problem) = (false, nil)
        guard let url else { return }
        let table = table, place = table.map { Place(service: url, table: $0) }
        guard again || (place.map { columns[$0] == nil } ?? (tables[url] == nil)) else { return }
        isLoading = true
        task = Task {
            do {
                let request = TAP.request(table.map(TAP.columnsQuery) ?? TAP.tablesQuery, to: url, limit: 200_000, isJob: false)
                let (data, _) = try await Self.send(request)
                if let place { columns[place] = try await Task.detached { try TAP.columns(data) }.value } else { tables[url] = try await Task.detached { try TAP.tables(data) }.value }
            } catch {
                if Task.isCancelled { return }
                problem = error.localizedDescription
            }
            if !Task.isCancelled { isLoading = false }
        }
    }

    // MARK: Query

    func compose(_ region: SkyRegion?) -> String {
        guard let table, !allColumns.isEmpty else { return "" }
        return TAP.query(table, columns: allColumns, chosen: chosen, region: region)
    }

    /// Follows what is chosen, unless the query was changed by hand.
    func follow(_ composed: String) {
        guard !composed.isEmpty, query.isEmpty || query == made else { return }
        (query, made) = (composed, composed)
    }

    func reset(_ composed: String) { (query, made) = (composed, composed) }

    // MARK: Network

    /// Leaves the redirections alone, as they tell where a job is.
    private final class Staying: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    static func send(_ request: URLRequest, timeout: Double = 60, follows: Bool = true) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = request
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        var pause = 1.0
        while true {
            let (data, response) = try await URLSession.shared.data(for: request, delegate: follows ? nil : Staying())
            guard let response = response as? HTTPURLResponse else { throw VizieR.Failure("The service is not available") }
            if response.statusCode < 400 { return (data, response) }
            // Too busy to have done anything, which is often only for a moment
            guard response.statusCode == 503, pause < 4 else { throw Refusal(code: response.statusCode, problem: TAP.problem(data)) }
            try await Task.sleep(for: .seconds(pause))
            pause *= 2
        }
    }

    struct Refusal: LocalizedError {
        let code: Int
        let problem: String?
        var errorDescription: String? { problem ?? "The service is not available (\(code))" }
    }

    /// Makes a job of the query and waits for it, however long it takes. It is deleted then, also if cancelled.
    static func run(_ query: String, at service: URL, limit: Int, tell: (String) -> Void) async throws -> Data {
        let made: HTTPURLResponse
        do {
            made = try await send(TAP.request(query, to: service, limit: limit, isJob: true), follows: false).response
        } catch let refusal as Refusal where [404, 405, 501].contains(refusal.code) && refusal.problem == nil {
            // Not all of them have jobs
            return try await send(TAP.request(query, to: service, limit: limit, isJob: false), timeout: 600).data
        }
        guard let job = made.value(forHTTPHeaderField: "Location").flatMap({ TAP.link($0, from: made.url ?? service) }) else { throw VizieR.Failure("The service has not taken the query") }
        defer { Task.detached { _ = try? await send(TAP.delete(job), follows: false) } }
        _ = try await send(TAP.start(job), follows: false)

        let start = Date()
        var wait = 0.5, failures = 0
        while true {
            try await Task.sleep(for: .seconds(wait))
            wait = min(wait * 1.5, 10)
            let state: TAP.Job
            do {
                state = try TAP.job(try await send(URLRequest(url: job)).data, at: job)
                failures = 0
            } catch {
                // It may be only the network, for a moment
                failures += 1
                if Task.isCancelled || failures == 5 { throw error }
                continue
            }
            switch state.state {
            case .done: return try await send(URLRequest(url: state.result), timeout: 300).data
            case .failed: throw VizieR.Failure(state.problem ?? "The query has failed")
            case .waiting, .running:
                let time = Int(Date().timeIntervalSince(start))
                tell((state.state == .running ? "Running…" : "In the queue…") + (time > 2 ? " \(time) s" : ""))
            }
        }
    }
}

extension OnlineData {
    /// The query for what is chosen, around the region if there is one.
    var composedQuery: String { queries.compose(try? region()) }

    func fetchQuery() {
        start { [self] in
            let query = queries.query.trimmingCharacters(in: .whitespacesAndNewlines), limit = limit, window = window
            guard let url = queries.url else { throw VizieR.Failure("Give the address of a service") }
            guard !query.isEmpty else { throw VizieR.Failure("Choose a table, or write a query") }
            status = "Sending the query…"
            let data = try await QueryModel.run(query, at: url, limit: limit) { status = $0 }
            let answer = try await Task.detached { try TAP.read(data, name: TAP.name(of: query), limit: limit) }.value
            try Task.checkCancellation()
            status = answer.count == 0 ? "Nothing found" : "\(answer.count) row\(answer.count == 1 ? "" : "s")" + (answer.isCut ? ". There may be more" : "")
            if let file = answer.file { show(file, name: file.url.lastPathComponent, in: window, isMarked: true) }
        }
    }
}

struct QueryView: View {
    let model: OnlineData
    @Bindable var queries: QueryModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Service", selection: $queries.service) {
                    ForEach(TAP.common) { Text($0.name).tag($0.id) }
                    Divider()
                    Text("Other").tag("")
                }
                .fixedSize()
                if queries.service.isEmpty {
                    TextField("Address", text: $queries.address, prompt: Text("https://example.org/tap")).textFieldStyle(.roundedBorder).labelsHidden().onSubmit { queries.open() }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            HStack {
                if let table = queries.table {
                    Button { queries.table = nil } label: { Label("Tables", systemImage: "chevron.left") }.help("Back to the tables of the service")
                    Text(table).lineLimit(1).truncationMode(.middle).help(table)
                    Spacer(minLength: 0)
                }
                TextField("Search", text: $queries.search, prompt: Text(queries.table == nil ? "Search the tables" : "Search the columns")).textFieldStyle(.roundedBorder).labelsHidden()
                    .frame(minWidth: 120, maxWidth: queries.table == nil ? .infinity : 180)
            }
            .padding([.horizontal, .bottom], 8)
            Divider()
            list.frame(minHeight: 80, maxHeight: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                QueryEditor(text: $queries.query).frame(height: 110).overlay { Rectangle().strokeBorder(.separator) }
                HStack {
                    Picker("At most", selection: Bindable(model).limit) { ForEach([1000, 10_000, 100_000, 1_000_000], id: \.self) { Text("\($0) rows").tag($0) } }.fixedSize()
                    Spacer()
                    Button("Reset Query") { queries.reset(model.composedQuery) }.disabled(model.composedQuery.isEmpty || model.composedQuery == queries.query)
                        .help("Makes it anew for the table, the columns and the region. A query changed by hand does not follow them")
                }
                Toggle("Mark over the image", isOn: Bindable(model).marks).help("In the front window, if it has an image with coordinates, and the rows have positions")
                FetchBar(model: model) { model.fetchQuery() }
            }
            .padding(12)
        }
        .onAppear {
            queries.load()
            queries.follow(model.composedQuery)
        }
        .onChange(of: queries.service) { queries.load() }
        .onChange(of: queries.table) { queries.load() }
        .onChange(of: model.composedQuery) { queries.follow(model.composedQuery) }
    }

    @ViewBuilder private var list: some View {
        if queries.isLoading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let problem = queries.problem {
            VStack(spacing: 8) {
                Text(problem).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(6).textSelection(.enabled)
                Button("Try Again") { queries.load(again: true) }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if queries.table == nil {
            List(queries.listedTables, selection: Binding(get: { nil as String? }, set: { name in
                // The list is not to go while it tells of the selection
                if let name { Task { queries.table = name } }
            })) { table in
                VStack(alignment: .leading, spacing: 1) {
                    Text(table.name).lineLimit(1).truncationMode(.middle)
                    if !table.about.isEmpty { Text(table.about).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                .help(table.about)
            }
        } else {
            List(queries.listedColumns, selection: $queries.chosen) { column in
                HStack {
                    Text(column.name).lineLimit(1).layoutPriority(1)
                    if !column.unit.isEmpty { Text(column.unit).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
                    Spacer()
                    Text(column.about).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .help(column.about)
            }
            .help("Select the columns to ask for, with ⌘ or ⇧ for several. All of them if none is selected")
        }
    }
}

/// Plain text, where quotes and dashes stay as they are typed.
private struct QueryEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isRichText = false
        view.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.allowsUndo = true
        view.textContainerInset = NSSize(width: 2, height: 4)
        view.setAccessibilityLabel("Query")
        view.delegate = context.coordinator
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        if let view = scroll.documentView as? NSTextView, view.string != text { view.string = text }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: QueryEditor
        init(_ parent: QueryEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) { if let view = notification.object as? NSTextView { parent.text = view.string } }
    }
}
