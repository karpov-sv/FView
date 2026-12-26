import Foundation

/// An HDU among those of all the files.
public struct HDUReference: Hashable, Sendable {
    public let file: ObjectIdentifier
    public let index: Int

    public init(file: ObjectIdentifier, index: Int) { (self.file, self.index) = (file, index) }
}

/// Images or graphs of different files that go together, to be compared: found by themselves, or chosen by hand.
public struct HDUGroups {
    private struct Candidate {
        /// Nothing if it has no name of its own.
        let name: String?
        /// Of a spectrum or a light curve. Nil for an image.
        let graph: FITSFile.GraphKind?
        /// Among the images of the file, or among its graphs.
        let order: Order
        let width, height, planes: Int
        let sky: SkyCoordinates?
        /// What it covers on the sky: a circle, in degrees.
        let middle: (longitude: Double, latitude: Double)?
        let radius: Double

        /// Whether it is of any use to compare them.
        func fits(_ other: Candidate) -> Bool {
            if graph != nil || other.graph != nil { return graph == other.graph }
            guard planes == other.planes else { return false }
            if width == other.width, height == other.height { return true }
            guard let sky, let otherSky = other.sky, sky.isSameSystem(as: otherSky), let middle, let otherMiddle = other.middle else { return false }
            return SkyCoordinates.separation(middle, otherMiddle) < radius + other.radius
        }
    }

    private struct Order: Hashable {
        let isGraph: Bool, number: Int
    }

    private struct File {
        let id: ObjectIdentifier
        /// By the index of the HDU.
        let images: [Int: Candidate]
    }

    private var files: [File] = []
    private var automatic: [[HDUReference]] = []
    /// Those changed by hand. What is in one of them is in no other group.
    private var manual: [[HDUReference]] = []

    public init() {}

    // MARK: Files

    /// Takes the files as they are now, in their order. A new one joins the groups changed by hand too.
    public mutating func update(_ new: [(id: ObjectIdentifier, hdus: [FITSHDU], graphs: [Int: FITSFile.GraphKind])]) {
        let known = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        files = new.map { known[$0.id] ?? File(id: $0.id, images: Self.candidates($0.hdus, $0.graphs)) }
        automatic = found()
        let ids = Set(files.map(\.id))
        manual = manual.map { $0.filter { ids.contains($0.file) } }.filter { !$0.isEmpty }
        for file in files where known[file.id] == nil {
            for i in manual.indices {
                let group = automatic.first { $0.contains { $0.file == file.id } && !Set($0).isDisjoint(with: manual[i]) }
                if let joining = group?.first(where: { $0.file == file.id }), !manual.contains(where: { $0.contains(joining) }) { manual[i].append(joining) }
            }
        }
    }

    private static func candidates(_ hdus: [FITSHDU], _ graphs: [Int: FITSFile.GraphKind]) -> [Int: Candidate] {
        var result: [Int: Candidate] = [:], times: [String: Int] = [:]
        for hdu in hdus {
            let graph = graphs[hdu.index]
            var axes = [0, 0]
            if case .image(let its, _) = hdu.content, its.count >= 2, hdu.hasData { axes = its } else if graph == nil { continue }
            var name = hdu.header.string("EXTNAME")?.trimmingCharacters(in: .whitespaces).uppercased()
            if name == "" { name = nil }
            if let given = name {
                let versioned = given + " \(Int(exactly: hdu.header.double("EXTVER") ?? 1) ?? 1)"
                times[versioned, default: 0] += 1
                name = versioned + " \(times[versioned]!)"
            }
            let sky = graph == nil ? SkyCoordinates(hdu.header) : nil, x = Double(axes[0]) / 2 + 0.5, y = Double(axes[1]) / 2 + 0.5
            let middle = sky?.position(x: x, y: y), corner = sky?.position(x: 0.5, y: 0.5)
            result[hdu.index] = Candidate(name: name, graph: graph, order: Order(isGraph: graph != nil, number: result.values.count { ($0.graph != nil) == (graph != nil) }), width: axes[0], height: axes[1], planes: axes.dropFirst(2).reduce(1, *),
                                          sky: sky, middle: middle, radius: middle.flatMap { a in corner.map { SkyCoordinates.separation(a, $0) } } ?? 0)
        }
        return result
    }

    // MARK: Matching

