import AppKit
import FITSKit
import SwiftUI

extension OnlineData {
    /// The surveys to choose from: the common ones, or those found.
    var surveys: [HiPS.Group] {
        let words = search.lowercased().split(separator: " ")
        guard !words.isEmpty else { return HiPS.common }
        func matching(_ surveys: [HiPS.Survey]) -> [HiPS.Survey] {
            surveys.filter { survey in
                let text = (survey.name + " " + survey.id).lowercased()
                return words.allSatisfy { text.contains($0) }
            }
        }
        if let registry { return [HiPS.Group(name: "Surveys of this region", surveys: matching(registry.surveys))] }
        return HiPS.common.map { HiPS.Group(name: $0.name, surveys: matching($0.surveys)) }.filter { !$0.surveys.isEmpty }
    }

    /// The identifiers of those to get.
    var chosen: [String] {
        get {
            var known = Set<String>()
            return survey.split { $0 == "," || $0.isWhitespace }.map(String.init).filter { known.insert($0).inserted }
        }
        set { survey = newValue.joined(separator: ", ") }
    }

    /// Takes what is selected in the list. Those chosen before may be out of it, after a search.
    /// - Parameter isAdding: Whether it is with a key that keeps the others.
    func select(_ new: Set<String>, isAdding: Bool) {
        let listed = surveys.flatMap(\.surveys).map(\.id), before = chosen
        guard new != Set(before).intersection(listed), isAdding || !new.isEmpty else { return }
        let kept = before.filter { new.contains($0) || isAdding && !listed.contains($0) }
        chosen = kept + listed.filter { new.contains($0) && !kept.contains($0) }
    }

    /// What is asked for: around the image if its pixels are to be the same, or else as written.
    private func imageRegion() throws -> SkyRegion {
        guard hasSameGrid else { return try region() }
        guard let image else { throw VizieR.Failure("There is no image in the front window") }
        guard let region = image.sky?.region(width: image.width, height: image.height) else { throw VizieR.Failure("The image has no coordinates in ICRS or J2000") }
        return region
    }

    /// Asks for all the surveys that have the region.
    func findSurveys() {
        start { [self] in
            let region = try imageRegion()
            guard registry?.region != region else { return }
            status = "Looking for surveys…"
            let found = try HiPS.surveys(try await get(HiPS.registry(of: region)))
            registry = (region, found)
            status = "\(found.count) surveys have this region"
        }
    }

    private struct Fetched {
        let file: FITSFile
        /// Of its pixels.
        let about: String
    }

    func fetchImages() {
        start { [self] in
            let ids = chosen, window = window, origin = image, before = origin.flatMap { window?.viewer.reference(of: $0) }
            guard !ids.isEmpty else { throw VizieR.Failure("Choose a survey") }
            var grid: HiPS.Grid?
            if hasSameGrid {
                guard let origin else { throw VizieR.Failure("There is no image in the front window") }
                grid = HiPS.Grid(origin.hdu.header, width: origin.width, height: origin.height)
                if grid == nil { throw VizieR.Failure("The image has no coordinates that the service knows") }
            }
            // The pixels are enough for the service, whatever the coordinates
            let region = grid == nil ? try region() : try? imageRegion(), limit = imageLimit
            status = ids.count == 1 ? "Asking for \(HiPS.name(of: ids[0]))…" : "Asking for \(ids.count) images…"

            var results: [Int: Result<Fetched, Error>] = [:], failures: [String] = [], abouts: [String] = [], shown = 0, asked = 0
            await withTaskGroup(of: (Int, Result<Fetched, Error>).self) { tasks in
                func ask() {
                    guard asked < ids.count, !Task.isCancelled else { return }
                    let n = asked
                    asked += 1
                    tasks.addTask { @MainActor in
                        do { return (n, .success(try await self.fetchImage(ids[n], region: region, grid: grid, limit: limit))) } catch { return (n, .failure(error)) }
                    }
                }
                // Not to load the service with all of them at once
                for _ in 0..<3 { ask() }
                for await (n, result) in tasks {
                    if Task.isCancelled { break }
                    results[n] = result
                    // In the order they were chosen
                    while let next = results.removeValue(forKey: shown) {
                        switch next {
                        case .success(let image):
                            show(image: image.file, in: window, with: before, origin: origin, isFirst: abouts.isEmpty)
                            abouts.append(image.about)
                        case .failure(let error): failures.append((ids.count == 1 ? "" : HiPS.name(of: ids[shown]) + ": ") + error.localizedDescription)
                        }
                        shown += 1
                        if ids.count > 1 { status = "\(shown) of \(ids.count)…" }
                    }
                    ask()
                }
                tasks.cancelAll()
            }
            try Task.checkCancellation()
            problem = failures.isEmpty ? nil : failures.joined(separator: "\n")
            if ids.count == 1 { status = abouts.first ?? "" } else { status = "\(abouts.count) of \(ids.count) images" + (grid != nil && !abouts.isEmpty ? ", in the pixels of the image" : "") }
        }
    }