    /// Those of the same name, and by their order where names tell nothing.
    private static func pairs(_ a: File, _ b: File) -> [(Int, Int)] {
        let names = Dictionary(uniqueKeysWithValues: b.images.compactMap { index, image in image.name.map { ($0, index) } })
        let orders = Dictionary(uniqueKeysWithValues: b.images.map { ($1.order, $0) })
        let common = Set(a.images.values.compactMap(\.name)).intersection(names.keys)
        return a.images.sorted { $0.key < $1.key }.compactMap { index, image in
            let other: Int
            if let name = image.name, common.contains(name) {
                other = names[name]!
            } else {
                guard let same = orders[image.order], let its = b.images[same] else { return nil }
                if let name = its.name, common.contains(name) || image.name != nil && !common.isEmpty { return nil }
                other = same
            }
            return image.fits(b.images[other]!) ? (index, other) : nil
        }
    }

    /// Every image in one group, with at most one of each file.
    private func found() -> [[HDUReference]] {
        var groups: [[HDUReference]] = [], place: [HDUReference: Int] = [:]
        let images = Dictionary(uniqueKeysWithValues: files.flatMap { file in file.images.map { (HDUReference(file: file.id, index: $0), $1) } })
        for (n, file) in files.enumerated() {
            for before in files[..<n] {
                for (first, second) in Self.pairs(before, file) {
                    let new = HDUReference(file: file.id, index: second)
                    guard place[new] == nil, let group = place[HDUReference(file: before.id, index: first)],
                          groups[group].allSatisfy({ $0.file != file.id && images[$0]!.fits(images[new]!) }) else { continue }
                    groups[group].append(new)
                    place[new] = group
                }
            }
            for index in file.images.keys {
                let new = HDUReference(file: file.id, index: index)
                guard place[new] == nil else { continue }
                place[new] = groups.count
                groups.append([new])
            }
        }
        return groups
    }

    // MARK: Groups

    private func candidate(_ hdu: HDUReference) -> Candidate? { files.first { $0.id == hdu.file }?.images[hdu.index] }

    /// Whether it may be in a group at all.
    public func contains(_ hdu: HDUReference) -> Bool { candidate(hdu) != nil }

    /// How many may be.
    public var count: Int { files.reduce(0) { $0 + $1.images.count } }

    /// Whether they may be in the same one: images go with images, and graphs with graphs.
    public func areAlike(_ a: HDUReference, _ b: HDUReference) -> Bool {
        guard let a = candidate(a), let b = candidate(b) else { return false }
        return (a.graph != nil) == (b.graph != nil)
    }

    public func isGraph(_ hdu: HDUReference) -> Bool { candidate(hdu)?.graph != nil }

    /// With itself, in the order of the files.
    public func group(of hdu: HDUReference) -> [HDUReference] {
        guard contains(hdu) else { return [] }
        let group: [HDUReference]
        if let chosen = manual.first(where: { $0.contains(hdu) }) { group = chosen } else {
            let taken = Set(manual.joined())
            group = (automatic.first { $0.contains(hdu) } ?? [hdu]).filter { !taken.contains($0) }
        }
        let order = Dictionary(uniqueKeysWithValues: files.enumerated().map { ($1.id, $0) })
        return group.sorted { (order[$0.file] ?? 0, $0.index) < (order[$1.file] ?? 0, $1.index) }
    }

    /// Adds an image to the group of another one, or takes it from there.
    public mutating func toggle(_ hdu: HDUReference, inGroupOf other: HDUReference) {
        guard areAlike(hdu, other) else { return }
        var group = group(of: other)
        if group.contains(hdu) { group.removeAll { $0 == hdu } } else { group.append(hdu) }
        manual = manual.filter { !$0.contains(other) }.map { $0.filter { $0 != hdu } } + [group]
        manual.removeAll(where: \.isEmpty)
    }

    /// Whether it was changed by hand, for this one to be in it or not.
    public func isManual(_ hdu: HDUReference) -> Bool { !changed(hdu).isEmpty }

    /// Undoes what was changed by hand.
    public mutating func reset(_ hdu: HDUReference) {
        let changed = changed(hdu)
        manual = manual.enumerated().filter { !changed.contains($0.offset) }.map(\.element)
    }

    private func changed(_ hdu: HDUReference) -> [Int] {
        let own = Set(automatic.first { $0.contains(hdu) } ?? [hdu])
        return manual.indices.filter { !own.isDisjoint(with: manual[$0]) }
    }
}