    private func fetchImage(_ id: String, region: SkyRegion?, grid: HiPS.Grid?, limit: Int) async throws -> Fetched {
        let name = HiPS.name(of: id)
        var known = registry.flatMap { $0.region == region ? $0.surveys.first { $0.id == id } : nil }
        // The images may be there even if the registry is not
        if known == nil, let region, let found = try? HiPS.surveys(try await get(HiPS.registry(of: region, id: id))) {
            known = found.first { $0.id == id }
            if known == nil { throw VizieR.Failure("There is no such survey, or it has nothing here") }
        }
        try Task.checkCancellation()
        let url: URL, width: Int, height: Int, scale: Double
        if let grid {
            (url, width, height, scale) = (try HiPS.request(id, grid: grid), grid.width, grid.height, grid.scale * 3600)
        } else if let region {
            let request = try HiPS.request(id, region: region, scale: known?.scale, limit: limit)
            (url, width, height, scale) = (request.url, request.size, request.size, request.scale * 3600)
        } else {
            throw VizieR.Failure("There is no region to ask for")
        }
        // Nothing comes until all of it is made, which is long for large ones
        let data = try await get(url, timeout: 300)
        let file = try await Task.detached { try HiPS.read(data, name: name, grid: grid) }.value
        return Fetched(file: file, about: "\(name): \(width) × \(height) pixels of " + (scale < 60 ? String(format: "%.3g″", scale) : String(format: "%.3g′", scale / 60)))
    }

    /// - Parameter isFirst: Of those asked for together. It is the one to be seen.
    private func show(image file: FITSFile, in window: DocumentWindowController?, with before: HDUReference?, origin: ImageModel?, isFirst: Bool) {
        let name = file.url.lastPathComponent
        guard compares, let window, let origin, origin.sky != nil, let before else { return Document.show(file, name: name) }
        Document.show(file, name: name, in: window, staysBehind: true) { file in
            self.origins.setObject(origin, forKey: file)
            window.viewer.compare(file.reference(0), with: before, isShown: isFirst)
        }
    }
}

extension ViewerModel {
    /// Puts an image of the sky at the same place as another one, to be blinked with it.
    func compare(_ new: HDUReference, with other: HDUReference, isShown: Bool) {
        if !groups.group(of: other).contains(new) { toggleInGroup(new, of: other) }
        guard isShown else { return }
        matching = .sky
        selection = new
    }
}

struct ImagesView: View {
    @Bindable var model: OnlineData

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search", text: $model.search, prompt: Text("Search the surveys")).textFieldStyle(.roundedBorder).labelsHidden().onSubmit { model.findSurveys() }
                Button("Find All") { model.findSurveys() }.disabled(model.isFetching)
                    .help("Search all the surveys that have this region, and not only the common ones")
            }
            .padding(8)
            Divider()
            List(selection: Binding(get: { Set(model.chosen) }, set: { model.select($0, isAdding: !NSEvent.modifierFlags.isDisjoint(with: [.command, .shift])) })) {
                ForEach(model.surveys) { group in
                    Section(group.name) {
                        ForEach(group.surveys) { survey in
                            HStack {
                                Text(survey.name).lineLimit(1)
                                Spacer()
                                Text(survey.id).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                            }
                            .tag(survey.id)
                        }
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leadingFirstTextBaseline, verticalSpacing: 8) {
                    GridRow {
                        Text("Surveys").gridColumnAlignment(.trailing)
                        TextField("Surveys", text: $model.survey, prompt: Text("CDS/P/DSS2/red")).textFieldStyle(.roundedBorder).labelsHidden().help("Those selected in the list, with ⌘ or ⇧ for several. Any HiPS with FITS tiles can be given by its identifier, with commas between them")
                    }
                    GridRow {
                        Text("At most")
                        Picker("At most", selection: $model.imageLimit) { ForEach([1000, 2000, 4000, HiPS.largest], id: \.self) { Text("\($0) pixels a side").tag($0) } }.labelsHidden().fixedSize()
                            .disabled(model.hasSameGrid)
                            .help("Fewer if the survey has no finer details")
                    }
                }
                Toggle("Same pixels as in the image", isOn: $model.hasSameGrid)
                    .help("Asks for exactly the size and the coordinates of the image in the front window, with its rotation and distortions, instead of the region")
                Toggle("Compare with the image", isOn: $model.compares)
                    .help("Shows it at the same place of the sky as the image in the front window, and in one group with it, to be blinked or put side by side")
                FetchBar(model: model) { model.fetchImages() }
            }
            .padding(12)
        }
    }
}
