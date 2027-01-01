import CFITSIO
import SEP
import XCTest
@testable import FITSKit

final class Tests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    // MARK: Writing of test files

    private func write(_ name: String = "test.fits", _ body: (UnsafeMutablePointer<fitsfile>, inout Int32) -> Void) throws -> URL {
        let url = directory.appendingPathComponent(name)
        var fptr: UnsafeMutablePointer<fitsfile>?
        var status: Int32 = 0
        ffdkinit(&fptr, url.path, &status)
        body(try XCTUnwrap(fptr), &status)
        ffclos(fptr, &status)
        XCTAssertEqual(status, 0)
        return url
    }

    private func image(_ fptr: UnsafeMutablePointer<fitsfile>, _ axes: [Int], _ values: [Double], _ cards: [String] = [],
                       _ status: inout Int32) {
        var naxes = axes
        ffcrim(fptr, DOUBLE_IMG, Int32(axes.count), &naxes, &status)
        for card in cards { ffprec(fptr, card, &status) }
        var values = values
        if !values.isEmpty { ffpprd(fptr, 1, 1, Int64(values.count), &values, &status) }
    }

    func testBinning() throws {
        let url = try write { self.image($0, [5, 4], (0..<20).map(Double.init), [], &$1) }
        let file = try FITSFile(url: url)
        let plane = try file.readPlane(file.hdus[0], maxSize: 3)
        XCTAssertEqual([plane.width, plane.height, plane.binning], [3, 2, 2])
        XCTAssertEqual(plane.pixels, [3, 5, 6.5, 13, 15, 16.5])
        // With only one row of every two allowed for
        XCTAssertEqual(try file.readPlane(file.hdus[0], maxSize: 3, pixelBudget: 10).pixels, [0.5, 2.5, 4, 10.5, 12.5, 14])
    }

    func testUndefinedPixels() throws {
        let url = try write { self.image($0, [4, 2], [.nan, 1, 2, 3, .nan, 5, 6, 7], [], &$1) }
        let file = try FITSFile(url: url)
        let pixels = try file.readPlane(file.hdus[0], maxSize: 10).pixels
        XCTAssertTrue(pixels[0].isNaN)
        XCTAssertEqual(pixels[5], 5)
    }

    func testSkyCoordinates() throws {
        func sky(_ cards: [String]) throws -> SkyCoordinates? {
            let url = try write(UUID().uuidString) { self.image($0, [4, 4], (0..<16).map(Double.init), ["CRVAL1  = 10.0", "CRVAL2  = 20.0", "CRPIX1  = 1.0", "CRPIX2  = 2.0"] + cards, &$1) }
            return SkyCoordinates(try FITSFile(url: url).hdus[0].header)
        }
        let tan = ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'"], scale = ["CDELT1  = -2.0", "CDELT2  = 2.0"]
        XCTAssertEqual(try sky(tan + scale)?.matrix, [-2, 0, 0, 2])
        XCTAssertEqual(try sky(tan + scale + ["PC001001= 0.0", "PC001002= 1.0", "PC002001= 1.0", "PC002002= 0.0"])?.matrix, [0, -2, 2, 0])
        XCTAssertEqual(try sky(tan + ["CD1_2   = 3.0", "CD2_1   = 4.0"])?.matrix, [0, 3, 4, 0])
        // Both, as after a new solution: as astropy has it
        XCTAssertEqual(try sky(tan + scale + ["CD1_1   = 3.0", "CD2_2   = 4.0", "PC1_1   = 0.0", "PC1_2   = 1.0", "PC2_1   = 1.0", "PC2_2   = 0.0"])?.matrix, [0, -2, 2, 0])
        XCTAssertEqual(try sky(tan + ["CD1_1   = 3.0", "CD2_2   = 4.0", "PC1_1   = -5.0", "PC2_2   = 6.0"])?.matrix, [-5, 0, 0, 6])
        XCTAssertEqual(try sky(tan + scale + ["CD1_1   = 3.0", "CD2_2   = 4.0"])?.matrix, [3, 0, 0, 4])
        // Latitude first
        let swapped = try XCTUnwrap(sky(["CTYPE1  = 'DEC--TAN'", "CTYPE2  = 'RA---TAN'"] + scale))
        XCTAssertEqual(swapped.center, [20, 10])
        XCTAssertEqual(swapped.matrix, [0, 2, -2, 0])

        let tpv = try XCTUnwrap(sky(["CTYPE1  = 'RA---TPV'", "CTYPE2  = 'DEC--TPV'", "PV1_11  = 5.0", "PV2_4   = 6.0"] + scale))
        XCTAssertEqual(tpv.xi.map { [$0.i, $0.j, $0.k] }, [[1, 0, 0], [0, 0, 3]])
        XCTAssertEqual(tpv.eta.map { [$0.i, $0.j, $0.k] }, [[0, 1, 0], [0, 2, 0]])
        XCTAssertNil(try sky(["CTYPE1  = 'RA---HPX'", "CTYPE2  = 'DEC--HPX'"] + scale))
        XCTAssertNil(try sky(["CTYPE1  = 'WAVE'"] + scale))
    }

    func testSkyGrid() throws {
        func sky(_ longitude: Double, _ latitude: Double, _ kind: String = "RA---TAN DEC--TAN", _ matrix: [Double] = [-0.001, 0, 0, 0.001]) throws -> SkyCoordinates {
            let types = kind.split(separator: " "), names = ["CD1_1", "CD1_2", "CD2_1", "CD2_2"]
            let url = try write(UUID().uuidString) {
                self.image($0, [4, 4], (0..<16).map(Double.init), ["CTYPE1  = '\(types[0])'", "CTYPE2  = '\(types[1])'", "CRVAL1  = \(longitude)", "CRVAL2  = \(latitude)",
                                                                   "CRPIX1  = 500.0", "CRPIX2  = 400.0"] + zip(names, matrix).map { "\($0)   = \($1)" }, &$1)
            }
            return try XCTUnwrap(SkyCoordinates(try FITSFile(url: url).hdus[0].header))
        }
        let area = [CGPoint(x: 0, y: 0), CGPoint(x: 1000, y: 0), CGPoint(x: 1000, y: 800), CGPoint(x: 0, y: 800)]
        for sky in [try sky(0.1, 20), try sky(200, -60), try sky(30, 90), try sky(120, -89.8), try sky(359.9, 0, "GLON-TAN GLAT-TAN"), try sky(83, 22, "RA---SIN DEC--SIN", [0.0007, 0.0007, -0.0007, 0.0007])] {
            let grid = SkyGrid(within: area, spacing: 150, cell: 25, isEquatorial: sky.equatorial) { sky.position(x: $0.x + 0.5, y: $0.y + 0.5) }
            XCTAssertTrue((2...12).contains(grid.lines.filter { !$0.isLongitude }.count))
            XCTAssertTrue((2...24).contains(grid.lines.filter(\.isLongitude).count))
            for line in grid.lines {
                XCTAssertFalse(line.segments.isEmpty)
                for point in line.segments.flatMap({ [$0.from, $0.to] }) + [line.anchor.point] {
                    let at = try XCTUnwrap(sky.position(x: point.x + 0.5, y: point.y + 0.5))
                    // Within a third of a pixel
                    let error = line.isLongitude ? SkyGrid.wrapped(at.longitude - line.value) * cos(at.latitude * .pi / 180) : at.latitude - line.value
                    XCTAssertEqual(error, 0, accuracy: 0.0003)
                }
            }
        }
        // Across midnight, with no line twice
        let midnight = try sky(0.1, 20)
        let labels = SkyGrid(within: area, spacing: 150, cell: 25, isEquatorial: true) { midnight.position(x: $0.x + 0.5, y: $0.y + 0.5) }.lines.map(\.label)
        XCTAssertEqual(Set(labels).count, labels.count)
        XCTAssertTrue(labels.contains("00h00m") && labels.contains("23h59m") && labels.contains("+20°00′"), "\(labels)")

        // Turned by 45 degrees, not flipped
        let (north, east) = try XCTUnwrap(sky(83, 22, "RA---TAN DEC--TAN", [-0.0007, 0.0007, 0.0007, 0.0007]).directions(at: CGPoint(x: 499.5, y: 399.5)))
        XCTAssertEqual(north.dx, 0.5.squareRoot(), accuracy: 1e-6)
        XCTAssertEqual(north.dy, 0.5.squareRoot(), accuracy: 1e-6)
        XCTAssertEqual(east.dx, -0.5.squareRoot(), accuracy: 1e-6)
        XCTAssertEqual(east.dy, 0.5.squareRoot(), accuracy: 1e-6)
        XCTAssertNil(try sky(30, 90).directions(at: CGPoint(x: 499.5, y: 399.5)))

        // North up: turned by any angle, and flipped or not
        for matrix in [[-0.0007, 0.0007, 0.0007, 0.0007], [0.0007, 0.0007, -0.0007, 0.0007], [0.001, 0, 0, 0.001], [0, -0.001, -0.001, 0], [-0.001, 0, 0, 0.001]] {
            let sky = try sky(83, 22, "RA---TAN DEC--TAN", matrix), turned = try XCTUnwrap(Orientation(northUp: sky, width: 999, height: 799))
            let (north, east) = try XCTUnwrap(sky.directions(at: CGPoint(x: 499.5, y: 399.5))), up = turned.applied(north), left = turned.applied(east)
            XCTAssertEqual(up.dx, 0, accuracy: 1e-6)
            XCTAssertEqual(up.dy, 1, accuracy: 1e-6)
            XCTAssertEqual(left.dx, -1, accuracy: 1e-6)
            XCTAssertEqual(left.dy, 0, accuracy: 1e-6)
            let back = turned.reversed(turned.applied(CGVector(dx: 3, dy: 5)))
            XCTAssertEqual(back.dx, 3, accuracy: 1e-9)
            XCTAssertEqual(back.dy, 5, accuracy: 1e-9)

            // The grid of what is turned so, and halved
            let toImage = { (point: CGPoint) -> CGPoint in
                let from = turned.reversed(CGVector(dx: point.x * 2, dy: point.y * 2))
                return CGPoint(x: 499.5 + from.dx, y: 399.5 + from.dy)
            }
            let outline = area.map { corner -> CGPoint in
                let to = turned.applied(CGVector(dx: corner.x - 499.5, dy: corner.y - 399.5))
                return CGPoint(x: to.dx / 2, y: to.dy / 2)
            }
            let grid = SkyGrid(within: outline, spacing: 75, cell: 12, isEquatorial: true) { sky.position(x: toImage($0).x + 0.5, y: toImage($0).y + 0.5) }
            XCTAssertGreaterThan(grid.lines.count, 5)
            for line in grid.lines {
                XCTAssertEqual(line.anchor.edge, line.isLongitude ? .bottom : .left)
                for point in line.segments.flatMap({ [toImage($0.from), toImage($0.to)] }) {
                    XCTAssertTrue(CGRect(x: 0, y: 0, width: 1000, height: 800).insetBy(dx: -0.001, dy: -0.001).contains(point))
                    let at = try XCTUnwrap(sky.position(x: point.x + 0.5, y: point.y + 0.5))
                    XCTAssertEqual(line.isLongitude ? SkyGrid.wrapped(at.longitude - line.value) * cos(at.latitude * .pi / 180) : at.latitude - line.value, 0, accuracy: 0.0003)
                }
            }
        }

        XCTAssertEqual(SkyGrid.Step(atLeast: 0.4 / 3600, isSexagesimal: true, isLongitude: true).label(1201), "00h01m00.05s")
        XCTAssertEqual(SkyGrid.Step(atLeast: 0.9 / 3600, isSexagesimal: true, isLongitude: false).label(-61), "-00°01′01″")
        XCTAssertEqual(SkyGrid.Step(atLeast: 0.03, isSexagesimal: false, isLongitude: false).label(7), "+0.35°")
    }

    func testSkyGridLabelsAtTheBottomAndLeft() {
        // The sides of the view being right on the lattice
        for size in [1000.0, 700, 430] {
            let outline = [CGPoint.zero, CGPoint(x: size, y: 0), CGPoint(x: size, y: size), CGPoint(x: 0, y: size)]
            let grid = SkyGrid(within: outline, spacing: 110, cell: 20, isEquatorial: true) { (30 - $0.x / 1000, 10 + $0.y / 1000) }
            XCTAssertGreaterThan(grid.lines.count, 4)
            // But for the ones that go along the sides themselves
            for line in grid.lines where line.value != (line.isLongitude ? 30 : 10) {
                XCTAssertEqual(line.anchor.edge, line.isLongitude ? .bottom : .left)
                XCTAssertEqual(line.isLongitude ? line.anchor.point.y : line.anchor.point.x, 0, accuracy: 1e-9)
            }
        }
    }

    func testLayoutOnTheSky() throws {
        // Those of a camera with a field of 16 degrees, simplified
        let distortions = ["CD1_1   = -0.00391736", "CD1_2   = 7.38878E-05", "CD2_1   = 8.95932E-05", "CD2_2   = 0.00391422", "A_ORDER = 3", "B_ORDER = 3",
                           "A_1_1   = 4.71E-06", "A_2_0   = -4.507E-06", "A_1_2   = -6.4E-10", "A_3_0   = -9.3E-10", "B_0_2   = 5.516E-06", "B_1_1   = -3.77E-06", "B_0_3   = -8.3E-10", "B_2_1   = -7.27E-10"]
        func sky(_ latitude: Double, _ cards: [String]) throws -> SkyCoordinates {
            let url = try write(UUID().uuidString) {
                self.image($0, [4, 4], (0..<16).map(Double.init), ["CTYPE1  = 'RA---TAN-SIP'", "CTYPE2  = 'DEC--TAN-SIP'", "CRVAL1  = 1.5", "CRVAL2  = \(latitude)", "CRPIX1  = 2708.6", "CRPIX2  = 1349.9"] + cards, &$1)
            }
            return try XCTUnwrap(SkyCoordinates(try FITSFile(url: url).hdus[0].header))
        }
        let flipped = distortions.map { $0.replacingOccurrences(of: "CD1_1   = -", with: "CD1_1   = ").replacingOccurrences(of: "CD1_2   = ", with: "CD1_2   = -") }
        for sky in [try sky(-29, distortions), try sky(88, distortions), try sky(20, flipped)] {
            let layout = try XCTUnwrap(ImageLayout.northUp(sky, width: 4144, height: 4127)), middle = CGPoint(x: 2072, y: 2063.5)
            XCTAssertFalse(layout.isStraight)
            let center = try XCTUnwrap(sky.position(x: 2072.5, y: 2064)), scale = try XCTUnwrap(sky.separation(from: middle, to: CGPoint(x: 2073, y: 2063.5)))
            XCTAssertEqual(layout.place(middle).x, 0, accuracy: 1e-6)
            for x in stride(from: 0.0, through: 4144, by: 518) {
                for y in stride(from: 0.0, through: 4127, by: 515.875) {
                    let point = CGPoint(x: x, y: y), to = layout.place(point), at = try XCTUnwrap(sky.position(x: x + 0.5, y: y + 0.5))
                    // As far from the middle as on the sky, by the formula of the projection
                    let angle = SkyCoordinates.separation(center, at) * .pi / 180
                    XCTAssertEqual(hypot(to.x, to.y), 2 * tan(angle / 2) / (scale * .pi / 180), accuracy: 0.002 * hypot(to.x, to.y) + 1e-6)
                    let back = layout.imagePoint(to), near = layout.approximate(point), position = try XCTUnwrap(layout.position(to))
                    XCTAssertEqual(back.x, x, accuracy: 1e-4)
                    XCTAssertEqual(back.y, y, accuracy: 1e-4)
                    XCTAssertEqual(near.x, to.x, accuracy: 1e-6)
                    XCTAssertLessThan(SkyCoordinates.separation(position, at), 1e-7)
                    // Between the nodes
                    let other = CGPoint(x: min(x + 32.375, 4144), y: min(y + 32.24, 4127)), a = layout.place(other), b = layout.approximate(other)
                    XCTAssertLessThan(hypot(a.x - b.x, a.y - b.y), 0.05)
                }
            }
            // Past the sides as well
            for point in [CGPoint(x: -500, y: 300), CGPoint(x: 5000, y: 5000), CGPoint(x: 2000, y: -900)] {
                let back = layout.imagePoint(layout.place(point))
                XCTAssertEqual(back.x, point.x, accuracy: 1e-3)
                XCTAssertEqual(back.y, point.y, accuracy: 1e-3)
            }
            // The north is up in the middle, and the angles are right everywhere
            let (north, east) = try XCTUnwrap(SkyCoordinates.directions(at: .zero, step: 1, layout.position))
            XCTAssertEqual(north.dy, 1, accuracy: 1e-6)
            XCTAssertEqual(east.dx, -1, accuracy: 1e-6)
            let side = try XCTUnwrap(SkyCoordinates.directions(at: CGPoint(x: 1500, y: 1200), step: 1, layout.position))
            XCTAssertEqual(side.north.dx * side.east.dx + side.north.dy * side.east.dy, 0, accuracy: 1e-4)
            // The same place in the parts and in the whole
            let mesh = layout.mesh(CGRect(x: 1024, y: 512, width: 512, height: 512)), corner = layout.place(CGPoint(x: 1536, y: 1024))
            XCTAssertEqual(mesh.nodes.count, (mesh.cells + 1) * (mesh.cells + 1))
            XCTAssertEqual(mesh.origin.x + Double(mesh.nodes.last!.x), corner.x, accuracy: 1e-3)
            XCTAssertEqual(mesh.origin.y + Double(mesh.nodes.last!.y), corner.y, accuracy: 1e-3)
        }
        // Polynomials gone wild: only turned
        let wild = try sky(-29, distortions.map { $0.hasPrefix("A_3_0") ? "A_3_0   = -2.0E-07" : $0 })
        XCTAssertEqual(ImageLayout.northUp(wild, width: 4144, height: 4127)?.isStraight, true)
    }

    func testMatchingLayout() throws {
        func sky(_ cards: [String], _ axes: (String, String) = ("RA---TAN", "DEC--TAN")) throws -> SkyCoordinates {
            let url = try write(UUID().uuidString) {
                self.image($0, [4, 4], (0..<16).map(Double.init), ["CTYPE1  = '\(axes.0)'", "CTYPE2  = '\(axes.1)'", "CRPIX1  = 500.5", "CRPIX2  = 400.5"] + cards, &$1)
            }
            return try XCTUnwrap(SkyCoordinates(try FITSFile(url: url).hdus[0].header))
        }
        let a = try sky(["CRVAL1  = 83.0", "CRVAL2  = 22.0", "CD1_1   = -0.0003", "CD1_2   = 0.0", "CD2_1   = 0.0", "CD2_2   = 0.0003"])
        // Turned, flipped, of pixels twice as large, and going past the sides of the first one
        let b = try sky(["CRVAL1  = 83.1", "CRVAL2  = 22.05", "CD1_1   = 0.00048", "CD1_2   = 0.00036", "CD2_1   = -0.00036", "CD2_2   = 0.00048"])
        let upright = try XCTUnwrap(ImageLayout.northUp(a, width: 1000, height: 800))
        XCTAssertEqual(upright.pixelSize, 1, accuracy: 1e-4)
        for isNorthUp in [false, true] {
            let first = isNorthUp ? upright : .plain(a, width: 1000, height: 800)
            let second = try XCTUnwrap(ImageLayout.matching(upright, isNorthUp: isNorthUp, b, width: 900, height: 700))
            XCTAssertEqual(second.pixelSize, 2, accuracy: 0.001)
            var isShared = false
            for x in stride(from: 0.0, through: 900, by: 90) {
                for y in stride(from: 0.0, through: 700, by: 70) {
                    let to = second.place(CGPoint(x: x, y: y)), at = try XCTUnwrap(b.position(x: x + 0.5, y: y + 0.5)), back = second.imagePoint(to)
                    XCTAssertEqual(back.x, x, accuracy: 1e-3)
                    XCTAssertEqual(back.y, y, accuracy: 1e-3)
                    // Past the sides as well
                    XCTAssertLessThan(SkyCoordinates.separation(try XCTUnwrap(second.position(to)), at), 0.0003 * 0.05)
                    // The same star at the same place
                    guard let pixel = a.pixel(longitude: at.longitude, latitude: at.latitude, width: 1000, height: 800) else { continue }
                    let same = first.place(CGPoint(x: pixel.x - 0.5, y: pixel.y - 0.5))
                    XCTAssertEqual(to.x, same.x, accuracy: 1e-3)
                    XCTAssertEqual(to.y, same.y, accuracy: 1e-3)
                    isShared = true
                }
            }
            XCTAssertTrue(isShared)
        }
        // Of another system
        let galactic = try sky(["CRVAL1  = 83.0", "CRVAL2  = 22.0", "CD1_1   = -0.0003", "CD2_2   = 0.0003"], ("GLON-TAN", "GLAT-TAN"))
        XCTAssertFalse(galactic.equatorial)
        XCTAssertNil(ImageLayout.matching(upright, isNorthUp: true, galactic, width: 900, height: 700))
    }

    func testGroupsOfImages() throws {
        final class Key {}
        var keys: [Key] = []
        /// Images by their names, sizes and right ascensions; the first one is in the primary HDU if it has no name.
        func file(_ images: [(name: String?, size: Int, ra: Double?)]) throws -> (id: ObjectIdentifier, hdus: [FITSHDU], graphs: [Int: FITSFile.GraphKind]) {
            let url = try write(UUID().uuidString) { file, status in
                if images.first?.name != nil { ffcrim(file, 8, 0, nil, &status) }
                for image in images {
                    var cards = image.name.map { ["EXTNAME = '\($0)'"] } ?? []
                    if let ra = image.ra {
                        cards += ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "CRVAL1  = \(ra)", "CRVAL2  = 10.0", "CRPIX1  = 2.0", "CRPIX2  = 2.0", "CDELT1  = -0.01", "CDELT2  = 0.01"]
                    }
                    self.image(file, [image.size, image.size], [Double](repeating: 1, count: image.size * image.size), cards, &status)
                }
            }
            keys.append(Key())
            let file = try FITSFile(url: url)
            return (ObjectIdentifier(keys.last!), file.hdus, [:])
        }
        func ref(_ file: (id: ObjectIdentifier, hdus: [FITSHDU], graphs: [Int: FITSFile.GraphKind]), _ index: Int) -> HDUReference { HDUReference(file: file.id, index: index) }

        let a = try file([("SCI", 4, nil), ("ERR", 4, nil), ("DQ", 4, nil)]), b = try file([("SCI", 4, nil), ("dq", 4, nil), ("WHT", 4, nil)]), c = try file([(nil, 4, nil)])
        var groups = HDUGroups()
        groups.update([a, b, c])
        // By the names, whatever the order; the one without a name goes with the first
        XCTAssertEqual(groups.group(of: ref(a, 1)), [ref(a, 1), ref(b, 1), ref(c, 0)])
        XCTAssertEqual(groups.group(of: ref(c, 0)), groups.group(of: ref(b, 1)))
        XCTAssertEqual(groups.group(of: ref(a, 3)), [ref(a, 3), ref(b, 2)])
        XCTAssertEqual(groups.group(of: ref(a, 2)), [ref(a, 2)])
        XCTAssertEqual(groups.group(of: ref(b, 3)), [ref(b, 3)])
        XCTAssertEqual(groups.group(of: ref(a, 0)), [])

        // By hand: taken out, it is alone
        groups.toggle(ref(b, 1), inGroupOf: ref(a, 1))
        XCTAssertEqual(groups.group(of: ref(a, 1)), [ref(a, 1), ref(c, 0)])
        XCTAssertEqual(groups.group(of: ref(b, 1)), [ref(b, 1)])
        XCTAssertTrue(groups.isManual(ref(b, 1)))
        // Of the same file, and from another group
        groups.toggle(ref(a, 2), inGroupOf: ref(a, 1))
        groups.toggle(ref(b, 2), inGroupOf: ref(a, 1))
        XCTAssertEqual(groups.group(of: ref(a, 2)), [ref(a, 1), ref(a, 2), ref(b, 2), ref(c, 0)])
        XCTAssertEqual(groups.group(of: ref(a, 3)), [ref(a, 3)])
        // A file opened later joins it, one closed leaves it
        let d = try file([("SCI", 4, nil)])
        groups.update([d, a, b])
        XCTAssertEqual(groups.group(of: ref(a, 1)), [ref(d, 1), ref(a, 1), ref(a, 2), ref(b, 2)])
        XCTAssertEqual(groups.group(of: ref(b, 1)), [ref(b, 1)])
        groups.reset(ref(b, 1))
        XCTAssertEqual(groups.group(of: ref(a, 1)), [ref(d, 1), ref(a, 1), ref(b, 1)])
        XCTAssertFalse(groups.isManual(ref(a, 1)))

        // Of other sizes only if they are of the same place on the sky. With other names, by the order
        let e = try file([("ONE", 4, 30)]), f = try file([("TWO", 6, 30.02)]), g = try file([("THREE", 6, 50)]), h = try file([("FOUR", 5, nil)])
        groups = HDUGroups()
        groups.update([e, f, g, h])
        XCTAssertEqual(groups.group(of: ref(e, 1)), [ref(e, 1), ref(f, 1)])
        XCTAssertEqual(groups.group(of: ref(h, 1)), [ref(h, 1)])
    }

    func testGroupsOfSpectra() throws {
        final class Key {}
        var keys: [Key] = []
        func open(_ body: (UnsafeMutablePointer<fitsfile>, inout Int32) -> Void) throws -> (id: ObjectIdentifier, hdus: [FITSHDU], graphs: [Int: FITSFile.GraphKind]) {
            let file = try FITSFile(url: write(UUID().uuidString, body))
            keys.append(Key())
            let graphs = file.hdus.compactMap { hdu in file.graphKind(of: hdu).map { (hdu.index, $0) } }
            // The guess is right
            for hdu in file.hdus { XCTAssertEqual(file.graphKind(of: hdu) != nil, file.plot(for: hdu) != nil, "\(hdu.index)") }
            return (ObjectIdentifier(keys.last!), file.hdus, Dictionary(uniqueKeysWithValues: graphs))
        }
        let axis = ["CRVAL1  = 5000.0", "CDELT1  = 2.0", "CUNIT1  = 'Angstrom'"], square = (0..<900).map(Double.init)
        // An image and a spectrum, a spectrum of other length, rows of a spectrum with its error, and an image alone
        let a = try open { self.image($0, [30, 30], square, [], &$1); self.image($0, [100], self.flux, axis, &$1) }
        let b = try open { self.image($0, [50], Array(self.flux[..<50]), axis, &$1) }
        let c = try open { self.image($0, [100, 3], (0..<100).map { 4000 + Double($0) } + self.flux + self.flux, [], &$1) }
        let d = try open { self.image($0, [30, 30], square, [], &$1) }
        func ref(_ file: (id: ObjectIdentifier, hdus: [FITSHDU], graphs: [Int: FITSFile.GraphKind]), _ index: Int) -> HDUReference { HDUReference(file: file.id, index: index) }
        var groups = HDUGroups()
        groups.update([a, b, c, d])
        XCTAssertEqual(groups.count, 5)
        XCTAssertEqual(groups.group(of: ref(a, 1)), [ref(a, 1), ref(b, 0), ref(c, 0)])
        XCTAssertEqual(groups.group(of: ref(a, 0)), [ref(a, 0), ref(d, 0)])
        // Not even by hand
        groups.toggle(ref(d, 0), inGroupOf: ref(b, 0))
        XCTAssertEqual(groups.group(of: ref(b, 0)).count, 3)
        XCTAssertTrue(groups.isGraph(ref(c, 0)))
        XCTAssertFalse(groups.isGraph(ref(d, 0)))
    }

    func testPlottingTogether() throws {
        func plot(_ cards: [String], _ values: [Double]? = nil) throws -> Plot {
            try XCTUnwrap(self.plot(write(UUID().uuidString) { self.image($0, [100], values ?? self.flux, cards, &$1) }))
        }
        let air = try plot(["CRVAL1  = 6500.0", "CDELT1  = 1.0", "CUNIT1  = 'Angstrom'"])
        let nm = try plot(["CRVAL1  = 655.0", "CDELT1  = 0.1", "CUNIT1  = 'nm'"], flux.map { $0 * 1e-15 })
        let vacuum = try plot(["CRVAL1  = 6500.0", "CDELT1  = 1.0", "CUNIT1  = 'Angstrom'", "VACUUM  = 1"])
        let pixels = try plot([])
        let same = try XCTUnwrap(nm.converted(to: air))
        XCTAssertEqual(same.series[0].x[10], 6560, accuracy: 1e-9)
        XCTAssertEqual(same.wavelengthUnit, "Å")
        XCTAssertEqual(same.xLabel, air.xLabel)
        XCTAssertEqual(try XCTUnwrap(air.converted(to: nm)).series[0].x[0], 650, accuracy: 1e-9)
        // Hα is at 6562.79 in the air and at 6564.6 in vacuum
        let moved = try XCTUnwrap(vacuum.converted(to: air)), back = try XCTUnwrap(moved.converted(to: vacuum))
        XCTAssertEqual(moved.series[0].x[64], 6564 - 1.813, accuracy: 0.002)
        XCTAssertFalse(moved.isVacuum)
        XCTAssertEqual(back.series[0].x[64], 6564, accuracy: 1e-6)
        XCTAssertNil(pixels.converted(to: air))
        XCTAssertNotNil(pixels.converted(to: pixels))
        XCTAssertNil(Plot.points(x: [1], y: [1], xLabel: air.xLabel, yLabel: "").converted(to: air))

        let common = try XCTUnwrap(Plot.commonRange([air, same]))
        XCTAssertEqual(common.lowerBound, 6550, accuracy: 1e-9)
        XCTAssertEqual(common.upperBound, 6599, accuracy: 1e-9)
        XCTAssertNil(Plot.commonRange([air, pixels]))
        XCTAssertEqual(air.normalization(over: nil).scale, 0.25, accuracy: 1e-9)
        XCTAssertEqual(same.normalization(over: common).scale * 1e-15, 0.25, accuracy: 1e-9)
        // Too few of them
        XCTAssertEqual(air.normalization(over: 6500...6501).scale, 0.25, accuracy: 1e-9)
        // The same slope, with the points denser at one end
        let ramp = try plot(["CRVAL1  = 4000.0", "CDELT1  = 40.0", "CUNIT1  = 'Angstrom'"], (0..<100).map { 4 + 0.04 * Double($0) })
        var dense = ramp
        dense.series[0].x = (0..<400).map { 4000 + 3960 * pow(Double($0) / 399, 2) }
        dense.series[0].y = dense.series[0].x.map { $0 / 1000 }
        XCTAssertEqual(dense.normalization(over: nil).scale, ramp.normalization(over: nil).scale, accuracy: 0.002)
        let zoom = try XCTUnwrap(vacuum.converted(6500...6600, to: nm)), back2 = try XCTUnwrap(nm.converted(zoom, to: vacuum))
        XCTAssertEqual(zoom.lowerBound, 649.82, accuracy: 0.001)
        XCTAssertEqual(back2.upperBound, 6600, accuracy: 1e-6)
        XCTAssertNil(air.converted(1...2, to: pixels))
        var magnitudes = air
        magnitudes.invertedY = true
        XCTAssertEqual(magnitudes.normalization(over: nil).shift, -4, accuracy: 1e-9)
    }

    func testSpreading() {
        let x = (0..<1000).map(Double.init)
        /// Up to one part of the range where an upper curve goes under a lower one.
        func crossing(_ curves: [(x: [Double], y: [Double])], _ shifts: [Double]) -> Double {
            zip(curves.indices, curves.indices.dropFirst()).map { i, j in
                Double(x.indices.filter { curves[i].y[$0] + shifts[i] <= curves[j].y[$0] + shifts[j] }.count) / Double(x.count)
            }.max()!
        }
        // A steep slope, a wave and strong lines, at different places
        func curve(_ line: Double, _ level: Double = 0) -> (x: [Double], y: [Double]) { (x, x.map { level + $0 / 100 + 0.3 * sin($0 * 2.1) + 50 * exp(-pow(($0 - line) / 5, 2)) }) }
        let alike = [curve(200), curve(400), curve(600), curve(800)], shifts = Spreading.shifts(alike)
        XCTAssertEqual(shifts[3], 0)
        XCTAssertLessThan(crossing(alike, shifts), 0.05)
        // Equal, and by the wave and not by the slope or the lines
        XCTAssertEqual(shifts[0] - shifts[1], shifts[2] - shifts[3], accuracy: 1e-9)
        XCTAssertLessThan(shifts[2], 4)
        XCTAssertGreaterThan(shifts[2], 0.5)
        // Whatever the levels
        let unlike = [curve(200, -30), curve(400, 100), curve(600)], moved = Spreading.shifts(unlike)
        XCTAssertLessThan(crossing(unlike, moved), 0.05)
        XCTAssertLessThan(moved[1], 0)
        // Around a line it counts
        XCTAssertGreaterThan(Spreading.shifts([curve(200), curve(500)], over: 490...510)[0], 25)
        // The same in any units
        let small = alike.map { (x: $0.x, y: $0.y.map { $0 * 1e-15 }) }
        XCTAssertEqual(Spreading.shifts(small)[0] * 1e15, shifts[0], accuracy: 1e-6)
        // Nothing in common, nothing to compare, and constant ones
        let apart = Spreading.shifts([(x: [0, 1, 2], y: [1, 2, 3]), (x: [10, 11, 12], y: [5, 6, 7])])
        XCTAssertGreaterThan(1 + apart[0], 6)
        XCTAssertEqual(Spreading.shifts([(x: [], y: []), (x: [1], y: [.nan])]), [0, 0])
        XCTAssertEqual(Spreading.shifts([curve(1)]), [0])
        XCTAssertGreaterThan(Spreading.shifts([(x: x, y: x.map { _ in 0 }), (x: x, y: x.map { _ in 0 })])[0], 0)
        // Of different brightness, one of them lost in the noise at an end: the same distance is seen between them on a logarithmic scale
        func faint(_ level: Double, _ noise: Double) -> (x: [Double], y: [Double]) { 
            (x, x.map { x -> Double in
                let wave: Double = noise * sin(x * 2.1) * exp(-x / 100)
                return level * (0.01 + x / 1000 + wave)
            })
        }
        let faints = [faint(1, 0.1), faint(30, 1), faint(1e-3, 0.1)], factors = Spreading.shifts(faints, isLogarithmic: true).map { pow(10, $0) }
        let seen = zip(faints, factors).map { $0.y[900] * $1 }
        XCTAssertEqual(seen[0] / seen[1], seen[1] / seen[2], accuracy: 0.05 * seen[0] / seen[1])
        XCTAssertGreaterThan(seen[1] / seen[2], 1.1)
        XCTAssertLessThan(seen[1] / seen[2], 10)
        // Magnitudes grow downwards
        let magnitudes = Spreading.shifts([curve(200), curve(200, 5)], isInverted: true)
        XCTAssertGreaterThan(magnitudes[0], -5)
        XCTAssertLessThan(magnitudes[0], 0)

        // The faintest is in sight too, and its noise is not
        var noisy = x.map { 1 + $0 / 1000 }
        for i in stride(from: 0, to: 1000, by: 10) { noisy[i] = -1 }
        noisy[5] = 1e-7
        let range = PlotAxis.logarithmicRange(covering: [[1e9, 2e9], noisy])!
        XCTAssertGreaterThan(range.lowerBound, 0.05)
        XCTAssertLessThan(range.lowerBound, 1)
        XCTAssertGreaterThan(range.upperBound, 2e9)
        XCTAssertLessThan(PlotAxis.logarithmicRange(covering: [[1, 1e9]], top: 100)!.upperBound, 200)
        XCTAssertNil(PlotAxis.logarithmicRange(covering: [[-1, .nan], []]))
        XCTAssertEqual(Spreading.rounded(0.0021), 0.0025, accuracy: 1e-12)
        XCTAssertEqual(Spreading.rounded(9), 10, accuracy: 1e-12)
    }

    func testTiling() {
        let wide = CGSize(width: 1200, height: 600)
        XCTAssertEqual(Tiling.columns(1, in: wide, aspect: 1), 1)
        XCTAssertEqual(Tiling.columns(2, in: wide, aspect: 1), 2)
        XCTAssertEqual(Tiling.columns(2, in: CGSize(width: 600, height: 1200), aspect: 1), 1)
        XCTAssertEqual(Tiling.columns(4, in: CGSize(width: 800, height: 800), aspect: 1), 2)
        XCTAssertEqual(Tiling.columns(3, in: wide, aspect: 10), 1)
        XCTAssertEqual(Tiling.columns(8, in: wide, aspect: 1), 4)
        XCTAssertEqual(Tiling.columns(3, in: .zero, aspect: 1), 1)
        let frames = Tiling.frames(3, in: CGSize(width: 801, height: 801), aspect: 1, gap: 1)
        XCTAssertEqual(frames, [CGRect(x: 0, y: 0, width: 400, height: 400), CGRect(x: 401, y: 0, width: 400, height: 400), CGRect(x: 0, y: 401, width: 400, height: 400)])
    }

    func testCubeShowsMiddlePlane() throws {
        let url = try write { self.image($0, [4, 4, 3], (0..<48).map { Double($0 / 16) }, [], &$1) }
        let file = try FITSFile(url: url)
        let plane = try file.readPlane(file.hdus[0], maxSize: 10)
        XCTAssertEqual(plane.planeIndex, 1)
        XCTAssertEqual(Set(plane.pixels), [1])
        XCTAssertEqual(Set(try file.readPlane(file.hdus[0], maxSize: 10, plane: 2).pixels), [2])
    }

    func testHeaderSyntax() {
        func parts(_ record: String) -> [String] {
            HeaderSyntax.parts(of: record).map { "\($0.part):" + record[$0.range].trimmingCharacters(in: .whitespaces) }
        }
        XCTAssertEqual(parts("NAXIS   =                    2 / number of axes"), ["keyword:NAXIS", "sign:=", "value:2", "comment:/ number of axes"])
        XCTAssertEqual(parts("BUNIT   = 'it''s m/s' / a 'unit'"), ["keyword:BUNIT", "sign:=", "value:'it''s m/s'", "comment:/ a 'unit'"])
        XCTAssertEqual(parts("OPEN    = 'a/b"), ["keyword:OPEN", "sign:=", "value:'a/b"])
        XCTAssertEqual(parts("HIERARCH ESO DET GAIN = 1.5 / gain"), ["keyword:HIERARCH ESO DET GAIN", "sign:=", "value:1.5", "comment:/ gain"])
        XCTAssertEqual(parts("CONTINUE  'x/y&' / more"), ["keyword:CONTINUE", "value:'x/y&'", "comment:/ more"])
        XCTAssertEqual(parts("COMMENT = '*** a / b ***'"), ["commentaryKeyword:COMMENT", "comment:= '*** a / b ***'"])
        XCTAssertEqual(parts("HISTORY made"), ["commentaryKeyword:HISTORY", "comment:made"])
        XCTAssertEqual(parts("END"), ["commentaryKeyword:END"])
        XCTAssertEqual(parts(""), [])
    }

    func testLongStrings() throws {
        let url = try write {
            self.image($0, [4, 4], (0..<16).map(Double.init), ["LONGKEY = 'It''s a &' / first", "CONTINUE  'don''t / stop &' / second", "CONTINUE  'end'", "AFTER   = 'R&'", "OTHER   = 1"], &$1)
        }
        let header = try FITSFile(url: url).hdus[0].header
        XCTAssertEqual(header.string("LONGKEY"), "It's a don't / stop end")
        XCTAssertEqual(header.cards.first { $0.key == "LONGKEY" }?.comment, "first second")
        XCTAssertFalse(header.cards.contains { $0.key == "CONTINUE" })
        XCTAssertEqual(header.cards.first { $0.key == "LONGKEY" }?.continuations.map { $0.trimmingCharacters(in: .whitespaces) },
                       ["CONTINUE  'don''t / stop &' / second", "CONTINUE  'end'"])
        XCTAssertEqual(header.string("AFTER"), "R&")
        XCTAssertEqual(header.recordCount, header.cards.count + 2)
    }

    func testTiles() throws {
        // Two planes, of 0...19 and 20...39
        let url = try write { self.image($0, [5, 4, 2], (0..<40).map(Double.init), [], &$1) }
        let file = try FITSFile(url: url), hdu = file.hdus[0]
        XCTAssertEqual(try file.readTile(hdu, plane: 1, x: 2, y: 1, width: 3, height: 2, binning: 1), [27, 28, 29, 32, 33, 34])
        XCTAssertEqual(try file.readTile(hdu, plane: 0, x: 2, y: 0, width: 2, height: 2, binning: 2), [5, 6.5, 15, 16.5])
        // With only one row of every two allowed for
        XCTAssertEqual(try file.readTile(hdu, plane: 0, x: 2, y: 0, width: 2, height: 2, binning: 2, pixelBudget: 6), [2.5, 4, 12.5, 14])
        XCTAssertEqual(try file.readPixel(hdu, plane: 1, x: 4, y: 3), 39)
    }

    func testStatistics() throws {
        // Two planes; the second is 12...23 with one undefined
        var values = (0..<24).map(Double.init)
        values[13] = .nan
        let url = try write { self.image($0, [4, 3, 2], values, [], &$1) }
        let file = try FITSFile(url: url), hdu = file.hdus[0]
        func statistics(_ file: FITSFile, _ hdu: FITSHDU, _ plane: Int, _ pixels: Int) throws -> (ImageStatistics, pieces: Int) {
            var result: ImageStatistics?, pieces = 0
            while let next = file.addStatistics(of: hdu, plane: plane, to: result, pixels: pixels) { (result, pieces) = (next, pieces + 1) }
            var last = try XCTUnwrap(result)
            last.finish()
            return (last, pieces)
        }
        for (pixels, expected) in [(1000, 1), (4, 3), (1, 3)] {
            let (s, pieces) = try statistics(file, hdu, 1, pixels)
            XCTAssertEqual(pieces, expected)
            XCTAssertEqual([s.count, s.undefined], [11, 1])
            XCTAssertEqual([s.minimum?.value, s.maximum?.value], [12, 23])
            XCTAssertEqual([s.minimum?.x, s.minimum?.y, s.maximum?.x, s.maximum?.y], [0, 0, 3, 2])
            XCTAssertEqual(s.total, 197, accuracy: 1e-9)
            XCTAssertEqual(s.mean, 197 / 11, accuracy: 1e-9)
            XCTAssertEqual(s.median, 18)
            XCTAssertEqual(s.robustDeviation, 3 * 1.4826, accuracy: 1e-9)
            XCTAssertEqual(s.deviation, 3.3153786416, accuracy: 1e-9)
            XCTAssertFalse(s.isSampled || s.isIncomplete)
        }
        // Nothing defined, and a truncated file
        let empty = try write("empty.fits") { self.image($0, [2, 2], [.nan, .nan, .nan, .nan], [], &$1) }
        let nothing = try FITSFile(url: empty), none = try statistics(nothing, nothing.hdus[0], 0, 10).0
        XCTAssertNil(none.minimum)
        XCTAssertTrue(none.mean.isNaN && none.median.isNaN && none.deviation.isNaN && none.undefined == 4)
        let whole = try write("whole.fits") { self.image($0, [100, 100], (0..<10_000).map(Double.init), [], &$1) }
        let cut = directory.appendingPathComponent("cut.fits")
        try Data(contentsOf: whole).prefix(20_000).write(to: cut)
        let broken = try FITSFile(url: cut), part = try statistics(broken, broken.hdus[0], 0, 100).0
        XCTAssertTrue(part.isIncomplete && part.count > 0 && part.count < 10_000)
    }

    func testStatisticsOfColumns() throws {
        let url = try write {
            self.table($0, [("flux", "E", "", [1.5, .nan, 3.5, 100]), ("n", "J", "", [4, 1, 3, 2])], rows: 4, &$1)
        }
        let file = try FITSFile(url: url), hdu = file.hdus[1]
        guard case .table(_, let columns) = hdu.content else { return XCTFail() }
        let flux = try file.statistics(of: columns[0], in: hdu)
        XCTAssertEqual([flux.minimum, flux.maximum], ["1.5", "100.0"])
        XCTAssertEqual([flux.values.count, flux.values.undefined], [3, 1])
        XCTAssertEqual([flux.values.median, flux.values.mean], [3.5, 35])
        let some = try file.statistics(of: columns[0], in: hdu, rows: [true, true, true, false])
        XCTAssertEqual([some.maximum, "\(some.values.mean)", "\(some.values.undefined)"], ["3.5", "2.5", "1"])
        let none = try file.statistics(of: columns[1], in: hdu, rows: [false, false, false, false])
        XCTAssertEqual([none.minimum, none.maximum], ["", ""])
        XCTAssertEqual(try file.statistics(of: columns[1], in: hdu).maximum, "4")
        // Too long for floating point
        let text = directory.appendingPathComponent("ids.csv")
        try "id,x\n4611686018427387905,1\n4611686018427387903,2\n".write(to: text, atomically: true, encoding: .utf8)
        let other = try FITSFile(url: text), ids = try XCTUnwrap(other.hdus.last)
        guard case .table(_, let long) = ids.content else { return XCTFail() }
        let exact = try other.statistics(of: long[0], in: ids)
        XCTAssertEqual([exact.minimum, exact.maximum], ["4611686018427387903", "4611686018427387905"])
    }

    func testOverview() throws {
        let pixels = [Double](repeating: 1, count: 20_000)
        let sky = ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "CRVAL1  = 150.0", "CRVAL2  = 20.0", "CRPIX1  = 100.5", "CRPIX2  = 50.5", "RADESYS = 'ICRS'"]
        let url = try write {
            self.image($0, [], [], ["OBJECT  = 'M 51'", "TELESCOP= 'Big'", "FILTER  = 'N/A'", "DATE-OBS= '2026-01-02T03:04:05'", "EXPTIME = 30.0"], &$1)
            // The north to the left, and the east down
            self.image($0, [200, 100], pixels, sky + ["CD1_1   = 0.0", "CD1_2   = -0.001", "CD2_1   = -0.001", "CD2_2   = 0.0", "BUNIT   = 'adu'"], &$1)
            self.image($0, [200, 100], pixels, sky + ["CDELT1  = 0.001", "CDELT2  = 0.002", "OBJECT  = 'other'"], &$1)
            self.image($0, [200, 100], pixels, ["CTYPE1  = 'RA---AIT'", "CTYPE2  = 'DEC--AIT'"], &$1)
            self.image($0, [200, 100], pixels, ["CTYPE1  = 'WAVE'", "CUNIT1  = 'Angstrom'", "CRVAL1  = 4000.0", "CDELT1  = 2.0", "CRPIX1  = 1.0"], &$1)
        }
        let file = try FITSFile(url: url)
        func rows(_ i: Int) -> [String: String] {
            Dictionary(Overview.rows(of: file.hdus[i], primary: file.hdus[0]).map { ($0.title, $0.value + ($0.note.isEmpty ? "" : " | " + $0.note)) }, uniquingKeysWith: { a, _ in a })
        }
        XCTAssertEqual(rows(0), ["Object": "M 51", "Type": "Header only", "Telescope": "Big", "Observed": "2026-01-02 03:04:05", "Exposure": "30 s"])
        let first = rows(1)
        XCTAssertEqual(first["Object"], "M 51")
        XCTAssertEqual([first["Size"], first["Values"]], ["200 × 100", "64-bit floating point | in adu"])
        XCTAssertEqual(first["Centre"], "10:00:00.00 +20:00:00.0")
        XCTAssertEqual([first["Field of view"], first["Pixel scale"]], ["12′ × 6′", "3.6″ | in the centre"])
        XCTAssertEqual([first["North"], first["Projection"], first["System"]], ["90.0° to the left of up", "TAN", "ICRS"])
        let second = rows(2)
        XCTAssertEqual(second["Object"], "other")
        XCTAssertEqual([second["Pixel scale"], second["North"]], ["3.6″ × 7.2″ | in the centre", "up | mirrored"])
        XCTAssertEqual(rows(3)["Projection"], "AIT | not supported")
        XCTAssertNil(rows(3)["Centre"])
        XCTAssertEqual(rows(4)["Wavelength"], "4000 – 4398 Å")
        XCTAssertEqual(Overview.rows(of: Plot.points(x: [3, .nan, 1], y: [1, 2, 3], xLabel: "Time, d", yLabel: "")).map(\.value), ["3", "1 – 3 d"])
    }

    func testSEP() {
        XCTAssertEqual(String(cString: sep_version_string), "1.5.5-dev")
        // A slope, with a bright strip that is masked
        let width = 256, height = 128
        var pixels = (0..<width * height).map { Float($0 % width) + 1000 }, mask = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height { for x in 0..<10 { pixels[y * width + x] = 50_000; mask[y * width + x] = 1 } }
        pixels.withUnsafeMutableBytes { pixels in
            mask.withUnsafeMutableBytes { mask in
                var image = sep_image(), background: UnsafeMutablePointer<sep_bkg>?
                (image.data, image.dtype, image.w, image.h) = (pixels.baseAddress.map { UnsafeRawPointer($0) }, SEP_TFLOAT, Int64(width), Int64(height))
                (image.mask, image.mdtype) = (mask.baseAddress.map { UnsafeRawPointer($0) }, SEP_TBYTE)
                XCTAssertEqual(sep_background(&image, 32, 32, 1, 1, 0, &background), 0)
                XCTAssertEqual(sep_bkg_pix(background, 128, 64), 1128, accuracy: 2)
                XCTAssertEqual(sep_bkg_pix(background, 21, 64), 1021, accuracy: 6)
                sep_bkg_free(background)
            }
        }
    }

    func testCorrections() throws {
        // A curved background with a source, and an overscan on the left
        let width = 300, height = 200
        func sky(_ x: Int, _ y: Int) -> Double { 1000 + 0.002 * Double(x * x) + Double(y) }
        var values = (0..<width * height).map { sky($0 % width, $0 / width) + Double($0 * 7919 % 11) - 5 }
        for y in 0..<height { for x in 0..<20 { values[y * width + x] = 300 } }
        values[100 * width + 150] = 9000
        values[50 * width + 200] = .nan
        let url = try write { self.image($0, [width, height], values, ["DATASEC = '[21:300,1:200]'"], &$1) }
        let file = try FITSFile(url: url), hdu = file.hdus[0]

        var chosen = Corrections()
        XCTAssertNil(try file.correction(chosen, of: hdu, plane: 0))
        chosen.crop = .dataSection
        let cropped = try XCTUnwrap(file.correction(chosen, of: hdu, plane: 0))
        XCTAssertEqual([cropped.x, cropped.y], [20..<300, 0..<200])
        let edge = try file.readTile(hdu, plane: 0, x: 18, y: 10, width: 4, height: 1, binning: 1, corrected: cropped)
        XCTAssertEqual(edge.map(\.isNaN), [true, true, false, false])
        XCTAssertEqual(Double(edge[2]), values[10 * width + 20], accuracy: 1e-3)
        // Averages are only of the pixels left
        let binned = try file.readTile(hdu, plane: 0, x: 16, y: 10, width: 1, height: 1, binning: 8, corrected: cropped)[0]
        XCTAssertGreaterThan(binned, 900)

        chosen.subtractsBackground = true
        chosen.cell = 32
        let correction = try XCTUnwrap(file.correction(chosen, of: hdu, plane: 0))
        XCTAssertNil(correction.value(300, x: 5, y: 5))
        for (x, y) in [(60, 40), (150, 100), (250, 150), (120, 20)] {
            XCTAssertEqual(try XCTUnwrap(correction.value(sky(x, y), x: x, y: y)), 0, accuracy: 2.5, "at \(x), \(y)")
        }
        // The same by whatever way it is read
        let pixel = try XCTUnwrap(correction.value(values[100 * width + 151], x: 151, y: 100))
        let tile = try file.readTile(hdu, plane: 0, x: 150, y: 100, width: 2, height: 1, binning: 1, corrected: correction)
        XCTAssertEqual(Double(tile[1]), pixel, accuracy: 1e-3)
        XCTAssertEqual(Double(tile[0]), 9000 - sky(150, 100), accuracy: 3)
        let plane = try file.readPlane(hdu, maxSize: 1000, corrected: correction)
        XCTAssertEqual(Double(plane.pixels[100 * width + 151]), pixel, accuracy: 1e-3)
        XCTAssertTrue(plane.pixels[100 * width + 5].isNaN)
        let profile = try file.readProfile(hdu, plane: 0, from: CGPoint(x: 151.5, y: 100.5), to: CGPoint(x: 160.5, y: 100.5), corrected: correction)
        XCTAssertEqual(profile.values[0], pixel, accuracy: 1e-3)

        var statistics: ImageStatistics?
        while let next = file.addStatistics(of: hdu, plane: 0, to: statistics, pixels: 5000, corrected: correction) { statistics = next }
        statistics?.finish(corrected: correction)
        let all = try XCTUnwrap(statistics)
        XCTAssertEqual([all.count, all.undefined], [280 * 200 - 1, 1])
        XCTAssertEqual(all.median, 0, accuracy: 1)
        XCTAssertEqual([all.maximum?.x, all.maximum?.y], [150, 100])

        // Without cropping the overscan is there, but takes no part
        chosen.crop = .none
        let whole = try XCTUnwrap(file.correction(chosen, of: hdu, plane: 0))
        XCTAssertEqual(try XCTUnwrap(whole.value(sky(25, 100), x: 25, y: 100)), 0, accuracy: 4)
        XCTAssertLessThan(try XCTUnwrap(whole.value(300, x: 5, y: 100)), -700)

        chosen.crop = .margins
        chosen.margins.left = 200
        chosen.margins.right = 100
        XCTAssertThrowsError(try file.correction(chosen, of: hdu, plane: 0))
        chosen.isOn = false
        XCTAssertNil(try file.correction(chosen, of: hdu, plane: 0))
    }

    func testDarkAndFlat() throws {
        let width = 60, height = 40, count = width * height
        func dark(_ i: Int) -> Double { 300 + Double(i * 31 % 17) }
        func flat(_ i: Int) -> Double { 20_000 * (0.5 + 0.5 * Double(i % width) / Double(width)) }
        let level = (0..<count).map(flat).sorted()[count / 2]
        // Everything is 100 with the flat at its median
        let raw = (0..<count).map { 100 * flat($0) / level + dark($0) }
        let image = try write { self.image($0, [width, height], raw, ["EXPTIME = 30.0", "FILTER  = 'B'"], &$1) }
        let darkURL = try write("dark.fits") { self.image($0, [width, height], (0..<count).map(dark), ["EXPTIME = 60.0"], &$1) }
        // Not in the first HDU, and with a dead pixel
        let flatURL = try write("flat.fits") {
            self.image($0, [], [], ["FILTER  = 'V'"], &$1)
            self.image($0, [5, 5], [Double](repeating: 1, count: 25), [], &$1)
            self.image($0, [width, height], (0..<count).map { $0 == 7 ? 0 : flat($0) }, [], &$1)
        }
        let file = try FITSFile(url: image), hdu = file.hdus[0]
        var chosen = Corrections()
        (chosen.dark, chosen.flat) = (darkURL, flatURL)
        XCTAssertTrue(chosen.isEmpty)
        chosen.subtractsDark = true
        XCTAssertEqual(chosen.level, 1)
        let first = try XCTUnwrap(file.correction(chosen, of: hdu, plane: 0))
        XCTAssertEqual(try XCTUnwrap(first.value(raw[130], x: 10, y: 2)), 100 * flat(130) / level, accuracy: 1e-3)
        XCTAssertNotNil(first.darkProblem)
        chosen.dividesByFlat = true
        let both = try XCTUnwrap(file.correction(chosen, of: hdu, plane: 0))
        XCTAssertNotNil(both.flatProblem)
        let pixels = try file.readPlane(hdu, maxSize: 100, corrected: both).pixels
        XCTAssertTrue(pixels[7].isNaN)
        XCTAssertTrue(pixels.enumerated().allSatisfy { $0.offset == 7 || abs($0.element - 100) < 0.01 })
        // Corrected before they are averaged
        let binned = try file.readTile(hdu, plane: 0, x: 0, y: 0, width: 15, height: 10, binning: 4, corrected: both)
        XCTAssertTrue(binned.allSatisfy { abs($0 - 100) < 0.01 })
        // The background is of the corrected pixels
        chosen.subtractsBackground = true
        chosen.cell = 32
        let flatSky = try file.readPlane(hdu, maxSize: 100, corrected: file.correction(chosen, of: hdu, plane: 0)).pixels
        XCTAssertTrue(flatSky.enumerated().allSatisfy { $0.offset == 7 || abs($0.element) < 0.02 })

        // Trimmed already
        let trimmed = try write("trimmed.fits") {
            self.image($0, [50, 40], (0..<2000).map { dark($0 / 50 * width + $0 % 50 + 10) }, [], &$1)
        }
        chosen = Corrections()
        (chosen.dark, chosen.subtractsDark) = (trimmed, true)
        XCTAssertThrowsError(try file.correction(chosen, of: hdu, plane: 0)) { XCTAssertTrue($0.localizedDescription.contains("50 × 40")) }
        chosen.crop = .margins
        chosen.margins.left = 10
        let part = try XCTUnwrap(file.correction(chosen, of: hdu, plane: 0))
        XCTAssertEqual(try XCTUnwrap(part.value(raw[130], x: 10, y: 2)), 100 * flat(130) / level, accuracy: 1e-3)
        XCTAssertNil(part.value(raw[125], x: 5, y: 2))
        XCTAssertNil(part.darkProblem)
        chosen.dark = directory.appendingPathComponent("absent.fits")
        XCTAssertThrowsError(try file.correction(chosen, of: hdu, plane: 0))
    }

    func testHiPS() throws {
        let region = SkyRegion(ra: 180, dec: -10.5, radius: 0.25)
        let all = HiPS.common.flatMap(\.surveys)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        XCTAssertEqual(HiPS.name(of: "CDS/P/PanSTARRS/DR1/r"), "Pan-STARRS r")
        XCTAssertEqual(HiPS.name(of: "CDS/P/SHASSA/SM"), "SHASSA SM")
        XCTAssertTrue(HiPS.registry(of: region, id: "CDS/P/DSS2/*").absoluteString.contains("%26%26%20hips_tile_format%3D%2Afits%2A&ID=CDS/P/DSS2/&RA=180.000000&DEC=-10.500000&SR=0.250000&"))

        // The size of the pixels is by the order, whatever else is said
        let found = try HiPS.surveys(Data(#"[{"ID":"b","obs_title":["Second","x"],"hips_order":"8","hips_tile_width":"512","hips_pixel_scale":"0.229"},{"ID":"CDS/P/a/r","hips_order":"99"},{"obs_title":"none"}]"#.utf8))
        XCTAssertEqual(found.map(\.id), ["CDS/P/a/r", "b"])
        XCTAssertEqual(found.map(\.name), ["a r", "Second"])
        XCTAssertEqual(try XCTUnwrap(found[1].scale), 4.473e-4, accuracy: 1e-7)
        XCTAssertNil(found[0].scale)
        XCTAssertEqual(try HiPS.surveys(Data("[\n\n]".utf8)).count, 0)
        XCTAssertThrowsError(try HiPS.surveys(Data("<html>".utf8)))

        // No finer than the survey, and no larger than asked for
        let coarse = try HiPS.request("CDS/P/NVSS", region: region, scale: 0.0025, limit: 2000)
        XCTAssertEqual(coarse.size, 200)
        XCTAssertEqual(coarse.scale, 0.0025, accuracy: 1e-12)
        XCTAssertTrue(coarse.url.absoluteString.hasSuffix("?hips=CDS/P/NVSS&width=200&height=200&fov=0.5000000&projection=TAN&coordsys=icrs&ra=180.000000&dec=-10.500000&format=fits"))
        XCTAssertEqual(try HiPS.request("a", region: region, scale: 1e-5, limit: 2000).size, 2000)
        XCTAssertEqual(try HiPS.request("a", region: region, scale: nil, limit: 1_000_000).size, HiPS.largest)
        XCTAssertLessThan(HiPS.largest * HiPS.largest, 50_000_000)
        XCTAssertEqual(try HiPS.request("a", region: region, scale: 0.4, limit: 2000).size, 100)
        XCTAssertThrowsError(try HiPS.request("a", region: SkyRegion(ra: 0, dec: 0, radius: 90), scale: nil, limit: 2000))

        func image(_ name: String, _ values: [Double]) throws -> Data { try Data(contentsOf: write(name) { self.image($0, [2, 2], values, [], &$1) }) }
        XCTAssertEqual(try HiPS.read(image("sky.fits", [1, 2, .nan, 3]), name: "A/B r").url.lastPathComponent, "A_B r")
        for (n, values) in [[Double](repeating: .nan, count: 4), [0, 0, 0, 0], [5, .nan, 5, 5]].enumerated() {
            XCTAssertThrowsError(try HiPS.read(image("blank\(n).fits", values), name: "a")) { XCTAssertEqual($0.localizedDescription, "The survey has nothing here") }
        }
        XCTAssertThrowsError(try HiPS.read(Data(#"{"title": "Unknown HiPS", "description": "Could not find it"}"#.utf8), name: "a")) { XCTAssertEqual($0.localizedDescription, "Could not find it") }
    }

    func testHiPSGrid() throws {
        let place = ["CRVAL1  = 180.0", "CRVAL2  = 10.0", "CRPIX1  = 2.25", "CRPIX2  = 1.5"]
        let matrix = ["CD1_1   = -2.5E-4", "CD1_2   = 1.5E-4", "CD2_1   = 1.4E-4", "CD2_2   = 2.6E-4"]
        let cases: [[String]] = [
            ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "RADECSYS= 'FK5'", "EQUINOX = 2000.0"] + place + matrix,
            ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "CDELT1  = -3E-4", "CDELT2  = 3E-4", "CROTA2  = 25.0"] + place,
            ["CTYPE1  = 'RA---TAN-SIP'", "CTYPE2  = 'DEC--TAN-SIP'", "A_ORDER = 3", "A_2_0   = 1.5E-2", "A_0_3   = -1.25E-3", "B_ORDER = 2", "B_1_1   = 2E-2", "RADESYS = 'ICRS'"] + place + matrix,
            ["CTYPE1  = 'RA---TPV'", "CTYPE2  = 'DEC--TPV'", "PV1_0   = 1E-5", "PV1_4   = 20.0", "PV2_1   = 1.01", "PV2_5   = 3.0"] + place + matrix,
            ["CTYPE1  = 'RA---ZPN'", "CTYPE2  = 'DEC--ZPN'", "PV2_1   = 1.0", "PV2_3   = 50.0"] + place + matrix,
            // The declination first, each axis having its own polynomial
            ["CTYPE1  = 'DEC--TPV'", "CTYPE2  = 'RA---TPV'", "CRVAL1  = 10.0", "CRVAL2  = 180.0", "CRPIX1  = 2.25", "CRPIX2  = 1.5", "PV1_4   = 20.0", "PV2_1   = 1.01"] + matrix,
            ["CTYPE1  = 'GLON-TAN'", "CTYPE2  = 'GLAT-TAN'"] + place + matrix,
        ]
        for (n, cards) in cases.enumerated() {
            let file = try FITSFile(url: write("grid\(n).fits") { self.image($0, [4, 3], [], cards, &$1) }), header = file.hdus[0].header
            let sky = try XCTUnwrap(SkyCoordinates(header)), grid = try XCTUnwrap(HiPS.Grid(header, width: 4, height: 3))
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(grid.json.utf8)) as? [String: Any])
            XCTAssertEqual(sent["NAXIS1"] as? Int, 4)
            XCTAssertTrue(try HiPS.request("a", grid: grid).absoluteString.contains("?hips=a&wcs=%7B%22NAXIS%22%3A2%2C"))

            // As the service does it: the coordinates of its own, without the distortions
            let answer = try Data(contentsOf: write("answer\(n).fits") {
                self.image($0, [4, 3], (0..<12).map(Double.init), ["WCSAXES = 2", "CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "PC1_1   = 5.0", "CDELT1  = 1.0", "LATPOLE = 10.0", "CPYRIGHT= 'Someone'"], &$1)
            })
            let read = try HiPS.read(answer, name: "a", grid: grid), its = read.hdus[0]
            let new = try XCTUnwrap(SkyCoordinates(its.header))
            XCTAssertEqual(its.header.string("CPYRIGHT"), "Someone")
            XCTAssertNil(its.header.string("PC1_1"))
            XCTAssertEqual(try read.readPlane(its, maxSize: 100).pixels, (0..<12).map(Float.init))
            XCTAssertTrue(new.isSameSystem(as: sky))
            for (x, y) in [(1.0, 1.0), (4, 1), (2, 3), (4.5, 3.5)] {
                let a = try XCTUnwrap(sky.position(x: x, y: y)), b = try XCTUnwrap(new.position(x: x, y: y))
                XCTAssertEqual(a.longitude, b.longitude, accuracy: 1e-11, "\(n)")
                XCTAssertEqual(a.latitude, b.latitude, accuracy: 1e-11, "\(n)")
            }
            XCTAssertThrowsError(try HiPS.read(answer, name: "a", grid: XCTUnwrap(HiPS.Grid(header, width: 5, height: 3))))
            XCTAssertThrowsError(try HiPS.request("a", grid: XCTUnwrap(HiPS.Grid(header, width: 9000, height: 6000))))
        }
        let plain = try FITSFile(url: write("nowhere.fits") { self.image($0, [4, 3], [], [], &$1) })
        XCTAssertNil(HiPS.Grid(plain.hdus[0].header, width: 4, height: 3))
    }

    func testTAP() throws {
        func table(_ fields: [String], _ rows: [[String]], after: String = "") -> Data {
            let names = fields.map { "<FIELD name=\"\($0)\" datatype=\"char\" arraysize=\"*\"/>" }.joined()
            let cells = rows.map { row -> String in "<TR>" + row.map { "<TD>\($0)</TD>" }.joined() + "</TR>" }.joined()
            let text = "<?xml version='1.0'?><VOTABLE><RESOURCE type=\"results\"><INFO name=\"QUERY_STATUS\" value=\"OK\"/><TABLE>\(names)<DATA><TABLEDATA>\(cells)</TABLEDATA></DATA></TABLE>\(after)</RESOURCE></VOTABLE>\n"
            return Data(text.utf8)
        }
        let tables = try TAP.tables(table(["description", "TABLE_NAME"], [["Second\n   one", "s.b10"], ["", "s.b9"], ["Again", "s.b9"], ["none", ""]]))
        XCTAssertEqual(tables, [TAP.Table(name: "s.b9", about: ""), TAP.Table(name: "s.b10", about: "Second one")])
        XCTAssertTrue(TAP.columnsQuery("a'b").hasSuffix("= 'a''b'"))

        // The main position by its UCD, then by the names
        let columns = try TAP.columns(table(["column_name", "unit", "ucd", "description"], [["ra2", "deg", "pos.eq.ra", ""], ["ra", "deg", "pos.eq.ra;meta.main", "x"], ["dec", "deg", "POS.EQ.DEC;META.MAIN", ""], ["size", "", "", ""], ["B-V", "", "", ""]]))
        let region = SkyRegion(ra: 180, dec: -10.5, radius: 0.25)
        XCTAssertEqual(TAP.query("s.t", columns: columns, chosen: ["B-V", "size", "ra"], region: region),
                       "SELECT ra, \"size\", \"B-V\"\nFROM s.t\nWHERE 1 = CONTAINS(\n  POINT('ICRS', ra, dec),\n  CIRCLE('ICRS', 180.000000, -10.500000, 0.250000))")
        XCTAssertEqual(TAP.query("II/246/out", columns: Array(columns.suffix(2)), region: region), "SELECT *\nFROM \"II/246/out\"")
        XCTAssertEqual(TAP.query("\"II/246/out\"", columns: [], region: nil), "SELECT *\nFROM \"II/246/out\"")
        let named = ["RAJ2000", "DEJ2000"].map { TAP.Column(name: $0, unit: "", ucd: "", about: "") }
        XCTAssertEqual(TAP.position(in: named)?.dec, "DEJ2000")
        XCTAssertEqual(TAP.name(of: "-- from nowhere\nselect * from\n \"II/246/out\" where 1=1"), "II/246/out")
        XCTAssertEqual(TAP.name(of: "SELECT a FROM gaiadr3.gaia_source AS g"), "gaiadr3.gaia_source")
        XCTAssertEqual(TAP.name(of: "SELECT 1"), "Query")

        XCTAssertEqual(TAP.address(" dc.g-vo.org/tap/ ")?.absoluteString, "https://dc.g-vo.org/tap")
        XCTAssertNil(TAP.address("file:///etc"))
        XCTAssertNil(TAP.address(""))
        XCTAssertTrue(TAP.common.allSatisfy { TAP.address($0.id)?.absoluteString == $0.id })
        let service = try XCTUnwrap(TAP.address("https://a.org/tap")), sent = TAP.request("SELECT a+b\nFROM t", to: service, limit: 7, isJob: true)
        XCTAssertEqual(sent.url?.absoluteString, "https://a.org/tap/async")
        XCTAssertEqual(sent.httpBody.map { String(decoding: $0, as: UTF8.self) }, "REQUEST=doQuery&LANG=ADQL&FORMAT=votable&MAXREC=7&QUERY=SELECT%20a%2Bb%0AFROM%20t")

        // Jobs
        let at = try XCTUnwrap(TAP.link("http://a.org:80/tap/async/1", from: service))
        XCTAssertEqual(at.absoluteString, "https://a.org/tap/async/1")
        XCTAssertNil(TAP.link("file:///etc/passwd", from: service))
        XCTAssertEqual(TAP.start(at).url?.absoluteString, "https://a.org/tap/async/1/phase")
        func job(_ text: String) throws -> TAP.Job { try TAP.job(Data(text.utf8), at: at) }
        let done = try job("<uws:job><uws:phase>COMPLETED</uws:phase><uws:results><uws:result id=\"result\" xlink:href=\"/tap/x?a=1&amp;b=2\"/></uws:results></uws:job>")
        XCTAssertEqual(done.state, .done)
        XCTAssertEqual(done.result.absoluteString, "https://a.org/tap/x?a=1&b=2")
        XCTAssertEqual(try job("<job><phase>EXECUTING</phase></job>").state, .running)
        XCTAssertEqual(try job("<job><phase>PENDING</phase></job>").result.absoluteString, "https://a.org/tap/async/1/results/result")
        let failed = try job("<uws:job><uws:phase>ERROR</uws:phase><uws:errorSummary><uws:message><![CDATA[Unknown column\n - &#039;x&#039; &lt;1&gt;]]></uws:message></uws:errorSummary></uws:job>")
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.problem, "Unknown column - 'x' <1>")
        XCTAssertThrowsError(try job("<html/>"))

        // Answers
        let whole = try TAP.read(table(["a"], [["x"], ["y"]]), name: "s/t", limit: 10)
        XCTAssertEqual(whole.count, 2)
        XCTAssertFalse(whole.isCut)
        XCTAssertEqual(whole.file?.url.lastPathComponent, "s_t")
        XCTAssertTrue(try TAP.read(table(["a"], [["x"], ["y"]]), name: "t", limit: 2).isCut)
        XCTAssertTrue(try TAP.read(table(["a"], [["x"]], after: "<INFO name=\"QUERY_STATUS\" value=\"OVERFLOW\">More</INFO>"), name: "t", limit: 10).isCut)
        XCTAssertNil(try TAP.read(table(["a"], []), name: "t", limit: 10).file)
        XCTAssertThrowsError(try TAP.read(table(["a"], [["x"]], after: "<INFO value=\"ERROR\" name=\"QUERY_STATUS\">Out of\n time</INFO>"), name: "t", limit: 10)) { XCTAssertEqual($0.localizedDescription, "Out of time") }
        XCTAssertThrowsError(try TAP.read(table(["a"], [["x"]]).dropLast(30), name: "t", limit: 10))
        XCTAssertThrowsError(try TAP.read(Data("<html></html>".utf8), name: "t", limit: 10))
    }

    func testDescriptiveColumns() throws {
        func names(_ columns: [String]) throws -> [String] {
            let file = try FITSFile(url: write("described\(columns.count).fits") { fptr, status in
                self.table(fptr, columns.map { ($0, "D", "", [1, 2]) }, rows: 2, &status)
            })
            guard case .table(_, let found)? = file.hdus.last?.content else { return [] }
            return PositionKind.descriptive(found).map(\.name)
        }
        XCTAssertEqual(try names(["_RAJ2000", "RA_ICRS", "DE_ICRS", "e_RA_ICRS", "Source", "Plx", "e_Plx", "Gmag", "GLON", "FLUXERR_APER"]), ["Source", "Plx", "Gmag"])
        XCTAssertEqual(try names(["RA", "DEC", "e_RA"]), ["RA", "DEC", "e_RA"])
    }

    func testVizieR() throws {
        func position(_ text: String) -> [Double]? { SkyRegion.position(text).map { [$0.ra, $0.dec] } }
        for text in ["10:00:36 -00:12:00", "10 00 36 -00 12 00", "10h00m36s -0d12m00s", "150.15 -0.2", "150.15, -0.2", "150.15-0.2".replacing("-", with: " -")] {
            let at = try XCTUnwrap(position(text), text)
            XCTAssertEqual(at[0], 150.15, accuracy: 1e-9, text)
            XCTAssertEqual(at[1], -0.2, accuracy: 1e-9, text)
        }
        XCTAssertEqual(position("10 00 36 02 12 00")?[1] ?? 0, 2.2, accuracy: 1e-9)
        for text in ["", "M31", "47 Tuc", "150.15", "400 10", "10 100", "10 00 36 +02 12 00 5 6 7"] { XCTAssertNil(position(text), text) }
        let region = SkyRegion(ra: 150.15, dec: -0.2, radius: 0.5)
        XCTAssertEqual(region.positionText, "10:00:36.00 -00:12:00.0")

        // The circle has the corners in it
        let cards = ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "CRVAL1  = 359.99", "CRVAL2  = 60", "CRPIX1  = 50.5", "CRPIX2  = 100.5", "CDELT1  = -0.001", "CDELT2  = 0.001"]
        func sky(_ more: [String]) throws -> SkyCoordinates { try XCTUnwrap(SkyCoordinates(FITSHeader(cards: (cards + more).map { FITSCard($0) }))) }
        let around = try XCTUnwrap(sky([]).region(width: 100, height: 200))
        XCTAssertEqual(around.ra, 359.99, accuracy: 1e-6)
        XCTAssertEqual(around.dec, 60, accuracy: 1e-6)
        XCTAssertEqual(around.radius, 0.05 * 5.0.squareRoot(), accuracy: 1e-5)
        XCTAssertNil(try sky(["EQUINOX = 1950"]).region(width: 100, height: 200))

        let query = try VizieR.Query(catalogue: " I/355/gaiadr3 ", region: region, constraints: "Gmag < 18, Plx>=1; Gmag>10, Class=S*", limit: 50)
        XCTAssertEqual(query.name, "Gaia DR3")
        let url = query.url(on: .harvard).absoluteString
        XCTAssertTrue(url.hasPrefix("https://vizier.cfa.harvard.edu/viz-bin/votable?-source=I/355/gaiadr3&-c=150.150000-0.200000&-c.rm=30.0000&-out.max=50&"), url)
        XCTAssertTrue(url.hasSuffix("&-sort=Gmag&Gmag=%3C18%20%26%20%3E10&Plx=%3E%3D1&Class=S%2A"), url)
        XCTAssertTrue(try VizieR.Query(catalogue: "J/A+A/1", region: SkyRegion(ra: 1, dec: 2, radius: 1), limit: 5).url(on: .harvard).absoluteString.contains("-source=J/A%2BA/1&-c=1.000000%2B2.000000&"))
        for wrong in ["Gmag", "<18", "Gmag<", "10<Gmag<18"] {
            XCTAssertThrowsError(try VizieR.Query(catalogue: "II/246", region: region, constraints: wrong, limit: 5), wrong) { XCTAssertEqual(($0 as? VizieR.Failure)?.isMistake, true) }
        }

        func answer(_ inside: String, _ end: String = "</VOTABLE>\n") throws -> VizieR.Answer {
            try VizieR.read(Data(("<?xml version=\"1.0\"?>\n<VOTABLE version=\"1.4\">\n<INFO ID=\"Target\" name=\"-c\" value=\"150+2\">\n</INFO>" + inside + end).utf8), name: "J/A+A/1")
        }
        func table(_ name: String, _ rows: String) -> String {
            "<RESOURCE><TABLE name=\"\(name)\"><FIELD name=\"_RAJ2000\" datatype=\"double\"/><FIELD name=\"Source\" datatype=\"long\"/><DATA><TABLEDATA>\(rows)</TABLEDATA></DATA></TABLE></RESOURCE>"
        }
        let row = "<TR><TD>10.5</TD><TD>3918213318846907648</TD></TR>", blank = "<INFO name=\"Error\" value=\" \"/><INFO name=\"Error\" value=\" -- no connection\"/>"
        let good = try answer(table("a", row + row) + table("b", "") + blank)
        XCTAssertEqual(good.count, 2)
        XCTAssertFalse(good.isCut)
        XCTAssertNil(good.problem)
        let file = try XCTUnwrap(good.file)
        XCTAssertEqual(file.url.lastPathComponent, "J_A+A_1")
        // With the empty primary one, and without the table with no rows
        XCTAssertEqual(file.hdus.count, 2)
        XCTAssertTrue(try answer(table("a", row) + "<INFO name=\"Warning\" value=\"truncated result (maxtup=1)\"/>").isCut)
        let part = try answer(table("a", row) + "<INFO name=\"Error\" value=\"(pipe) Request has been interrupted\"/>")
        XCTAssertEqual(part.problem, "(pipe) Request has been interrupted")
        // Told after all the rows, it is of something else
        let late = "<INFO name=\"Error\" value=\"Postgres connect error\"/>"
        func matches(_ count: Int) -> String { "<INFO name=\"matches\" value=\"\(count)\">matching records</INFO>" }
        XCTAssertNil(try answer(table("a", row) + matches(1) + table("b", row) + matches(1) + late).problem)
        XCTAssertEqual(try answer(table("a", row) + matches(2) + late).problem, "Postgres connect error")
        XCTAssertEqual(try answer(table("a", row) + late).problem, "Postgres connect error")
        XCTAssertEqual(try answer(table("a", "") + matches(0) + late).count, 0)
        XCTAssertThrowsError(try answer(table("a", "") + late))
        let nothing = try answer(table("a", ""))
        XCTAssertNil(nothing.file)
        XCTAssertEqual(nothing.count, 0)
        XCTAssertNil(try answer("<RESOURCE></RESOURCE>").file)
        // Nothing found is not the same as nothing done
        func failure(_ inside: String, _ end: String = "</VOTABLE>") -> VizieR.Failure? {
            do { _ = try answer(inside, end) } catch { return error as? VizieR.Failure }
            return nil
        }
        XCTAssertEqual(failure(table("a", "") + "<INFO name=\"Error\" value=\"(pipe) Request has been interrupted\"/>")?.isMistake, false)
        XCTAssertEqual(failure("<INFO ID=\"Error\" name=\"Error\" value=\"Table or Catalog not found: J/A+A/1\"/>")?.message, "Table or Catalog not found: J/A+A/1")
        let wrong = failure(table("a", row) + "<INFO name=\"Warning\" value=\"Bad col/cst &quot;Foo=&lt;16&quot;, table: a\"/>")
        XCTAssertEqual(wrong?.isMistake, true)
        XCTAssertTrue(wrong?.message.contains("\"Foo=<16\"") ?? false)
        XCTAssertNotNil(failure(table("a", row), ""))
        XCTAssertThrowsError(try VizieR.read(Data("<!doctype html><html></html>".utf8), name: "a"))
    }

    func testPSF() throws {
        // Stars that get wider to the right, with others near them, and what is not to be taken for them
        let width = 250, height = 170
        var state: UInt64 = 5
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 33) / Double(1 << 31)
        }
        func sigma(_ x: Double) -> Double { 1.35 + 0.3 * x / Double(width) }
        var values = (0..<width * height).map { _ in 300 + (0..<12).reduce(0) { sum, _ in sum + random() - 0.5 } * 4 }
        func add(_ cx: Double, _ cy: Double, _ flux: Double, _ sigma: Double) {
            for y in max(Int(cy) - 14, 0)...min(Int(cy) + 14, height - 1) { for x in max(Int(cx) - 14, 0)...min(Int(cx) + 14, width - 1) {
                values[y * width + x] += flux / (2 * .pi * sigma * sigma) * exp(-(pow(Double(x) - cx, 2) + pow(Double(y) - cy, 2)) / (2 * sigma * sigma))
            } }
        }
        var bright: [(Double, Double)] = []
        for k in 0..<24 {
            let x = 24 + 38 * Double(k % 6) + 4 * random(), y = 22 + 38 * Double(k / 6) + 4 * random(), flux = 15_000 + 40_000 * random()
            switch k {
            case 9: add(x, y, 400_000, 4)
            case 20: values[Int(y) * width + Int(x)] += 9000
            case 15: add(x, y, 900_000, sigma(x))
            default:
                add(x, y, flux, sigma(x))
                // With another one near it
                add(x + 9, y - 1, 0.3 * flux, sigma(x + 9))
                bright += [(x, y), (x + 9, y - 1)]
            }
        }
        // One of them is saturated
        values = values.map { min($0, 40_000) }
        let file = try FITSFile(url: write { self.image($0, [width, height], values, ["SATURATE= 40000"], &$1) }), area = try file.detectionArea(of: file.hdus[0], plane: 0, corrected: nil, cell: 64)
        var detection = Detection()
        detection.threshold = 5
        let found = try area.detect(detection), psf = try area.psf(of: found)
        XCTAssertEqual(psf.degree, 1)
        XCTAssertGreaterThan(psf.usedCount, 30)
        for star in psf.stars { XCTAssertTrue(bright.contains { hypot($0.0 + 1 - star.x, $0.1 + 1 - star.y) < 1 }, "\(star.x) \(star.y)") }
        for x in [40.0, 125, 210] {
            let shape = psf.shape(x: x, y: 85)
            XCTAssertEqual(shape.fwhm, 2.3548 * sigma(x - 1), accuracy: 0.06)
            XCTAssertEqual(shape.elongation, 1, accuracy: 0.04)
            XCTAssertEqual(shape.profile[0].value, 1, accuracy: 0.02)
            // By pixels, with the star in the middle of one
            let (side, pixels) = shape.picture, middle = side * side / 2
            XCTAssertEqual(pixels[middle], 1, accuracy: 0.02)
            XCTAssertEqual(pixels[middle + 2], exp(-2 / pow(sigma(x - 1), 2)), accuracy: 0.03)
            // With no light of the others
            XCTAssertEqual(try XCTUnwrap(shape.profile.first { $0.radius == 6 }).value, exp(-18 / pow(sigma(x - 1), 2)), accuracy: 0.004)
        }
        let constant = try area.psf(of: found, options: PSFOptions(degree: 0))
        XCTAssertEqual(constant.shape(x: 40, y: 85).fwhm, constant.shape(x: 210, y: 85).fwhm)
        let table = try psf.table(name: "stars"), rows = try XCTUnwrap(table.hdus.last)
        guard case .table(let count, let columns) = rows.content else { return XCTFail("Not a table") }
        XCTAssertEqual(count, psf.stars.count)
        XCTAssertNotNil(PositionKind.pixels.columns(in: columns))
        detection.threshold = 5000
        XCTAssertThrowsError(try area.psf(of: try area.detect(detection)))
    }

    /// Pairs of stars that overlap, and single ones, all getting wider to the right.
    /// - Parameter apart: From one of a pair to the other.
    private func starPairs(apart: (x: Double, y: Double)) throws -> (file: FITSFile, psf: PSF, stars: [(x: Double, y: Double, flux: Double, isPaired: Bool)]) {
        let width = 260, height = 200, nodes = 41, middle = (x: 130.0, y: 100.0)
        func star(_ sigma: Double) -> [Double] {
            var values: [Double] = []
            for i in 0..<nodes * nodes {
                let x = Double(i % nodes - 20) / 2, y = Double(i / nodes - 20) / 2
                values.append(exp(-(x * x + y * y) / (2 * sigma * sigma)))
            }
            let sum = values.reduce(0, +)
            return values.map { $0 / sum }
        }
        let change: [Double] = zip(star(1.75), star(1.25)).map { ($0 - $1) / 2 }
        let planes = star(1.5) + change + [Double](repeating: 0, count: nodes * nodes)
        let psf = PSF(nodes: nodes, sampling: 0.5, degree: 1, middle: middle, half: (130, 100), planes: planes, stars: [])
        var state: UInt64 = 5
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 33) / Double(1 << 31)
        }
        var values = [Double](repeating: 300, count: width * height), stars: [(x: Double, y: Double, flux: Double, isPaired: Bool)] = []
        for i in values.indices { for _ in 0..<12 { values[i] += 4 * (random() - 0.5) } }
        for k in 0..<30 {
            let x = 22 + 42 * Double(k % 6) + 3 * random(), y = 22 + 38 * Double(k / 6) + 3 * random(), flux = 20_000 + 20_000 * random()
            stars.append((x, y, flux, k % 3 != 0))
            if k % 3 != 0 { stars.append((x + apart.x, y + apart.y, 0.4 * flux, true)) }
        }
        // Positions as of FITS
        for star in stars {
            let light = psf.light(x: star.x, y: star.y)
            for y in Int(star.y) - 11...Int(star.y) + 11 { for x in Int(star.x) - 11...Int(star.x) + 11 { values[(y - 1) * width + x - 1] += star.flux * light(Double(x) - star.x, Double(y) - star.y) } }
        }
        let cards = ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "CRPIX1  = 130", "CRPIX2  = 100", "CRVAL1  = 180", "CRVAL2  = 10", "CDELT1  = -0.0002777777777777778", "CDELT2  = 0.0002777777777777778",
                     "DATASEC = '[8:255,5:196]'"]
        let file = try FITSFile(url: write { self.image($0, [width, height], values, cards, &$1) })
        return (file, psf, stars)
    }

    func testPSFPhotometry() throws {
        let (file, psf, stars) = try starPairs(apart: (6, 3.5)), hdu = file.hdus[0]
        let area = try file.detectionArea(of: hdu, plane: 0, corrected: nil, cell: 64), plain = try area.detect(Detection())
        XCTAssertFalse(plain.hasPSF)
        XCTAssertEqual([area.x, area.y], [7, 4])
        let found = try area.measured(plain, by: psf)
        XCTAssertEqual(found.count, stars.count)
        var worst = 0.0
        for star in stars {
            func distance(_ object: DetectedObjects.Object) -> Double { hypot(object.x - star.x, object.y - star.y) }
            let object = try XCTUnwrap(found.objects.min { distance($0) < distance($1) }), light = try XCTUnwrap(object.psf)
            XCTAssertEqual(light.light.flux / star.flux, 1, accuracy: 0.03)
            XCTAssertLessThan(abs(light.light.flux - star.flux), 5 * light.light.error)
            XCTAssertEqual(light.x, star.x, accuracy: 0.05)
            XCTAssertEqual(light.y, star.y, accuracy: 0.05)
            XCTAssertEqual(light.chi2, 1, accuracy: 0.4)
            XCTAssertEqual(light.flags, 0)
            worst = max(worst, abs(object.circle.flux / star.flux - 1))
            // As the circle over the image has it, from 0 at the corner. By itself, a star is not told from its neighbours
            let point = CGPoint(x: star.x - 0.5, y: star.y - 0.5)
            XCTAssertEqual(found.light(at: point)?.flux, light.light.flux)
            if !star.isPaired { XCTAssertEqual(try XCTUnwrap(file.readLight(hdu, plane: 0, at: point, by: psf, gain: nil)).flux / star.flux, 1, accuracy: 0.03) }
        }
        // The circles have the light of the neighbours
        XCTAssertGreaterThan(worst, 0.1)
        XCTAssertNil(found.light(at: CGPoint(x: 5, y: 5)))
        XCTAssertNil(plain.light(at: CGPoint(x: stars[0].x, y: stars[0].y)))

        let sky = try XCTUnwrap(area.sky), positions = stars.map { sky.position(x: $0.x, y: $0.y)! }
        let reference = CalibrationReference(ra: positions.map(\.longitude), dec: positions.map(\.latitude), magnitudes: stars.map { 25 - 2.5 * log10($0.flux) })
        var options = CalibrationOptions()
        options.radius = 1
        // Those with neighbours are left out of the catalogue, and the circles lack the same part of the others
        let circles = try Calibration(plain, by: reference, scale: 1 / 3600, options: options)
        options.photometry = .psf
        let result = try Calibration(found, by: reference, scale: 1 / 3600, options: options)
        XCTAssertEqual(circles.photometry, .aperture)
        XCTAssertEqual(result.photometry, .psf)
        XCTAssertEqual(result.zeroPoint, 25, accuracy: 0.01)
        XCTAssertNotEqual(circles.zeroPoint, result.zeroPoint)
        XCTAssertGreaterThan(try XCTUnwrap(result.depth), try XCTUnwrap(circles.depth) + 0.2)
        XCTAssertEqual(found.measurements(by: .psf)[0].magnitude, found.objects[0].psf!.light.magnitude)
        // There are no such fluxes
        XCTAssertThrowsError(try Calibration(plain, by: reference, scale: 1 / 3600, options: options))

        let table = try found.table(name: "x", calibration: result), made = try XCTUnwrap(table.hdus.last)
        guard case .table(_, let columns) = made.content else { return XCTFail("Not a table") }
        func column(_ name: String) throws -> [Double] { try table.readValues(XCTUnwrap(columns.first { $0.name == name }), of: made) }
        for (total, magnitude) in zip(try column("MAG_CAL"), try column("MAG_PSF")) { XCTAssertEqual(total, magnitude + result.zeroPoint, accuracy: 1e-4) }
        XCTAssertEqual(try column("FLUX_PSF")[0], found.objects[0].psf!.light.flux, accuracy: 0.01)
        guard case .table(_, let before) = try XCTUnwrap(try found.withoutPSF.table(name: "x").hdus.last).content else { return XCTFail("Not a table") }
        XCTAssertFalse(before.contains { $0.name.hasSuffix("_PSF") })
    }

    func testDetectingAgain() throws {
        // Too close for them to be told apart at first
        let (file, psf, stars) = try starPairs(apart: (4.6, 2.5)), hdu = file.hdus[0]
        let area = try file.detectionArea(of: hdu, plane: 0, corrected: nil, cell: 64), first = try area.measured(try area.detect(Detection()), by: psf)
        XCTAssertLessThan(first.count, stars.count - 10)
        let found = try area.detectAgain(Detection(), besides: first, by: psf)
        XCTAssertEqual(found.count, stars.count)
        XCTAssertEqual(found.addedCount, stars.count - first.count)
        for (now, before) in zip(found.objects, first.objects) { XCTAssertEqual([now.x, now.y, Double(now.pass)], [before.x, before.y, 1]) }
        for star in stars {
            let light = try XCTUnwrap(found.objects.compactMap(\.psf).min { hypot($0.x - star.x, $0.y - star.y) < hypot($1.x - star.x, $1.y - star.y) })
            XCTAssertEqual(light.x, star.x, accuracy: 0.06)
            XCTAssertEqual(light.y, star.y, accuracy: 0.06)
            XCTAssertEqual(light.light.flux / star.flux, 1, accuracy: 0.03)
        }
        // There is nothing more, and by the same PSF they are the same
        XCTAssertEqual(try area.detectAgain(Detection(), besides: found, by: psf).count, stars.count)
        let anew = try area.measured(found, by: psf)
        for (now, before) in zip(anew.objects, found.objects) { XCTAssertEqual(now.psf!.light.flux / before.psf!.light.flux, 1, accuracy: 0.01) }
        XCTAssertEqual(found.withoutPSF.count, first.count)

        // Without them only the noise is left, of 4, but what is measured is still there
        let whole = try file.correction(nil, without: found, by: psf, of: hdu), part = try file.correction(nil, without: first, by: psf, of: hdu)
        func deviation(_ correction: ImageCorrection?) throws -> Double {
            let pixels = try file.readTile(hdu, plane: 0, x: 10, y: 10, width: 240, height: 180, binning: 1, corrected: correction).map(Double.init), mean = pixels.reduce(0, +) / Double(pixels.count)
            return (pixels.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(pixels.count)).squareRoot()
        }
        XCTAssertGreaterThan(try deviation(nil), 100)
        XCTAssertGreaterThan(try deviation(part), 20)
        XCTAssertLessThan(try deviation(whole), 5)
        XCTAssertEqual(try file.detectionArea(of: hdu, plane: 0, corrected: whole, cell: 64).pixels, area.pixels)
        XCTAssertEqual(whole.notes, ["subtracted \(stars.count) objects as fitted by the PSF"])
        let point = CGPoint(x: stars[0].x - 0.5, y: stars[0].y - 0.5)
        XCTAssertEqual(try file.readAperture(hdu, plane: 0, around: point, radius: 5, gain: nil, corrected: whole), try file.readAperture(hdu, plane: 0, around: point, radius: 5, gain: nil))

        // The first ones of the pairs were found between the two stars
        let sky = try XCTUnwrap(area.sky), positions = stars.map { sky.position(x: $0.x, y: $0.y)! }
        for star in positions { XCTAssertLessThan(found.objects.map { SkyCoordinates.separation($0.sky(by: .psf)!, star) }.min()! * 3600, 0.1) }
        guard case .table(_, let columns)? = try found.table(name: "x").hdus.last?.content else { return XCTFail("Not a table") }
        // What is left of a galaxy is no star
        for (top, scale) in [(60.0, 4.0), (400, 2.5)] {
            let side = 150
            var pixels: [Float] = [], seed: UInt64 = 5
            for i in 0..<side * side {
                var noise = 0.0
                for _ in 0..<12 {
                    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    noise += Double(seed >> 33) / Double(1 << 31) - 0.5
                }
                pixels.append(Float(300 + 4 * noise + top * exp(-hypot(Double(i % side) - 75, Double(i / side) - 75) / scale)))
            }
            let sole = DetectionArea(x: 0, y: 0, width: side, height: side, pixels: pixels, cell: 64, sky: nil, gain: 0, saturation: nil), galaxy = try sole.measured(try sole.detect(Detection()), by: psf)
            XCTAssertEqual(galaxy.count, 1)
            XCTAssertEqual(try sole.detectAgain(Detection(), besides: galaxy, by: psf).count, 1)
        }
        for name in ["PASS", "RA_PSF", "DEC_PSF"] { XCTAssert(columns.contains { $0.name == name }) }
    }

    func testSplinePlanes() {
        // They go through the values, and are as smooth functions between them
        let nodes = 21, value = { (x: Double, y: Double) in exp(-(pow(x - 10.2, 2) + pow(y - 9.7, 2)) / 12) }
        let plane = (0..<nodes * nodes).map { value(Double($0 % nodes), Double($0 / nodes)) }, spline = SplinePlanes(plane + plane.map { 2 * $0 }, nodes: nodes)
        let grid = spline.combined([1, 0.5])
        for (x, y) in [(3.0, 4.0), (10, 10), (20, 20), (10.4, 8.3), (12.25, 9.5)] { XCTAssertEqual(spline.value(grid, x, y), 2 * value(x, y), accuracy: x == x.rounded() ? 1e-6 : 2e-3) }
        let (now, slope) = SplinePlanes.weights(0.3), next = SplinePlanes.weights(0.300001).0
        XCTAssertEqual(now.sum(), 1, accuracy: 1e-12)
        for k in 0..<4 { XCTAssertEqual((next[k] - now[k]) / 1e-6, slope[k], accuracy: 1e-5) }
    }

    func testDetection() throws {
        // Stars over a slope with noise, and an overscan that is not to be looked in
        let width = 300, height = 260, stars = [(60.0, 50.0, 4000.0), (200.3, 120.6, 3000), (100.7, 200.2, 2500), (250, 220, 20_000)]
        var state: UInt64 = 1
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        var values = (0..<width * height).map { i in 500 + 0.5 * Double(i % width) + (0..<12).reduce(0) { sum, _ in sum + random() - 0.5 } * 5 }
        for y in 0..<height { for x in 0..<width { for star in stars {
            let r2 = pow(Double(x) - star.0, 2) + pow(Double(y) - star.1, 2)
            if r2 < 400 { values[y * width + x] += star.2 / (2 * .pi * 4) * exp(-r2 / 8) }
        } } }
        for y in 0..<height { for x in 0..<20 { values[y * width + x] = y % 9 == 0 ? 5000 : 10 } }
        values[50 * width + 63] = .nan
        let file = try FITSFile(url: write { self.image($0, [width, height], values, ["DATASEC = '[21:300,1:260]'", "CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "CRVAL1  = 150.0",
            "CRVAL2  = 20.0", "CRPIX1  = 150", "CRPIX2  = 130", "CDELT1  = -0.001", "CDELT2  = 0.001"], &$1) }), hdu = file.hdus[0]
        var detection = Detection(), corrections = Corrections()
        detection.threshold = 5
        (detection.radius, detection.isRadiusInWidths) = (10, false)
        // Squares of equal pixels would all be taken for objects
        corrections.smoothing = .blocks(4)
        for correction in [nil, try file.correction(corrections, of: hdu, plane: 0)] {
            let found = try file.detectionArea(of: hdu, plane: 0, corrected: correction, cell: 64).detect(detection)
            XCTAssertEqual(found.count, 4)
            for (object, star) in zip(found.objects, stars.sorted { $0.2 > $1.2 }) {
                XCTAssertEqual(object.x, star.0 + 1, accuracy: 0.4)
                XCTAssertEqual(object.y, star.1 + 1, accuracy: 0.4)
                // Without the wings, and the undefined pixel
                XCTAssertTrue((0.6...1.05).contains(object.flux / star.2), "\(object.flux / star.2)")
                let isWhole = star.0 != 60
                XCTAssertEqual(object.flags & 32 != 0, !isWhole)
                // The noise is 5, and there is no light outside of the circle
                XCTAssertEqual(object.circle.error, 5 * (.pi * 100).squareRoot(), accuracy: 0.1 * object.circle.error)
                if isWhole {
                    XCTAssertEqual(object.circle.flux, star.2, accuracy: 3.5 * object.circle.error)
                    XCTAssertEqual(object.whole.flux, star.2, accuracy: 0.06 * star.2 + 3.5 * object.whole.error)
                }
            }
            let table = try found.table(name: "objects"), rows = try XCTUnwrap(table.hdus.last)
            guard case .table(let count, let columns) = rows.content else { return XCTFail("Not a table") }
            XCTAssertEqual(count, 4)
            XCTAssertTrue(table.isConverted)
            // Marked by either positions in the same places
            let sky = SkyCoordinates(hdu.header)
            let marks = try [PositionKind.sky, .pixels].map { kind in
                let at = try XCTUnwrap(kind.columns(in: columns))
                return CatalogueMarks(x: try table.readValues(columns[at.x], of: rows), y: try table.readValues(columns[at.y], of: rows), kind: kind, sky: sky, width: width, height: height)
            }
            XCTAssertEqual(marks[0].points.count, 4)
            for (a, b) in zip(marks[0].points, marks[1].points) { XCTAssertLessThan(abs(a.x - b.x) + abs(a.y - b.y), 0.01) }
            XCTAssertEqual(Double(marks[1].points[0].x), 250.5, accuracy: 0.1)
        }
        // By the width, which is of the sigma of 2, and with the noise of the light
        (detection.radius, detection.isRadiusInWidths, detection.gain) = (2, true, 0.5)
        let found = try file.detectionArea(of: hdu, plane: 0, corrected: nil, cell: 64).detect(detection), bright = found.objects[0]
        XCTAssertEqual(found.width, 4.71, accuracy: 0.6)
        XCTAssertEqual(found.radius, 2 * found.width)
        XCTAssertEqual(bright.circle.error, (25 * .pi * pow(found.radius, 2) + bright.circle.flux / 0.5).squareRoot(), accuracy: 0.03 * bright.circle.error)
        XCTAssertEqual(bright.circle.magnitudeError, 1.0857 * bright.circle.error / bright.circle.flux, accuracy: 1e-5)
        func gain(_ cards: [String]) -> Double { Detection.gain(FITSHeader(cards: cards.map { FITSCard($0) }), primary: nil) }
        XCTAssertEqual(gain(["GAIN    = 1.6"]), 1.6)
        XCTAssertEqual(gain(["GAIN    = 100", "EGAIN   = 0.25"]), 0.25)
        XCTAssertEqual(gain(["GAIN    = 100"]), 0)
        XCTAssertEqual(gain(["GAIN    = 1.6", "BUNIT   = 'electron'"]), 1)
        detection.threshold = 1e6
        XCTAssertEqual(try file.detectionArea(of: hdu, plane: 0, corrected: nil, cell: 64).detect(detection).count, 0)
        // Sharp stars, of a couple of pixels, have their light in the ellipses too
        var sharp = [Double](repeating: 0, count: width * height)
        for i in 0..<sharp.count { sharp[i] = 500 + (0..<12).reduce(0) { sum, _ in sum + random() - 0.5 } * 5 }
        for k in 0..<30 {
            let cx = 30 + 45 * Double(k % 6) + random(), cy = 25 + 48 * Double(k / 6) + random()
            for y in (Int(cy) - 6)...(Int(cy) + 6) { for x in (Int(cx) - 6)...(Int(cx) + 6) {
                sharp[y * width + x] += 5000 / (2 * .pi * 0.64) * exp(-(pow(Double(x) - cx, 2) + pow(Double(y) - cy, 2)) / 1.28)
            } }
        }
        let points = try FITSFile(url: write("sharp.fits") { self.image($0, [width, height], sharp, [], &$1) })
        let ratios = try points.detectionArea(of: points.hdus[0], plane: 0, corrected: nil, cell: 64).detect(Detection()).objects.map { $0.whole.flux / 5000 }.sorted()
        XCTAssertEqual(ratios.count, 30)
        XCTAssertEqual(ratios[15], 1, accuracy: 0.05)
        // A bad column, which is exactly upright, does not spoil the rest
        for y in 100..<140 { values[y * width + 150] = 1e9 }
        let bad = try FITSFile(url: write("bad.fits") { self.image($0, [width, height], values, [], &$1) })
        detection.threshold = 5
        let upright = try bad.detectionArea(of: bad.hdus[0], plane: 0, corrected: nil, cell: 64).detect(detection)
        let column = try XCTUnwrap(upright.objects.first)
        XCTAssertEqual(abs(column.theta), 90, accuracy: 0.01)
        XCTAssertTrue(column.whole.flux.isFinite)
        XCTAssertGreaterThan(upright.count, 1)
        let empty = try FITSFile(url: write("empty.fits") { self.image($0, [50, 50], [Double](repeating: 7, count: 2500), [], &$1) })
        XCTAssertThrowsError(try empty.detectionArea(of: empty.hdus[0], plane: 0, corrected: nil, cell: 64).detect(detection))
    }

    func testSavingCorrected() throws {
        let width = 40, height = 30
        let values = (0..<width * height * 3).map { Double($0) }, sky = ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "CRVAL1  = 150.0", "CRVAL2  = 20.0", "CRPIX1  = 20.5",
            "CRPIX2  = 15.0", "CD1_1   = -0.001", "CD1_2   = 0.0001", "CD2_1   = 0.0001", "CD2_2   = 0.001", "CTYPE3  = 'WAVE'", "CRVAL3  = 500.0", "CRPIX3  = 1.0", "CDELT3  = 10.0",
            "DATASEC = '[6:40,3:28]'", "BIASSEC = '[1:5,1:30]'", "LTV1    = 0.0", "DATAMAX = 9.0", "CHECKSUM= 'wrong'", "OBJECT  = 'Something'", "HISTORY before"]
        let url = try write {
            self.image($0, [], [], ["OBSERVER= 'Someone'"], &$1)
            var axes = [width, height, 3], pixels = values.map { UInt16($0) }
            // Compressed, and unsigned integers, which have BZERO
            fits_set_compression_type($0, RICE_1, &$1)
            ffcrim($0, USHORT_IMG, 3, &axes, &$1)
            for card in sky { ffprec($0, card, &$1) }
            ffpprui($0, 1, 1, Int64(pixels.count), &pixels, &$1)
        }
        let file = try FITSFile(url: url), hdu = file.hdus[1]
        var chosen = Corrections()
        chosen.crop = .dataSection
        let correction = try XCTUnwrap(file.correction(chosen, of: hdu, plane: 1)), saved = directory.appendingPathComponent("saved.fits")
        try file.save(hdu, plane: 1, corrected: correction, to: saved)
        let new = try FITSFile(url: saved), image = try XCTUnwrap(new.hdus.last)
        XCTAssertEqual(new.hdus.count, 2)
        XCTAssertNil(new.problem)
        guard case .image(let axes, let bitpix) = image.content else { return XCTFail("Not an image") }
        XCTAssertEqual(axes, [35, 26, 1])
        XCTAssertEqual(bitpix, -32)
        XCTAssertEqual(new.hdus[0].header.string("OBSERVER"), "Someone")
        XCTAssertEqual(image.header.string("OBJECT"), "Something")
        for key in ["ZIMAGE", "ZCMPTYPE", "TFORM1", "BZERO", "BSCALE", "CHECKSUM", "DATAMAX", "BIASSEC"] { XCTAssertNil(image.header.string(key), key) }
        XCTAssertEqual(image.header.string("DATASEC"), "[1:35,1:26]")
        XCTAssertEqual([image.header.double("CRPIX1"), image.header.double("CRPIX2"), image.header.double("CRPIX3"), image.header.double("LTV1")], [15.5, 13, 0, -5])
        XCTAssertTrue(image.header.cards.contains { $0.raw.contains("cropped to [6:40,3:28]") })
        XCTAssertTrue(image.header.cards.contains { $0.raw.hasPrefix("HISTORY before") })
        let pixels = try new.readPlane(image, maxSize: 100).pixels
        XCTAssertEqual(pixels, (2..<28).flatMap { y in (5..<40).map { Float(width * height + y * width + $0) } })
        // The same place on the sky
        let old = try XCTUnwrap(SkyCoordinates(hdu.header)), its = try XCTUnwrap(SkyCoordinates(image.header))
        let a = try XCTUnwrap(old.position(x: 30, y: 20)), b = try XCTUnwrap(its.position(x: 25, y: 18))
        XCTAssertEqual(a.longitude, b.longitude, accuracy: 1e-10)
        XCTAssertEqual(a.latitude, b.latitude, accuracy: 1e-10)

        // Other corrections, with a long header of the first HDU, and nothing cropped
        let single = try write("single.fits") { self.image($0, [width, height], Array(values.prefix(width * height)), ["CRPIX1  = 20.5"], &$1) }
        let plain = try FITSFile(url: single)
        chosen = Corrections()
        chosen.smoothing = .blocks(2)
        let averaged = try XCTUnwrap(plain.correction(chosen, of: plain.hdus[0], plane: 0))
        try plain.save(plain.hdus[0], plane: 0, corrected: averaged, to: saved)
        let second = try FITSFile(url: saved)
        XCTAssertEqual(second.hdus.count, 1)
        XCTAssertEqual(second.hdus[0].header.double("CRPIX1"), 20.5)
        XCTAssertEqual(try second.readPixel(second.hdus[0], plane: 0, x: 1, y: 1), 20.5)
        XCTAssertThrowsError(try plain.save(plain.hdus[0], plane: 0, corrected: averaged, to: single))
    }

    func testSmoothing() throws {
        let width = 90, height = 70
        var values = (0..<width * height).map { 100 + Double($0 * 7919 % 101) }
        values[30 * width + 40] = .nan
        let file = try FITSFile(url: write { self.image($0, [width, height], values, [], &$1) }), hdu = file.hdus[0]
        /// The straightforward way.
        func expected(_ x: Int, _ y: Int, _ kept: Range<Int>, _ weight: (Int, Int) -> Double) -> Double {
            var sum = 0.0, total = 0.0
            for j in 0..<height { for i in kept where values[j * width + i].isFinite { let w = weight(i, j); sum += w * values[j * width + i]; total += w } }
            return sum / total
        }
        var chosen = Corrections()
        chosen.crop = .margins
        chosen.margins.left = 5
        for smoothing in [Smoothing.gaussian(1.5), .blocks(4)] {
            chosen.smoothing = smoothing
            let correction = try XCTUnwrap(file.correction(chosen, of: hdu, plane: 0))
            let plane = try file.readPlane(hdu, maxSize: 1000, corrected: correction).pixels
            for (x, y) in [(5, 0), (6, 3), (41, 31), (44, 28), (60, 50), (89, 69)] {
                let right = expected(x, y, 5..<width) { i, j in
                    if case .gaussian(let sigma) = smoothing {
                        abs(i - x) > 5 || abs(j - y) > 5 ? 0 : exp(-Double((i - x) * (i - x) + (j - y) * (j - y)) / (2 * sigma * sigma))
                    } else { (i - 5) / 4 == (x - 5) / 4 && j / 4 == y / 4 ? 1 : 0 }
                }
                XCTAssertEqual(Double(plane[y * width + x]), right, accuracy: 1e-3, "\(smoothing) at \(x), \(y)")
                XCTAssertEqual(try XCTUnwrap(file.readPixel(hdu, plane: 0, x: x, y: y, corrected: correction)), right, accuracy: 1e-9)
            }
            XCTAssertTrue(plane[4].isNaN)
            XCTAssertNil(try file.readPixel(hdu, plane: 0, x: 4, y: 0, corrected: correction))
            // An undefined pixel stays so, unless its block has others
            XCTAssertEqual(plane[30 * width + 40].isNaN, smoothing == .gaussian(1.5))
            // No seams, wherever the pieces read begin
            let tile = try file.readTile(hdu, plane: 0, x: 39, y: 29, width: 20, height: 13, binning: 1, corrected: correction)
            for i in 0..<tile.count where !tile[i].isNaN { XCTAssertEqual(tile[i], plane[(29 + i / 20) * width + 39 + i % 20], accuracy: 1e-3) }
            var statistics: ImageStatistics?
            while let next = file.addStatistics(of: hdu, plane: 0, to: statistics, pixels: 700, corrected: correction) { statistics = next }
            statistics?.finish(corrected: correction)
            let known = plane.filter(\.isFinite)
            XCTAssertEqual(statistics?.count, known.count)
            XCTAssertEqual(statistics?.undefined, smoothing == .gaussian(1.5) ? 1 : 0)
            XCTAssertEqual(statistics?.maximum?.value ?? 0, Double(known.max()!), accuracy: 1e-3)
            // Only some of the rows
            let quick = try file.readPlane(hdu, maxSize: 10, pixelBudget: 1, corrected: correction).pixels
            XCTAssertTrue(quick.allSatisfy { (120...180).contains($0) })
        }
    }

    func testPartOfImage() throws {
        // Two planes, of 0...63 and 64...127
        let url = try write { self.image($0, [8, 8, 2], (0..<128).map(Double.init), [], &$1) }
        let file = try FITSFile(url: url), hdu = file.hdus[0]
        let overview = try file.readPlane(hdu, maxSize: 4, plane: 1)
        // In full resolution, as it is small enough
        let part = file.readPart(hdu, x: 5..<8, y: 1..<3, of: overview, maxSize: 4)
        XCTAssertEqual(part.pixels, [77, 78, 79, 85, 86, 87])
        // From the overview, with all the pixels of it that are touched
        let half = file.readPart(hdu, x: 3..<8, y: 5..<8, of: overview, maxSize: 4)
        XCTAssertEqual([half.width, half.height, half.binning], [3, 2, 2])
        XCTAssertEqual(half.pixels, [102.5, 104.5, 106.5, 118.5, 120.5, 122.5])
        XCTAssertEqual(file.readPart(hdu, x: 0..<8, y: 0..<8, of: overview, maxSize: 4).pixels, overview.pixels)
    }

    func testDataSection() throws {
        func section(_ text: String, axes: [Int] = [100, 50], fromX x: Int = 0, y: Int = 0, width: Int? = nil, height: Int? = nil, binning: Int = 1) throws -> [Range<Int>]? {
            let url = try write(UUID().uuidString) { self.image($0, [2, 2], [1, 2, 3, 4], ["DATASEC = '\(text)'"], &$1) }
            let section = DataSection(try FITSFile(url: url).hdus[0].header, axes: axes)
            return section?.averaged(fromX: x, y: y, width: width ?? (axes[0] + binning - 1) / binning, height: height ?? (axes[1] + binning - 1) / binning, binning: binning)
                .map { [$0.x, $0.y] }
        }
        XCTAssertEqual(try section("[11:90,1:50]"), [10..<90, 0..<50])
        XCTAssertEqual(try section(" [ 90:11, 5 : 40 ]"), [10..<90, 4..<40])
        XCTAssertEqual(try section("[11:90,1:50,1:7]", axes: [100, 50, 7]), [10..<90, 0..<50])
        // Only the averaged pixels that are all inside, and the last ones that are of fewer
        XCTAssertEqual(try section("[11:90,1:50]", binning: 3), [4..<30, 0..<17])
        XCTAssertNil(try section("[50:51,1:50]", binning: 10))
        // Of parts of the image: over an edge, all inside, and all outside
        XCTAssertEqual(try section("[11:90,1:50]", fromX: 5, y: 10, width: 10, height: 10, binning: 2), [3..<10, 0..<10])
        XCTAssertEqual(try section("[11:90,1:50]", fromX: 81, y: 41, width: 7, height: 3, binning: 3), [0..<3, 0..<3])
        XCTAssertEqual(try section("[11:90,1:50]", fromX: 20, y: 0, width: 30, height: 30), [0..<30, 0..<30])
        XCTAssertNil(try section("[11:90,1:50]", fromX: 92, y: 0, width: 8, height: 8))
        XCTAssertNil(try section("[11:90,1:50]", fromX: 0, y: 0, width: 8, height: 8))
        for wrong in ["[11:101,1:50]", "[0:90,1:50]", "[11:90]", "[*,1:40]", "11:90,1:50", "[11:90,1:50", "[a:b,c:d]", "[]", ""] {
            XCTAssertNil(try section(wrong), wrong)
        }

        // Edges much darker than the rest
        let pixels = (0..<5000).map { $0 % 100 < 10 || $0 >= 4500 ? Double($0 % 3) : 1000 + Double($0 % 7) }
        let url = try write { self.image($0, [100, 50], pixels, ["DATASEC = '[11:100,1:45]'"], &$1) }
        let file = try FITSFile(url: url), hdu = file.hdus[0], plane = try file.readPlane(hdu, maxSize: 100), coarse = try file.readPlane(hdu, maxSize: 30)
        XCTAssertEqual(plane.pixels.count, 5000)
        // The whole, then a part read again, and one taken from the overview
        for part in [plane, coarse, file.readPart(hdu, x: 3..<40, y: 20..<50, of: coarse, maxSize: 40), file.readPart(hdu, x: 3..<40, y: 20..<50, of: plane, maxSize: 100)] {
            for interval in DisplayInterval.allCases {
                let limits = part.limits(interval)
                XCTAssertGreaterThanOrEqual(limits.low, 1000)
                XCTAssertLessThanOrEqual(limits.high, 1006)
            }
        }
        // Nothing of the section in sight, so of all that is
        XCTAssertLessThan(file.readPart(hdu, x: 0..<8, y: 0..<8, of: plane, maxSize: 100).limits(.minmax).high, 3)
        XCTAssertLessThan(file.readPart(hdu, x: 0..<8, y: 0..<8, of: coarse, maxSize: 100).limits(.minmax).high, 3)
        // Undefined there, so of all the rest
        let empty = try write("b.fits") { self.image($0, [100, 50], pixels.map { $0 > 900 ? .nan : $0 }, ["DATASEC = '[11:100,1:45]'"], &$1) }
        let other = try FITSFile(url: empty), limits = try other.readPlane(other.hdus[0], maxSize: 100).limits(.minmax)
        XCTAssertEqual([limits.low, limits.high], [0, 2])
    }

    func testTilesOfCompressedImage() throws {
        let values = (0..<10_000).map { Double($0 % 977) }
        let url = try write {
            fits_set_compression_type($0, RICE_1, &$1)
            var axes = [100, 100], pixels = values
            ffcrim($0, LONG_IMG, 2, &axes, &$1)
            ffpprd($0, 1, 1, 10_000, &pixels, &$1)
        }
        let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.last)
        let tile = try file.readTile(hdu, plane: 0, x: 40, y: 50, width: 60, height: 50, binning: 1)
        XCTAssertEqual(tile[0], Float(values[5040]))
        XCTAssertEqual(tile[60 * 49 + 59], Float(values[9999]))
    }

    func testTruncatedFile() throws {
        let whole = try write { self.image($0, [100, 100], (0..<10_000).map(Double.init), [], &$1) }
        let url = directory.appendingPathComponent("truncated.fits")
        try Data(contentsOf: whole).prefix(20_000).write(to: url)
        let file = try FITSFile(url: url)
        XCTAssertEqual(file.hdus.count, 1)
    }

    func testSkyPositions() throws {
        func sky(_ code: String, _ cards: [String] = []) throws -> SkyCoordinates {
            let url = try write(UUID().uuidString) {
                self.image($0, [4, 4], (0..<16).map(Double.init), ["CTYPE1  = 'RA---\(code)'", "CTYPE2  = 'DEC--\(code)'", "CRVAL1  = 10.0", "CRVAL2  = 0.0", "CRPIX1  = 1.0", "CRPIX2  = 2.0", "CDELT1  = -1.0", "CDELT2  = 1.0"] + cards, &$1)
            }
            return try XCTUnwrap(SkyCoordinates(try FITSFile(url: url).hdus[0].header))
        }
        // Thirty degrees away along the equator and the meridian, by the definitions of the projections
        let degree = Double.pi / 180
        for (code, radius) in [("TAN", tan(30 * degree)), ("SIN", sin(30 * degree)), ("ARC", 30 * degree),
                               ("STG", 2 * tan(15 * degree)), ("ZEA", 2 * sin(15 * degree))] {
            let sky = try sky(code), r = radius / degree
            let east = try XCTUnwrap(sky.position(x: 1 - r, y: 2)), north = try XCTUnwrap(sky.position(x: 1, y: 2 + r))
            XCTAssertEqual(east.longitude, 40, accuracy: 1e-9, code)
            XCTAssertEqual(east.latitude, 0, accuracy: 1e-9, code)
            XCTAssertEqual(north.longitude, 10, accuracy: 1e-9, code)
            XCTAssertEqual(north.latitude, 30, accuracy: 1e-9, code)
        }
        XCTAssertNil(try sky("SIN").position(x: 100, y: 2))
        XCTAssertEqual(try sky("TAN").text(x: 1, y: 2), "00:40:00.00 +00:00:00.0")

        // Distortions: with SIP added to the pixels, with TPV replacing the positions
        let sip = try sky("TAN-SIP", ["A_ORDER = 2", "B_ORDER = 2", "A_2_0   = 0.5"])
        XCTAssertEqual(try XCTUnwrap(sip.position(x: 3, y: 2)).longitude, 10 - atan(4 * degree) / degree, accuracy: 1e-9)
        let tpv = try sky("TPV", ["PV1_1   = 2.0"])
        XCTAssertEqual(try XCTUnwrap(tpv.position(x: 3, y: 2)).longitude, 10 - atan(4 * degree) / degree, accuracy: 1e-9)
    }

    func testSexagesimal() {
        XCTAssertEqual(SkyCoordinates.sexagesimal(1.99999999, digits: 1, sign: true), "+02:00:00.0")
        XCTAssertEqual(SkyCoordinates.sexagesimal(-0.5, digits: 1, sign: true), "-00:30:00.0")
        XCTAssertEqual(SkyCoordinates.sexagesimal(23.999999999, digits: 2, wrap: 24), "00:00:00.00")
    }

    // MARK: Periods

    /// Points at uneven times, with gaps, of a sinusoid with a second harmonic.
    private func variable(_ count: Int, period: Double, span: Double) -> (t: [Double], y: [Double], error: [Double]) {
        var state: UInt64 = 12345
        func random() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        // By nights of a third of a day
        let t = (0..<count).map { _ in 2_460_000 + (random() * span).rounded(.down) + random() * 0.33 }
        let error = t.map { _ in 0.02 + 0.03 * random() }
        let y = zip(t, error).map { t, e -> Double in
            let phase = 2 * Double.pi * (t - 2_460_000) / period
            return 15 + 0.3 * sin(phase) + 0.1 * cos(2 * phase) + e * (random() + random() + random() - 1.5) * 2
        }
        return (t, y, error)
    }

    func testPeriodogram() throws {
        let (t, y, error) = variable(300, period: 0.567, span: 60)
        for harmonics in 1...4 {
            let found = try XCTUnwrap(Periodogram(times: t, values: y, errors: error, periods: 0.1...20, harmonics: harmonics))
            XCTAssertFalse(found.isCoarse)
            XCTAssertEqual(found.peaks[0].period, 0.567, accuracy: 0.0005)
            XCTAssertEqual(found.peaks[0].falseAlarm == nil, harmonics > 1)
            // The same as by least squares, with a constant
            let start = t.min()!, w = error.map { 1 / ($0 * $0) }
            for i in stride(from: 0, to: found.power.count, by: 97) {
                let angle = t.map { 2 * Double.pi * found.frequency(i) * ($0 - start) }
                let columns = [t.map { _ in 1.0 }] + (1...harmonics).flatMap { k in [angle.map { cos(Double(k) * $0) }, angle.map { sin(Double(k) * $0) }] }
                XCTAssertEqual(found.power[i], explained(y, by: columns, weights: w), accuracy: 1e-5)
            }
        }
        // Without errors, and with a few points that have none
        XCTAssertEqual(try XCTUnwrap(Periodogram(times: t, values: y, errors: nil, periods: 0.1...20)).peaks[0].period, 0.567, accuracy: 0.0005)
        var bad = error, wrong = y
        for i in 0..<20 { (bad[i], wrong[i]) = (.nan, 1000) }
        XCTAssertEqual(try XCTUnwrap(Periodogram(times: t, values: wrong, errors: bad, periods: 0.1...20)).peaks[0].period, 0.567, accuracy: 0.0005)

        XCTAssertNil(Periodogram(times: [1, 2, 3], values: [1, 2, 1], errors: nil, periods: 1...2))
        XCTAssertNil(Periodogram(times: t, values: t.map { _ in 5 }, errors: nil, periods: 1...2))
        // Equal steps cannot tell a sine at half their frequency
        let even = (0..<200).map(Double.init), wave = try XCTUnwrap(Periodogram(times: even, values: even.map { sin($0 / 3) }, errors: nil, periods: 2...199, harmonics: 3))
        XCTAssertTrue(wave.power.allSatisfy { $0 >= 0 && $0 <= 1 })
        // Between the steps of the grid
        XCTAssertEqual(wave.peaks[0].power, 1, accuracy: 0.02)
        XCTAssertEqual(wave.peaks[0].period, 6 * Double.pi, accuracy: 0.05)
        // By astropy, with the method of Baluev
        XCTAssertEqual(Periodogram.falseAlarm(0.02, points: 900, highest: 10, deviation: 514.430786714265), 0.9983520815364783, accuracy: 1e-9)
        XCTAssertEqual(Periodogram.falseAlarm(0.05, points: 900, highest: 10, deviation: 514.430786714265), 9.048930548986359e-06, accuracy: 1e-12)
    }

    /// The part of the variance that the columns explain, the first of them being the constant.
    private func explained(_ y: [Double], by columns: [[Double]], weights: [Double]) -> Double {
        func dot(_ a: [Double], _ b: [Double]) -> Double { zip(zip(a, b), weights).reduce(0) { $0 + $1.0.0 * $1.0.1 * $1.1 } }
        var basis: [[Double]] = [], rest = y, whole = 0.0
        for column in columns {
            var new = column
            // Twice, for them to be orthogonal
            for _ in 0..<2 { for one in basis { let k = dot(new, one); new = zip(new, one).map { $0 - k * $1 } } }
            let length = dot(new, new).squareRoot()
            new = new.map { $0 / length }
            let k = dot(rest, new)
            rest = zip(rest, new).map { $0 - k * $1 }
            if basis.isEmpty { whole = dot(rest, rest) }
            basis.append(new)
        }
        return 1 - dot(rest, rest) / whole
    }

    func testPeriodFit() throws {
        let (t, y, error) = variable(300, period: 0.567, span: 60)
        for harmonics in 1...4 {
            // Twice and three times the period have the same waves among their harmonics
            let best = try XCTUnwrap(Periodogram(times: t, values: y, errors: error, periods: 0.1...20, harmonics: harmonics)).peaks[0], its = try XCTUnwrap(best.error)
            XCTAssertLessThan(abs(best.period - 0.567), 4 * its)
            XCTAssertLessThan(its, 1e-4)
            XCTAssertFalse(best.isAmbiguous)
            XCTAssertGreaterThan(best.explained, 0.95)
        }
        // Of a sinusoid at equal steps, by its formula: sigma of the frequency is sqrt(6 / N) s / (pi T A)
        let even = (0..<2000).map { Double($0) * 0.01 }, noise = variable(2000, period: 1e9, span: 1).y.map { $0 - 15.1 }, sigma = 0.035
        let wave = zip(even, noise).map { sin(2 * Double.pi * $0 / 1.7) * 0.1 + $1 }
        let found = try XCTUnwrap(Periodogram(times: even, values: wave, errors: nil, periods: 0.1...20, harmonics: 3)).peaks[0]
        XCTAssertEqual(found.period, 1.7, accuracy: 0.01)
        let expected = (6.0 / 2000).squareRoot() * sigma / (Double.pi * 20 * 0.1) * 1.7 * 1.7
        XCTAssertEqual(try XCTUnwrap(found.error) / expected, 1, accuracy: 0.35)
        // Two waves in a cycle: the same, and of different depths
        func waves(_ t: Double, _ difference: Double) -> Double {
            let phase = 2 * Double.pi * t / 0.7
            return 0.3 * cos(2 * phase) + difference * cos(phase)
        }
        for (difference, period) in [(0.0, 0.35), (0.06, 0.7)] {
            let binary = t.indices.map { waves(t[$0], difference) + noise[$0] }
            XCTAssertEqual(try XCTUnwrap(Periodogram(times: t, values: binary, errors: error, periods: 0.1...20)).peaks[0].period, period, accuracy: 0.001)
        }
        // Not longer than what was asked for
        XCTAssertLessThan(try XCTUnwrap(Periodogram(times: t, values: t.map { waves($0, 0.1) }, errors: error, periods: 0.1...0.5)).peaks[0].period, 0.5)
    }

    /// Three bands with levels and shapes of their own, none of them enough by itself.
    private func bands() -> LightCurve {
        let (t, _, error) = variable(60, period: 0.567, span: 60), noise = variable(60, period: 1e9, span: 60).y.map { $0 - 15.1 }
        let shapes: [(name: String, level: Double, height: Double, second: Double)] = [("g", 16, 0.25, 0.1), ("r", 15.2, 0.18, -0.05), ("i", 14.9, 0.12, 0)]
        return LightCurve(bands: shapes.enumerated().map { n, shape in
            let rows = t.indices.filter { $0 % 3 == n }
            return .init(name: shape.name, times: rows.map { t[$0] }, values: rows.map { i in
                let phase = 2 * Double.pi * (t[i] - 2_460_000) / 0.567
                return shape.level + shape.height * sin(phase) + shape.second * cos(2 * phase) + noise[i]
            }, errors: rows.map { error[$0] })
        }, timeUnit: "d", areMagnitudes: true)
    }

    func testPeriodOfBands() throws {
        let curve = bands(), best = try XCTUnwrap(Periodogram(curve, periods: 0.1...20)).peaks[0]
        XCTAssertLessThan(abs(best.period - 0.567), 5 * (try XCTUnwrap(best.error)))
        XCTAssertGreaterThan(best.explained, 0.9)
        // With their levels taken for changes there is no such peak
        let mixed = try XCTUnwrap(Periodogram(times: curve.times, values: curve.bands.flatMap(\.values), errors: curve.bands.flatMap { $0.errors! }, periods: 0.1...20)).peaks[0]
        XCTAssertLessThan(mixed.power, 0.5)
        // The levels do not matter, nor the scale of fluxes, nor where the errors are missing
        func changed(_ areMagnitudes: Bool, _ change: (Int, Double) -> Double, errors: Bool = true) -> LightCurve {
            LightCurve(bands: curve.bands.enumerated().map { n, band in
                .init(name: band.name, times: band.times, values: band.values.map { change(n, $0) }, errors: errors || n > 0 ? band.errors : nil)
            }, timeUnit: "d", areMagnitudes: areMagnitudes)
        }
        XCTAssertEqual(try XCTUnwrap(Periodogram(changed(true, { Double($0) * 100 + $1 }), periods: 0.1...20)).peaks[0].period, best.period, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(Periodogram(changed(true, { $1 }, errors: false), periods: 0.1...20)).peaks[0].period, 0.567, accuracy: 0.001)
        let fluxes = LightCurve(bands: curve.bands.enumerated().map { n, band in
            .init(name: band.name, times: band.times, values: band.values.map { pow(10, 0.4 * (25 - $0)) * pow(100, Double(n)) }, errors: nil)
        }, timeUnit: "d", areMagnitudes: false)
        XCTAssertEqual(try XCTUnwrap(Periodogram(fluxes, periods: 0.1...20)).peaks[0].period, 0.567, accuracy: 0.001)
        // A band of a few points more changes nothing much, and all of them may be such
        let more = LightCurve(bands: curve.bands + [.init(name: "z", times: [2_460_001, 2_460_002.1, 2_460_005.3], values: [14, 14.1, 13.9], errors: [0.02, 0.02, 0.02]), .init(name: "y", times: [2_460_003], values: [9], errors: [0.01])], timeUnit: "d", areMagnitudes: true)
        XCTAssertEqual(try XCTUnwrap(Periodogram(more, periods: 0.1...20)).peaks[0].period, 0.567, accuracy: 0.001)
        let short = LightCurve(bands: curve.bands.map { .init(name: $0.name, times: Array($0.times.prefix(6)), values: Array($0.values.prefix(6)), errors: nil) }, timeUnit: "d", areMagnitudes: true)
        XCTAssertNotNil(Periodogram(short, periods: 0.3...20))
        XCTAssertNil(Periodogram(LightCurve(bands: curve.bands.map { .init(name: $0.name, times: $0.times, values: $0.times.map { _ in 0.1 }, errors: nil) }, timeUnit: "d", areMagnitudes: false), periods: 0.1...20))
        XCTAssertNil(Periodogram(LightCurve(bands: [], timeUnit: nil, areMagnitudes: false), periods: 0.1...20))
        XCTAssertEqual(curve.fingerprint, bands().fingerprint)
        XCTAssertNotEqual(curve.fingerprint, more.fingerprint)
    }

    func testRowBands() throws {
        let names = ["zr", "zg", "", "zr", "zi", "zg"], bands = try XCTUnwrap(RowBands(names))
        XCTAssertEqual(bands.names, ["zg", "zr", "zi", ""])
        XCTAssertNil(RowBands((0..<20).map { "\($0)" }))
        let x = [1.0, 2, 3, 4, 5, 6], y = x.map { $0 * 10 }
        let many = Array(repeating: 1.0, count: RowPlot.mostApart + 1), crowded = RowPlot(x: many, y: many, error: nil, bands: RowBands(many.indices.lazy.map { "\($0 % 2)" }), order: nil, xLabel: "", yLabel: "", time: (unit: nil, areMagnitudes: false))
        XCTAssertEqual([crowded.plot.series.count, crowded.bands.count, crowded.curve?.bands.count], [1, 0, 2])
        let new = RowPlot(x: x, y: y, error: y, bands: bands, order: [5, 3, 1, 0], xLabel: "", yLabel: "", time: (unit: "d", areMagnitudes: true))
        XCTAssertEqual(new.bands, ["zg", "zr"])
        XCTAssertEqual(new.plot.series.map(\.x), [[6, 2], [4, 1]])
        XCTAssertEqual([new.row(series: 0, index: 1), new.row(series: 1, index: 0), new.row(series: 1, index: 5)], [2, 1, nil])
        XCTAssertEqual(try XCTUnwrap(new.curve).bands.map(\.errors), [[60, 20], [40, 10]])
        // All of one band, or without them
        let others = RowPlot.others(x: x, y: y, than: [5, 3, 1, 0])
        XCTAssertEqual(others.x, x.indices.filter { ![5, 3, 1, 0].contains($0) }.map { x[$0] })
        XCTAssertEqual(others.x.count, others.y.count)
        XCTAssertEqual(RowPlot(x: x, y: y, error: nil, bands: bands, order: [1, 5], xLabel: "", yLabel: "", time: nil).bands, [])
        XCTAssertEqual(RowPlot(x: x, y: y, error: nil, bands: nil, order: [3], xLabel: "", yLabel: "", time: nil).row(series: 0, index: 0), 0)
    }

    func testTrends() throws {
        // A slow wave under a fast one, seen all the time but for a gap
        let t = (0..<1500).map { Double($0) * 0.02 + ($0 < 700 ? 0 : 5) }
        func slow(_ t: Double) -> Double { 0.1 * sin(2 * .pi * t / 12) }
        func fast(_ t: Double) -> Double { 0.02 * sin(2 * .pi * t / 0.31) }
        func most(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { abs($0 - $1) }.max()! }
        var magnitudes = t.map { 14 + slow($0) + fast($0) }
        // Far points are not followed
        for i in stride(from: 50, to: 1500, by: 100) { magnitudes[i] += 2 }
        let trend = try XCTUnwrap(Trend(times: t, values: magnitudes, window: 2, day: 1, areMagnitudes: true))
        XCTAssertLessThan(most(trend.values, t.map { 14 + slow($0) }), 0.01)
        XCTAssertEqual(trend.line.y.filter(\.isNaN).count, 1)
        let left = trend.removed(from: magnitudes, errors: nil, at: t).values, level = Periodogram.median(trend.values)
        XCTAssertEqual(left[50] - level, 2 + fast(t[50]), accuracy: 0.01)
        // In any order, with values missing, and the same in seconds or in unknown units
        let mixed = Array(t.indices.reversed()), missing = try XCTUnwrap(Trend(times: mixed.map { t[$0] } + [3, .nan], values: mixed.map { magnitudes[$0] } + [.nan, 1], window: 2, day: 1, areMagnitudes: true))
        XCTAssertLessThan(most(missing.values, trend.values), 1e-9)
        for (unit, day) in [(86400.0, 86400.0), (1, nil)] as [(Double, Double?)] {
            XCTAssertLessThan(most(try XCTUnwrap(Trend(times: t.map { $0 * unit }, values: magnitudes, window: 2 * unit, day: day, areMagnitudes: true)).values, trend.values), 1e-6)
        }
        // Fluxes are divided, with their errors, and those about zero are not
        let light = LightCurve(bands: [.init(name: "", times: t, values: t.map { 500 * (1 + slow($0)) * (1 + fast($0)) }, errors: t.map { _ in 5 }),
                                       .init(name: "difference", times: t, values: t.map { slow($0) + fast($0) }, errors: nil)], timeUnit: "d", areMagnitudes: false)
        let flat = light.withoutTrends(window: 2), its = flat.curve.bands[0].values, middle = Periodogram.median(its)
        XCTAssertNotEqual(flat.curve.fingerprint, light.fingerprint)
        XCTAssertLessThan(most(its.map { $0 / middle - 1 }, t.map(fast)), 0.01)
        XCTAssertEqual(try XCTUnwrap(flat.curve.bands[0].errors)[0], 5 / (1 + slow(0)), accuracy: 0.15)
        XCTAssertLessThan(most(flat.curve.bands[1].values.map { $0 - Periodogram.median(flat.curve.bands[1].values) }, t.map(fast)), 0.01)
        // A few points of a night tell nothing but the level, and still fewer not even that
        let night = (0..<30).map { 0.3 + Double($0) * 0.01 }
        XCTAssertEqual(Set(try XCTUnwrap(Trend(times: night, values: night, window: 1, day: 1, areMagnitudes: true)).values).count, 1)
        XCTAssertNil(Trend(times: Array(night[..<5]), values: Array(night[..<5]), window: 1, day: 1, areMagnitudes: true))
        XCTAssertNil(Trend(times: night, values: night, window: 0, day: 1, areMagnitudes: true))
        XCTAssertNotNil(Trend(times: night.map { _ in 1 }, values: night, window: 1, day: 1, areMagnitudes: true))
        // Points with flags have the trend of the others, and each band its own
        var plot = Plot.points(x: t, y: magnitudes, xLabel: "", yLabel: "")
        plot.isLightCurve = true
        var flagged = Plot.Series(x: [t[10]], y: [15 + slow(t[10])], error: nil)
        flagged.isFlagged = true
        plot.series.append(flagged)
        var next = 0
        let ofSeries = plot.trends([trend], from: &next)
        XCTAssertEqual(next, 1)
        XCTAssertEqual(plot.without(ofSeries).series[1].y[0], 1 + level, accuracy: 0.01)
        XCTAssertEqual(plot.without(ofSeries).series[0].y, left)
        // Two files at the level of one of them, by the band that both have
        func file(_ levels: [(String, Double)], magnitudes: Bool) -> (Plot, [Trend?]) {
            var plot = Plot.points(x: [], y: [], xLabel: "", yLabel: "")
            plot.series = levels.map { band, level in
                var series = Plot.Series(x: t, y: t.map { magnitudes ? level + slow($0) : level * (1 + slow($0)) }, error: nil)
                series.band = band
                return series
            }
            return (plot, plot.series.map { Trend(times: $0.x, values: $0.y, window: 2, day: 1, areMagnitudes: magnitudes) })
        }
        for magnitudes in [true, false] {
            let (first, its) = file([("g", 15), ("r", 14)], magnitudes: magnitudes), (second, others) = file([("r", 12)], magnitudes: magnitudes)
            let change = try XCTUnwrap(second.leveling(others, to: first, its))
            XCTAssertEqual(change.scale, magnitudes ? 1 : 14.0 / 12, accuracy: 1e-6)
            XCTAssertEqual(change.shift, magnitudes ? 2 : 0, accuracy: 1e-6)
            let left = second.without(others).series[0].y.map { $0 * change.scale + change.shift }
            XCTAssertLessThan(most(left, first.without(its).series[1].y), 1e-6)
            XCTAssertNil(second.leveling([nil], to: first, its))
            XCTAssertNil(second.leveling(others, to: file([("r", 14)], magnitudes: !magnitudes).0, file([("r", 14)], magnitudes: !magnitudes).1))
        }
        // Bands plotted all together
        let bands = RowBands(t.indices.map { $0 % 2 == 0 ? "g" : "r" }), rows = RowPlot(x: t, y: magnitudes, error: nil, bands: bands, order: nil, xLabel: "", yLabel: "", time: ("d", true))
        let apart = try XCTUnwrap(rows.curve).withoutTrends(window: 2)
        XCTAssertEqual(rows.without(apart.trends).series.map(\.y), apart.curve.bands.map(\.values))
    }

    func testDipsAtMultiples() throws {
        // With few dips a period many times too long may stand out more
        var state: UInt64 = 7
        func noise() -> Double {
            (0..<12).reduce(-6.0) { sum, _ in
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return sum + Double(state >> 11) / Double(1 << 53)
            }
        }
        let times = (0..<936).map { Double($0) / 24 }.filter { !(12..<14).contains($0) && !(25.5..<27).contains($0) }
        // It was found 13 times as long. Its dips have few points each, and so different depths, which are not to be taken for those of two stars
        let period = 2.1526, values = times.map { time -> Double in
            let phase = time / period - 0.3
            return 1 - (abs(phase - phase.rounded()) * period < 0.06 ? 0.3 : 0) + 0.002 * noise()
        }
        let curve = LightCurve(bands: [.init(name: "", times: times, values: values, errors: times.map { _ in 0.002 })], timeUnit: "d", areMagnitudes: false)
        XCTAssertEqual(try XCTUnwrap(BoxSearch(curve, periods: 2...30)).peaks[0].period, period, accuracy: 0.003)
    }

    func testVisits() throws {
        func run(_ from: Double, _ length: Double, _ step: Double) -> [Double] { stride(from: 0, to: length, by: step).map { from + $0 } }
        // Nights and visits of a day or two are one each, however many points there are
        let nights = (0..<60).flatMap { run(Double($0), 0.125, 0.005) }, visits = (0..<20).flatMap { run(Double($0) * 180, 1.5, 0.066) }
        XCTAssertEqual(Trend.visits(nights, window: 1, day: 1), 60)
        XCTAssertEqual(Trend.visits(visits, window: 1, day: 1), 20)
        XCTAssertEqual(Trend.visits(nights.map { $0 * 86400 }, window: 86400, day: 86400), 60)
        XCTAssertEqual(Trend.visits(nights, window: 1, day: nil), 60)
        // Those that go on for longer are many, also when it is by the window
        XCTAssertEqual(Trend.visits(run(0, 12.01, 0.02), window: 1, day: 1), 121)
        XCTAssertEqual(Trend.visits(run(0, 4, 0.02), window: 1, day: 1), 1)
        XCTAssertEqual(Trend.visits(run(0, 2.001, 0.003), window: 0.2, day: 1), 100)
        XCTAssertEqual(Trend.visits([5], window: 1, day: 1), 1)
        // For a period close to a day not to be of the trend
        let curve = LightCurve(bands: [.init(name: "", times: nights, values: nights.map { 14 + 0.1 * sin(2 * .pi * $0 / 0.9) + 0.01 * sin(1e4 * $0 * $0) }, errors: nil)], timeUnit: "d", areMagnitudes: true)
        XCTAssertEqual(try XCTUnwrap(Periodogram(curve.withoutTrends(window: 1).curve, periods: 0.3...3, trendWindow: 1)).peaks[0].period, 0.9, accuracy: 0.001)
    }

    func testTrendsWithPeriods() throws {
        func most(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { abs($0 - $1) }.max()! }
        // Deep eclipses once a window, with another trend for each of the bands
        let t = (0..<1000).map { Double($0) * 0.02 }
        func eclipse(_ t: Double) -> Double { 1 - 0.6 * max(1 - abs((t / 1.03 + 0.3).remainder(dividingBy: 1)) / 0.06, 0) }
        let slow = [0.3, 0.5].map { speed in t.map { 1 + 0.05 * sin(speed * $0) } }
        let curve = LightCurve(bands: slow.map { trend in .init(name: "", times: t, values: zip(t, trend).map { 100 * eclipse($0) * $1 }, errors: nil) }, timeUnit: "d", areMagnitudes: false)
        let alone = curve.withoutTrends(window: 1), known = curve.withoutTrends(window: 1, signal: .init(period: 1.03))
        for i in 0..<2 {
            func off(_ trend: Trend?) throws -> Double { most(try XCTUnwrap(trend).values.map { $0 / 100 }, slow[i]) }
            XCTAssertGreaterThan(try off(alone.trends[i]), 0.03)
            XCTAssertLessThan(try off(known.trends[i]), 0.01)
        }
        // A wave of a period close to the window
        let wave = t.map { 14 + 0.1 * sin(0.3 * $0) + 0.05 * sin(2 * .pi * $0 / 1.4) + 0.001 * sin(1e4 * $0 * $0) }
        let waves = LightCurve(bands: [.init(name: "", times: t, values: wave, errors: nil)], timeUnit: "d", areMagnitudes: true)
        let search = try XCTUnwrap(Periodogram(waves.withoutTrends(window: 2).curve, periods: 0.5...3, trendWindow: 2)), best = search.peaks[0]
        XCTAssertEqual(best.period, 1.4, accuracy: 0.001)
        XCTAssertGreaterThan(best.explained, 0.99)
        XCTAssertLessThan(try XCTUnwrap(best.error), 0.001)
        // The height stays, as do the times without a trend
        let left = waves.withoutTrends(window: 2, signal: .init(period: 1.4)).curve.bands[0].values
        XCTAssertEqual((left.max()! - left.min()!) / 2, 0.05, accuracy: 0.003)
        // Too few points for a shape, and a period that says nothing
        XCTAssertNotNil(Trend(times: Array(t[..<20]), values: Array(wave[..<20]), window: 0.1, day: 1, areMagnitudes: true, signal: .init(period: 0.1)))
        for period in [0, -1, .nan] { XCTAssertNil(Trend.Signal(period: period)) }
        for period in [1e-9, 1e9] { XCTAssertTrue(try XCTUnwrap(Trend(times: t, values: wave, window: 2, day: 1, areMagnitudes: true, signal: .init(period: period))).values.allSatisfy(\.isFinite)) }
        // With a period of many windows only the points of the dips are left out, for the slow wave of nearly the same period to be of the trend
        let star = t.map { 14 + 0.02 * sin(2 * .pi * $0 / 5.6) }, noise = t.map { 0.001 * sin(1e4 * $0 * $0) }
        func isIn(_ t: Double) -> Bool { abs((t - 1).remainder(dividingBy: 5.5)) < 0.1 }
        let dips = t.indices.map { star[$0] + noise[$0] + (isIn(t[$0]) ? 0.004 : 0) }
        let known5 = try XCTUnwrap(Trend(times: t, values: dips, window: 1, day: 1, areMagnitudes: true, signal: .init(period: 5.5, middle: 1, duration: 0.2)))
        let inside = t.indices.filter { isIn(t[$0]) }
        XCTAssertEqual(inside.reduce(0) { $0 + dips[$1] - known5.values[$1] } / Double(inside.count), 0.004, accuracy: 0.0003)
    }

    func testDips() throws {
        var state: UInt64 = 7
        func random() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        func normal() -> Double { (-2 * log(1 - random())).squareRoot() * cos(2 * Double.pi * random()) }
        /// From 0 to 1 in a dip with short sides.
        func dip(_ t: Double, _ period: Double, _ middle: Double, _ width: Double) -> Double {
            let cycles = (t - middle) / period
            return min(max((width / 2 - abs(cycles - cycles.rounded()) * period) / (0.15 * width) + 0.5, 0), 1)
        }
        func found(_ t: [Double], _ y: [Double], _ error: Double?, magnitudes: Bool = true, periods: ClosedRange<Double> = 2.2...2.5) throws -> BoxSearch {
            let curve = LightCurve(bands: [.init(name: "", times: t, values: y, errors: error.map { e in t.map { _ in e } })], timeUnit: "d", areMagnitudes: magnitudes)
            return try XCTUnwrap(BoxSearch(curve, periods: periods))
        }
        // At night, for two months: tests are slow without optimisation
        let t = (0..<400).map { _ in 58000 + (random() * 60).rounded(.down) + 0.3 + random() * 0.3 }.sorted(), noise = t.map { _ in 0.03 * normal() }
        let one = zip(t, noise).map { 14 + 0.4 * dip($0, 2.3456, 58001, 0.2) + $1 }
        for error in [0.03, nil] {
            let search = try found(t, one, error), best = search.peaks[0], its = try XCTUnwrap(best.error)
            XCTAssertLessThan(abs(best.period - 2.3456), 4 * its)
            XCTAssertLessThan(its, 3e-3)
            XCTAssertEqual(best.depth, 0.4, accuracy: 0.05)
            XCTAssertEqual(best.duration, 0.2, accuracy: 0.03)
            XCTAssertLessThan(abs((best.middle - 58001).remainder(dividingBy: best.period)), 0.02)
            XCTAssertFalse(best.isDoubtful || best.isAlternating)
            XCTAssertNil(search.level)
            XCTAssertEqual(search.power.count, search.frequencies.count)
            XCTAssertTrue(zip(search.frequencies, search.frequencies.dropFirst()).allSatisfy { $0 <= $1 })
            XCTAssertEqual(search.peak(at: 1 / best.period), best)
        }
        // Fluxes go down, and not up
        let up = try found(t, one, 0.03, magnitudes: false).peaks[0]
        XCTAssertTrue(up.isDoubtful || abs((up.middle - 58001).remainder(dividingBy: 2.3456)) > 0.1)
        let flux = try found(t, zip(t, noise).map { 100 * (1 - 0.3 * dip($0, 2.3456, 58001, 0.2)) + 30 * $1 }, 0.9, magnitudes: false)
        XCTAssertEqual(flux.peaks[0].period, 2.3456, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(flux.level), 100, accuracy: 1)
        // Two different eclipses, and two that are the same
        let two = zip(t, noise).map { 14 + 0.5 * dip($0, 4.6912, 58001, 0.3) + 0.25 * dip($0, 4.6912, 58003.3456, 0.3) + $1 }
        XCTAssertEqual(try found(t, two, 0.03, periods: 2.2...5).peaks[0].period, 4.6912, accuracy: 0.01)
        let half = try XCTUnwrap(found(t, two, 0.03).peaks.first)
        XCTAssertEqual(half.period, 2.3456, accuracy: 0.01)
        XCTAssertTrue(half.isAlternating)
        XCTAssertTrue(try found(t, noise.map { 14 + $0 }, 0.03).peaks[0].isDoubtful)
        // Without a flat bottom, twice as wide at the top as at half of the depth
        let sharp = try found(t, zip(t, noise).map { time, noise in
            let cycles = (time - 58001) / 2.3456
            return 14 + 0.6 * max(1 - abs(cycles - cycles.rounded()) * 2.3456 / 0.2, 0) + noise
        }, 0.03).peaks[0]
        XCTAssertEqual(sharp.depth, 0.6, accuracy: 0.06)
        XCTAssertEqual(sharp.duration, 0.2, accuracy: 0.02)
        XCTAssertLessThan(sharp.depthError, 0.03)
        // Two bands, each about its own level
        let bands = LightCurve(bands: [0, 1].map { k in
            let rows = t.indices.filter { $0 % 2 == k }
            return .init(name: "\(k)", times: rows.map { t[$0] }, values: rows.map { one[$0] + 2 * Double(k) }, errors: nil)
        }, timeUnit: "d", areMagnitudes: true)
        XCTAssertEqual(try XCTUnwrap(BoxSearch(bands, periods: 2.2...2.5)).peaks[0].period, 2.3456, accuracy: 0.01)
        XCTAssertNil(BoxSearch(LightCurve(bands: [.init(name: "", times: t, values: t.map { _ in 5 }, errors: nil)], timeUnit: "d", areMagnitudes: true), periods: 1...2))
        XCTAssertNil(BoxSearch(LightCurve(bands: [], timeUnit: nil, areMagnitudes: false), periods: 1...2))
        XCTAssertNil(BoxSearch.usualRange(1...1.5, isDays: true, step: nil))
        XCTAssertEqual(BoxSearch.usualRange(0.1...10, isDays: true, step: nil), 0.2...5)
        // Not a few of the equal steps, in any units
        XCTAssertEqual(BoxSearch.usualRange(0.02...10, isDays: true, step: 0.01), 0.2...5)
        XCTAssertEqual(BoxSearch.usualRange(0.125...10, isDays: false, step: 0.0625), 0.625...5)
        XCTAssertEqual(BoxSearch.usualRange(0.1...10, isDays: false, step: nil), 0.1...5)
        XCTAssertNil(BoxSearch.usualRange(2...10, isDays: false, step: 1))
        let steady = (0..<100).reversed().map { (i: Int) -> Double in Double(i) * 0.5 + (i < 50 ? 0 : 7) }
        XCTAssertEqual(try XCTUnwrap(Periodogram.equalStep(steady + [Double.nan])), 0.5, accuracy: 1e-9)
        XCTAssertNil(Periodogram.equalStep(t))
        XCTAssertNil(Periodogram.equalStep([1, 1]))
        // Above the running median, by the scatter
        let steps = BoxSearch.efficiency((0..<1000).map { Double($0 / 500) * 10 + Double($0 % 2) + ($0 == 250 ? 50 : 0) })
        XCTAssertEqual(steps.max(), steps[250])
        XCTAssertLessThan(abs(steps[900]), 3)
    }

    func testPointsInRange() {
        let curves: [(x: [Double], y: [Double])] = [([1, 2, 3], [5, .nan, 7]), ([10, .nan], [1, 1])]
        XCTAssertTrue(PlotAxis.hasPoints(curves, over: 0...1))
        XCTAssertTrue(PlotAxis.hasPoints(curves, over: 9...11))
        XCTAssertFalse(PlotAxis.hasPoints(curves, over: 1.5...2.5))
        XCTAssertFalse(PlotAxis.hasPoints(curves, over: 4...9))
        XCTAssertFalse(PlotAxis.hasPoints([], over: 0...1))
    }

    func testDates() throws {
        let axis = DateAxis(julianZero: 2_400_000.5, daysInUnit: 1)
        XCTAssertEqual(axis.text(60000), "2023-02-25 00:00:00")
        XCTAssertEqual(axis.text(51544.5), "2000-01-01 12:00:00")
        XCTAssertEqual(axis.text(60000 - 0.4 / 86400), "2023-02-25 00:00:00")
        XCTAssertEqual(DateAxis(julianZero: 0, daysInUnit: 1).text(2_411_508.5), "1890-05-21 00:00:00")
        // In seconds from 1998, as those of Chandra
        XCTAssertEqual(DateAxis(julianZero: 50814 + 2_400_000.5, daysInUnit: 1 / 86400).text(86400 * 365), "1999-01-01 00:00:00")
        func labels(_ range: ClosedRange<Double>, _ count: Int = 6) throws -> [String] { try XCTUnwrap(axis.ticks(range, count: count)).ticks.map(\.label) }
        XCTAssertEqual(try labels(11508...61000), ["1900", "1950", "2000"])
        XCTAssertEqual(try labels(60000...60300), ["2023-03", "2023-05", "2023-07", "2023-09", "2023-11"])
        XCTAssertEqual(try labels(60000...60040), ["2023-03-01", "2023-03-11", "2023-03-21", "2023-04-01"])
        XCTAssertEqual(try labels(60000...60001), ["2023-02-25", "06:00", "12:00", "18:00", "2023-02-26"])
        XCTAssertEqual(try labels(60000.5...60000.5 + 60.0 / 86400), ["12:00:00", "12:00:10", "12:00:20", "12:00:30", "12:00:40", "12:00:50", "12:01:00"])
        XCTAssertEqual(try labels(60000.5...60000.5 + 1.0 / 86400, 5).prefix(2), ["12:00:00.0", "12:00:00.2"])
        XCTAssertNil(axis.ticks(60000...60000 + 1e-9, count: 5))
        XCTAssertEqual(axis.text(60000.5, 60010.5), "2023-02-25 – 2023-03-07")
        XCTAssertEqual(axis.text(60000.5, 60000.75), "2023-02-25 12:00:00 – 18:00:00")
        XCTAssertEqual(axis.text(60000.5, 60000.5), "2023-02-25 12:00:00")
        // The day is told once the ticks are of the time
        XCTAssertNil(try XCTUnwrap(axis.ticks(60000...60300, count: 6)).day)
        XCTAssertEqual(try XCTUnwrap(axis.ticks(60000.1...60000.2, count: 6)).day, "2023-02-25")
        XCTAssertEqual(try XCTUnwrap(axis.ticks(60000.9...60001.2, count: 6)).day, "2023-02-25 – 2023-02-26")
        // Everywhere inside, in order, at the right places, and neither too many nor none
        var length = 60000.0
        while length > 1e-4 {
            for start in [15000.123, 51543.9, 59999.77] {
                let range = start...(start + length), ticks = try XCTUnwrap(axis.ticks(range, count: 8)).ticks
                XCTAssertTrue((2...13).contains(ticks.count), "\(ticks.count) in \(length) from \(start)")
                XCTAssertTrue(ticks.allSatisfy { range.contains($0.value) } && zip(ticks, ticks.dropFirst()).allSatisfy { $0.value < $1.value })
                XCTAssertTrue(ticks.allSatisfy { tick in axis.text(tick.value).contains(tick.label.prefix(8)) }, "\(ticks.map(\.label))")
            }
            length /= 1.37
        }
    }

    func testDatesOfFiles() throws {
        func text(_ name: String, unit: String? = nil, _ first: Double, _ cards: [String] = []) throws -> String? {
            let column = FITSColumn(index: 1, name: name, format: "D", unit: unit, typeCode: 82, repeatCount: 1)
            return DateAxis(column, FITSHeader(cards: cards.map { FITSCard($0) }), times: [.nan, first])?.text(first)
        }
        XCTAssertEqual(try text("mjd", 60000), "2023-02-25 00:00:00")
        XCTAssertEqual(try text("diaSource.midpointMjdTai", 60000), "2023-02-25 00:00:00")
        XCTAssertEqual(try text("hjd", 2_460_000.5), "2023-02-25 00:00:00")
        XCTAssertEqual(try text("btjd", 3000.5), "2023-02-25 00:00:00")
        // By the header: TESS, Kepler in two parts, and X-rays in seconds
        XCTAssertEqual(try text("TIME", unit: "BJD - 2457000, days", 3000.5, ["BJDREFI =              2457000", "BJDREFF =                  0.0", "TIMEUNIT= 'd       '"]), "2023-02-25 00:00:00")
        XCTAssertEqual(try text("TIME", unit: "s", 86400, ["MJDREF  =              59999.0"]), "2023-02-25 00:00:00")
        func title(_ name: String, unit: String? = nil, _ first: Double, _ cards: [String] = []) -> String? {
            let column = FITSColumn(index: 1, name: name, format: "D", unit: unit, typeCode: 82, repeatCount: 1)
            return DateAxis(column, FITSHeader(cards: cards.map { FITSCard($0) }), times: [first])?.title
        }
        XCTAssertEqual(title("TIME", unit: "BJD - 2457000, days", 3000.5, ["BJDREFI =              2457000", "TIMESYS = 'TDB     '", "TIMEREF = 'SOLARSYSTEM'"]), "Date (barycentric, TDB)")
        XCTAssertEqual(title("mjd", 60000), "Date")
        XCTAssertEqual(title("mjd", 60000, ["TIMESYS = 'UTC     '"]), "Date")
        XCTAssertEqual(title("hjd", 2_460_000.5), "Date (heliocentric)")
        XCTAssertNil(try text("jd", 8000))
        XCTAssertNil(try text("time", 100))
        XCTAssertNil(try text("mjd", -500_000))
    }

    func testNamesOfLightCurves() throws {
        func plot(_ names: String, _ row: (Int) -> String) throws -> Plot? {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("names-\(UUID().uuidString).csv")
            try Data((names + "\n" + (0..<20).map(row).joined(separator: "\n") + "\n").utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.first { if case .table = $0.content { return true } else { return false } }), plot = file.plot(for: hdu)
            // The groups go by the header only
            XCTAssertEqual(file.graphKind(of: hdu) == .time, plot != nil)
            return plot
        }
        let applause = try XCTUnwrap(plot("mag_RP,natmag,natmag_error,magerr,mag_g,mjd") { "9.5,10.\($0),0.1,0.2,10.5,\(26000 + $0).5" })
        XCTAssertEqual([applause.yLabel, applause.xLabel], ["natmag", "mjd"])
        XCTAssertEqual(applause.series[0].error?.first, 0.1)
        XCTAssertTrue(applause.invertedY && applause.isLightCurve)
        XCTAssertEqual(Overview.rows(of: applause).map { "\($0.title): \($0.value)" }, ["Points: 20", "mjd: 26000.5 – 26019.5", "Dates: 1930-01-24 – 1930-02-12"])
        let dasch = try XCTUnwrap(plot("magcal_magdep,magcal_local_rms,mjd,magerr,mag_g") { "10.\($0),0.3,\(11000 + $0).5,0.15,9.9" })
        XCTAssertEqual(dasch.yLabel, "magcal_magdep")
        XCTAssertEqual(dasch.series[0].error?.first, 0.15)
        // Any band, but not an error or a limit of it
        XCTAssertEqual(try plot("mjd,mag_lim,mag_err,mag_V") { "\(50000 + $0).5,20.5,0.1,12.\($0)" }?.yLabel, "mag_V")
        XCTAssertNil(try plot("mjd,mag_lim,mag_err") { "\(50000 + $0).5,20.5,0.\($0 + 1)" })
        // Both flux and magnitude, by the other date
        let asas = try XCTUnwrap(plot("jd,flux,flux_err,mag,mag_err,mjd") { "\(2458000 + $0).25,5.5,0.5,10.\($0),0.02,\(57999 + $0).75" })
        XCTAssertEqual([asas.xLabel, asas.yLabel], ["jd", "mag"])
        let together = try XCTUnwrap(asas.converted(to: applause))
        XCTAssertEqual([together.series[0].x[0], together.series[0].x[19]], [57999.75, 58018.75])
        XCTAssertEqual(together.xLabel, "mjd")
        XCTAssertEqual(try XCTUnwrap(together.converted(to: asas)).series[0].x, asas.series[0].x)
        XCTAssertEqual(applause.converted(26000...26001, to: asas), 2426000.5...2426001.5)
        // Days counted from something else have no place there
        let short = try XCTUnwrap(plot("jd,mag") { "\(8000 + $0).25,10.\($0)" })
        XCTAssertNil(short.converted(to: applause))
        XCTAssertNotNil(short.converted(to: asas))
    }

    func testBandsOfTables() throws {
        var text = "hjd,mag,magerr,filtercode,exptime,n_bands\n"
        for i in 0..<30 { text += "\(2460000 + Double(i) * 0.7),\(15 + Double(i % 3)),0.0\(i % 5 + 1),\(["zg", "zr", "zi"][i % 3]),30.0,3\n" }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bands-\(UUID().uuidString).csv")
        try Data(text.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.first { if case .table = $0.content { return true } else { return false } })
        guard case .table(_, let columns) = hdu.content else { return XCTFail("No table") }
        XCTAssertEqual(columns.map(\.isTimeOfPoints), [true, false, false, false, false, false])
        XCTAssertEqual(columns[1].errors(in: columns)?.name, "magerr")
        let column = try XCTUnwrap(FITSColumn.bandColumn(in: columns))
        XCTAssertEqual(column.name, "filtercode")
        XCTAssertEqual(try file.readRowBands(column, of: hdu)?.names, ["zg", "zr", "zi"])
        XCTAssertEqual(try file.readRowBands(columns[5], of: hdu)?.names, ["3"])
        // It is a light curve by itself, in three bands
        let plot = try XCTUnwrap(file.plot(for: hdu))
        XCTAssertEqual(plot.series.map(\.band), ["zg", "zr", "zi"])
        XCTAssertEqual(plot.series.map { Set($0.y) }, [[15], [16], [17]])
        let curve = try XCTUnwrap(LightCurve([(name: "", plot: plot)]))
        XCTAssertEqual(curve.bands.map(\.name), ["zg", "zr", "zi"])
        XCTAssertEqual(curve.bands.map(\.times.count), [10, 10, 10])
    }

    /// Fluxes of the same star as measured and detrended, with the names that QLP gives them in the older sectors of TESS and in the later ones.
    func testBrightnessColumns() throws {
        func file(_ detrended: String) throws -> FITSFile {
            let names = ["TIME", "SAP_FLUX", detrended, detrended + "_ERR", "SAP_BKG", "QUALITY", detrended + "_SML"]
            let columns = names.enumerated().map { k, name -> NewColumn in
                let column = NewColumn(name: name, unit: k == 0 ? "d" : nil, comment: nil, kind: .real)
                for i in 0..<50 { column.append(name == "QUALITY" ? 0.0 : Double(100 * k + i)) }
                return column
            }
            return try FITSFile(tables: [NewTable(name: "LIGHTCURVE", columns: columns)], name: "x")
        }
        for name in ["KSPSAP_FLUX", "DET_FLUX"] {
            let file = try file(name), hdu = try XCTUnwrap(file.hdus.last), columns = FITSFile.brightnessColumns(of: hdu)
            XCTAssertEqual(columns.map(\.name), ["SAP_FLUX", name, name + "_SML"])
            XCTAssertEqual(columns.map(\.key), ["sap_flux", "det_flux", "det_flux_sml"])
            let usual = try XCTUnwrap(file.plot(for: hdu)), measured = try XCTUnwrap(file.plot(for: hdu, brightness: "sap_flux"))
            XCTAssertEqual(usual.brightness, "det_flux")
            XCTAssertEqual(usual.series[0].y.first, 200)
            XCTAssertEqual(usual.series[0].error?.first, 300)
            XCTAssertEqual(measured.brightness, "sap_flux")
            XCTAssertEqual(measured.series[0].y.first, 100)
            XCTAssertEqual(measured.yLabel, "SAP_FLUX")
            // Those of the other column are not for it
            XCTAssertNil(measured.series[0].error)
            XCTAssertEqual(file.plot(for: hdu, brightness: "pdcsap_flux")?.brightness, "det_flux")
            XCTAssertEqual(file.plot(for: hdu, brightness: "quality")?.brightness, "det_flux")
        }
    }

    func testPeriodChange() throws {
        // Three visits, far enough for the cycles between them to be lost with a constant period, each at a level of its own
        let middle = 60_000.0, f = 1 / 1.77, rate = -4e-6
        let bend: Double = -0.5 * rate * f * f
        func cycles(_ t: Double) -> Double { (f + bend * (t - middle)) * (t - middle) }
        func wave(_ phase: Double) -> Double { 0.1 * cos(2 * .pi * phase) + 0.03 * sin(4 * .pi * phase) }
        func visit(_ name: String, _ group: String, _ from: Double, level: Double, shift: Double = 0, errors: Double = 0.01) -> LightCurve.Band {
            let t = (0..<130).map { (i: Int) -> Double in from + Double(i) * 0.2 + 0.03 * sin(Double(i * i)) }
            let y = t.enumerated().map { i, t -> Double in
                let noise: Double = 0.01 * sin(Double(i * i * 7) + from)
                return level * (1 + wave(cycles(t) + shift) + noise)
            }
            return .init(name: name, group: group, times: t, values: y, errors: t.map { _ in level * errors })
        }
        let curve = LightCurve(bands: [visit("a", "s", 59000, level: 100), visit("b", "s", 60100, level: 250), visit("c", "s", 60974, level: 30)], timeUnit: "d", areMagnitudes: false)
        let steady = try XCTUnwrap(PeriodChange(curve, period: 1.775, order: 1))
        XCTAssertEqual(steady.rate.value, rate, accuracy: 5 * steady.rate.error)
        XCTAssertLessThan(steady.rate.error, 1e-7)
        XCTAssertEqual(steady.preferredOrder, 1)
        // There is only one number of cycles between the visits that fits
        XCTAssertNil(steady.doubt)
        XCTAssertGreaterThan(steady.reduced[0], 5 * steady.reduced[1])
        for t in [59000.0, 60100, 60990] {
            XCTAssertEqual(1 / steady.period(at: t).value, f + 2 * bend * (t - middle), accuracy: 1e-5)
            // The same cycle as in the middle
            XCTAssertEqual(steady.phase(t) - steady.phase(60110), cycles(t) - cycles(60110), accuracy: 0.03)
        }
        // As many harmonics as there are
        XCTAssertEqual(steady.harmonics, 2)
        // Where the stretches are, later than with a constant period on both sides of the middle or earlier, and their periods
        XCTAssertEqual(steady.shifts.count, 3)
        XCTAssertEqual(steady.locals.count, 3)
        for shift in steady.shifts {
            let late = steady.delay(of: shift, epoch: middle), mean = steady.period(at: steady.middle).value
            let expected = (shift.time - middle) - (cycles(shift.time) - cycles(middle)) * mean
            XCTAssertEqual(late.value, expected, accuracy: 0.03)
            XCTAssertEqual(late.value, steady.delay(at: shift.time, epoch: middle).value, accuracy: 5 * late.error)
            XCTAssertLessThan(late.value, 0.01)
        }
        for its in steady.locals { XCTAssertEqual(its.period.value, steady.period(at: its.time).value, accuracy: 5 * its.period.error) }
        XCTAssertEqual(steady.delay(at: middle, epoch: middle).error, 0)
        // In shorter segments, by the same fit
        let short = steady.measured(segment: 9)
        XCTAssertEqual(short.shifts.count, 9)
        XCTAssertEqual(short.rate, steady.rate)
        for shift in short.shifts {
            XCTAssertLessThan(shift.last - shift.first, 9)
            XCTAssertEqual(short.delay(of: shift, epoch: middle).value, steady.delay(at: shift.time, epoch: middle).value, accuracy: 5 * short.delay(of: shift, epoch: middle).error)
        }
        // The same again but for the rounding, as sums may be in another order
        let again = short.measured(segment: nil)
        XCTAssertEqual(again.shifts.map(\.count), steady.shifts.map(\.count))
        XCTAssertEqual(again.locals.count, steady.locals.count)
        for (a, b) in zip(again.shifts, steady.shifts) { XCTAssertEqual(a.shift, b.shift, accuracy: 1e-9) }
        for (a, b) in zip(again.locals, steady.locals) { XCTAssertEqual(a.period.value, b.period.value, accuracy: 1e-9) }
        // At the maximum of light
        let heights = (0..<1000).map { wave(Double($0) / 1000) }, highest = Double(heights.firstIndex(of: heights.max()!)!) / 1000
        XCTAssertEqual((cycles(steady.extremum(isHighest: true)) - highest).remainder(dividingBy: 1), 0, accuracy: 0.02)
        // More freedom is not asked for, and errors that are too small are found
        XCTAssertEqual(try XCTUnwrap(PeriodChange(curve, period: 1.77, order: 2)).preferredOrder, 1)
        let other = LightCurve(bands: curve.bands + [visit("d", "t", 59500, level: 10, shift: 0.3, errors: 0.001)], timeUnit: "d", areMagnitudes: false)
        let both = try XCTUnwrap(PeriodChange(other, period: 1.77, order: 1))
        XCTAssertEqual(both.rate.value, rate, accuracy: 5 * both.rate.error)
        XCTAssertEqual(both.scales[0].group, "t")
        XCTAssertGreaterThan(both.scales[0].scale, 4)
        // Of another shape in time, so it spoils the fit if it has to be the same
        XCTAssertGreaterThan(try XCTUnwrap(PeriodChange(other, period: 1.77, order: 1, isShared: true)).scales[0].scale, 2 * both.scales.last!.scale)
        // With a trend, and nothing to be found in too short a curve
        let bent = LightCurve(bands: curve.bands.map { .init(name: $0.name, group: $0.group, times: $0.times, values: zip($0.times, $0.values).map { (t: Double, y: Double) -> Double in y * (1 + 1e-3 * (t - 60000).remainder(dividingBy: 40)) }, errors: $0.errors) }, timeUnit: "d", areMagnitudes: false)
        let detrended = try XCTUnwrap(PeriodChange(bent, period: 1.77, order: 1, trendWindow: 12))
        XCTAssertEqual(detrended.rate.value, rate, accuracy: 1e-7)
        XCTAssertNil(PeriodChange(LightCurve(bands: [.init(name: "", times: [1, 2, 3], values: [1, 2, 1], errors: nil)], timeUnit: "d", areMagnitudes: true), period: 1.77, order: 1))
        XCTAssertNil(PeriodChange(curve, period: .nan, order: 1))
        // Sectors of one survey go together, other files do not
        func plot(_ telescope: String?) -> Plot {
            var plot = Plot.points(x: [1, 2, 3], y: [1, 2, 3], xLabel: "t", yLabel: "f")
            (plot.isLightCurve, plot.telescope) = (true, telescope)
            return plot
        }
        let named = try XCTUnwrap(LightCurve([("tess_lc_39", plot(nil)), ("tess_lc_66", plot(nil)), ("atlas", plot(nil)), ("x1", plot("TESS")), ("y2", plot("TESS"))])).bands.map(\.group)
        XCTAssertEqual([named[0], named[3]], [named[1], named[4]])
        XCTAssertEqual(Set(named).count, 2)
    }

    /// Stars that change all the time, with nothing flat between the minima.
    func testMinimaOfWaves() throws {
        func found(_ light: (Double) -> Double) throws -> EclipseMinima {
            let t = (0..<1200).map { Double($0) * 0.0101 }
            let y = t.enumerated().map { i, t -> Double in light(2 * .pi * t) + 0.01 * sin(Double(i * i * 7)) }
            return try XCTUnwrap(EclipseMinima([.init(times: t, values: y, weights: t.map { _ in 1e4 })], areMagnitudes: false, hasErrors: true, phase: { $0 }, time: { $0 }))
        }
        let two = try found { (x: Double) -> Double in -0.1 * cos(2 * x) - 0.03 * cos(x) }
        XCTAssertEqual(two.primary.phase.remainder(dividingBy: 1), 0, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(two.secondary).phase, 0.5, accuracy: 0.05)
        XCTAssertGreaterThan(two.minima.filter(\.isSecondary).count, 9)
        for its in two.minima where its.isSecondary { XCTAssertEqual(its.time - its.time.rounded(.down), 0.5, accuracy: 0.03) }
        // The slope of a single one, or a slight bend of it, is not another
        XCTAssertNil(try found { (x: Double) -> Double in -0.1 * cos(x) }.secondary)
        XCTAssertNil(try found { (x: Double) -> Double in -0.1 * cos(x) - 0.03 * cos(2 * x) }.secondary)
    }

    func testPeriodChangeOfEclipses() throws {
        // Two eclipses, a tenth of a cycle wide
        let middle = 60_000.0, f = 1 / 1.77, rate = -1e-6, bend: Double = -0.5 * rate * f * f
        func cycles(_ t: Double) -> Double { (f + bend * (t - middle)) * (t - middle) }
        func dip(_ phase: Double, _ at: Double, _ depth: Double) -> Double { depth * exp(-0.5 * pow((phase - at).remainder(dividingBy: 1) / 0.02, 2)) }
        let bands = [59500.0, 60100, 60474].enumerated().map { n, from -> LightCurve.Band in
            let t = (0..<120).map { (i: Int) -> Double in from + Double(i) * 0.23 + 0.03 * sin(Double(i * i)) }
            let y = t.enumerated().map { i, t -> Double in 1 - dip(cycles(t), 0.2, 0.3) - dip(cycles(t), 0.7, 0.1) + 0.004 * sin(Double(i * i * 7) + from) }
            return .init(name: "\(n)", group: "s", times: t, values: y, errors: t.map { _ in 0.003 })
        }
        let curve = LightCurve(bands: bands, timeUnit: "d", areMagnitudes: false)
        let found = try XCTUnwrap(PeriodChange(curve, period: 1.7702, order: 1)), few = try XCTUnwrap(PeriodChange(curve, period: 1.7702, order: 1, harmonics: 3))
        XCTAssertGreaterThanOrEqual(found.harmonics, 8)
        XCTAssertEqual(few.harmonics, 3)
        XCTAssertEqual(found.rate.value, rate, accuracy: 5 * found.rate.error)
        XCTAssertLessThan(found.rate.error, 0.5 * few.rate.error)
        // In the middle of the deeper one
        XCTAssertEqual((cycles(found.extremum(isHighest: false)) - 0.2).remainder(dividingBy: 1), 0, accuracy: 0.005)
        XCTAssertNil(PeriodChange(curve, period: 1.7702, order: 1, harmonics: 0))
    }

    func testMinima() throws {
        // An eccentric orbit, and a period that changes so fast that a constant one is soon away by more than an eclipse
        let middle = 60_000.0, f = 1 / 1.77, rate = -4e-6, bend: Double = -0.5 * rate * f * f
        func cycles(_ t: Double) -> Double { (f + bend * (t - middle)) * (t - middle) }
        func dip(_ phase: Double, _ at: Double, _ depth: Double) -> Double { depth * exp(-0.5 * pow((phase - at).remainder(dividingBy: 1) / 0.02, 2)) }
        func light(_ t: Double) -> Double { 1 - dip(cycles(t), 0.8, 0.3) - dip(cycles(t), 0.31, 0.15) }
        let bands = [59500.0, 60100, 60485].enumerated().map { n, from -> LightCurve.Band in
            // Close to each other in the eclipses only
            let t = (0..<640).map { (i: Int) -> Double in from + Double(i) * 0.015 }.enumerated().filter { $0 % 12 == 0 || light($1) < 0.99 }.map(\.element)
            var y = t.enumerated().map { i, t -> Double in light(t) + 0.002 * sin(Double(i * i * 7) + from) }
            // Something wrong in one of them
            if n == 1 { for i in t.indices where abs(t[i] - from - 4.5) < 0.9 { y[i] = light(t[i] + 0.01) } }
            return .init(name: "\(n)", group: "s", times: t, values: y.map { -2.5 * log10($0) }, errors: t.map { _ in 0.002 })
        }
        let curve = LightCurve(bands: bands, timeUnit: "d", areMagnitudes: true), found = try XCTUnwrap(PeriodChange(minimaOf: curve, period: 1.7702, order: 1)), minima = try XCTUnwrap(found.minima)
        XCTAssertGreaterThan(minima.primary, 12)
        XCTAssertGreaterThan(minima.secondary, 12)
        XCTAssertEqual(minima.leftOut, 2)
        XCTAssertEqual(found.rate.value, rate, accuracy: 5 * found.rate.error)
        XCTAssertLessThan(found.rate.error, 1e-7)
        let late = try XCTUnwrap(minima.secondaryPhase)
        XCTAssertEqual(late.value, 0.51, accuracy: 5 * late.error)
        // Each at its own time
        for its in found.shifts where its.isUsed { XCTAssertEqual((cycles(its.time) - (its.isSecondary ? 0.31 : 0.8)).remainder(dividingBy: 1), 0, accuracy: 0.002) }
        XCTAssertEqual((cycles(found.extremum(isHighest: true)) - 0.8).remainder(dividingBy: 1), 0, accuracy: 1e-3)
        XCTAssertEqual(found.locals.count, 3)
        for its in found.locals { XCTAssertEqual(its.period.value, found.period(at: its.time).value, accuracy: 5 * its.period.error) }
        // A constant period is far from them
        XCTAssertEqual(found.preferredOrder, 1)
        XCTAssertGreaterThan(found.reduced[0], 100 * found.reduced[1])
        // Only the periods are of segments, and these are to be seen as changed
        XCTAssertNotEqual(found.measured(segment: 5.4), found)
        XCTAssertEqual(found.measured(segment: 5.4).shifts, found.shifts)
        // As a table
        let epoch = found.extremum(isHighest: false), table = try found.table(name: "x", epoch: epoch, unit: "d")
        guard case .table(let rows, let columns)? = table.hdus.last?.content else { return XCTFail("Not a table") }
        XCTAssertEqual(Int(rows), found.shifts.count)
        XCTAssertEqual(columns.map(\.name), ["CYCLE", "KIND", "TIME", "TIME_ERR", "OC", "OC_ERR", "RESIDUAL", "USED", "NPOINTS", "START", "STOP"])
        let made = try XCTUnwrap(table.hdus.last)
        func column(_ name: String) throws -> [Double] { try table.readValues(XCTUnwrap(columns.first { $0.name == name }), of: made) }
        XCTAssertEqual(try column("USED"), found.shifts.map { $0.isUsed ? 1 : 0 })
        XCTAssertEqual(try column("NPOINTS"), found.shifts.map { Double($0.count) })
        XCTAssertEqual(try column("TIME"), found.shifts.map(\.time))
        for its in found.shifts where its.isUsed {
            let cycle = found.cycle(of: its, epoch: epoch), mean = found.period(at: found.middle).value
            XCTAssertEqual(cycle.rounded(.down) + (its.isSecondary ? late.value : 0), cycles(its.time) - cycles(epoch), accuracy: 0.002)
            // O-C is what it says
            XCTAssertEqual(its.time - epoch - (cycle.rounded(.down) + (its.isSecondary ? late.value : 0)) * mean, found.delay(of: its, epoch: epoch).value, accuracy: 1e-6)
        }
        // A few points in each tell nothing
        let few = (0..<72).map { 59500 + Double($0) * 0.21 }
        let sparse = LightCurve(bands: [.init(name: "", times: few, values: few.map(light), errors: nil)], timeUnit: "d", areMagnitudes: false)
        XCTAssertNil(PeriodChange(minimaOf: sparse, period: 1.7702, order: 1))
    }

    /// Two parts far from each other, and a period to start from that is half a cycle off between them: the two eclipses are then one in place of the other.
    func testPeriodAcrossGap() throws {
        let period = 1.6573
        func light(_ t: Double) -> Double {
            let phase = 2 * Double.pi * t / period
            return 1 - 0.3 * cos(2 * phase) - 0.1 * cos(phase)
        }
        let bands = [58000.0, 58900].map { from -> LightCurve.Band in
            let t = (0..<500).map { from + Double($0) * 0.05 }
            return .init(name: "\(from)", group: "s", times: t, values: t.enumerated().map { light($1) + 0.01 * sin(Double($0 * $0 * 7) + from) }, errors: nil)
        }
        let curve = LightCurve(bands: bands, timeUnit: "d", areMagnitudes: false)
        for start in [1.6565, 1.6581] {
            let found = try XCTUnwrap(PeriodChange(curve, period: start, order: 1, harmonics: 3))
            XCTAssertEqual(found.period(at: found.middle).value, period, accuracy: 2e-5)
            XCTAssertEqual(found.rate.value, 0, accuracy: 5 * found.rate.error)
            XCTAssertEqual(found.preferredOrder, 0)
            XCTAssertEqual(found.reduced[0], found.reduced[1], accuracy: 0.1 * found.reduced[1])
        }
        // With errors as they are, nothing has to be scaled: not even after a start with a wrong count
        let known = LightCurve(bands: bands.map { .init(name: $0.name, group: $0.group, times: $0.times, values: $0.values, errors: $0.times.map { _ in 0.01 }) }, timeUnit: "d", areMagnitudes: false)
        let scaled = try XCTUnwrap(PeriodChange(known, period: 1.6581, order: 1, harmonics: 3))
        XCTAssertEqual(scaled.period(at: scaled.middle).value, period, accuracy: 2e-5)
        for its in scaled.scales { XCTAssertEqual(its.scale, 1, accuracy: 0.05) }
        let minima = try XCTUnwrap(PeriodChange(minimaOf: curve, period: 1.6581, order: 1))
        XCTAssertEqual(minima.period(at: minima.middle).value, period, accuracy: 2e-5)
        for its in minima.shifts where its.isUsed { XCTAssertEqual((its.time / period - (its.isSecondary ? 0.5 : 0)).remainder(dividingBy: 1), 0, accuracy: 0.03) }
    }

    func testExtremum() throws {
        let (t, y, error) = variable(300, period: 0.567, span: 60), zero = 2_460_000.0
        // As `variable` makes it, in magnitudes
        let shape = (0..<10000).map { i -> Double in
            let phase = 2 * Double.pi * Double(i) / 10000
            return 0.3 * sin(phase) + 0.1 * cos(2 * phase)
        }
        let faint = Double(shape.indices.max { shape[$0] < shape[$1] }!) / 10000, bright = Double(shape.indices.min { shape[$0] < shape[$1] }!) / 10000
        func off(_ time: Double?, _ phase: Double) throws -> Double {
            let cycles = (try XCTUnwrap(time) - zero) / 0.567 - phase
            return abs(cycles - cycles.rounded())
        }
        func curve(_ bands: [LightCurve.Band], areMagnitudes: Bool = true) -> LightCurve { LightCurve(bands: bands, timeUnit: "d", areMagnitudes: areMagnitudes) }
        let magnitudes = curve([.init(name: "", times: t, values: y, errors: error)]), brightest = try XCTUnwrap(magnitudes.extremum(period: 0.567, isBrightest: true))
        XCTAssertLessThan(try off(brightest, bright), 0.02)
        XCTAssertLessThan(try off(magnitudes.extremum(period: 0.567, isBrightest: false), faint), 0.02)
        XCTAssertLessThanOrEqual(abs(brightest - t.reduce(0, +) / 300), 0.567 / 2 + 1e-6)
        // Fluxes grow
        let fluxes = curve([.init(name: "", times: t, values: y.map { pow(10, 6 - 0.4 * $0) }, errors: nil)], areMagnitudes: false)
        XCTAssertLessThan(try off(fluxes.extremum(period: 0.567, isBrightest: true), bright), 0.03)
        // Of the band with more points, though the other one is later
        let two = curve([.init(name: "a", times: t[..<100].map { $0 + 0.15 }, values: Array(y[..<100]), errors: nil), .init(name: "b", times: t, values: y, errors: nil)])
        XCTAssertLessThan(try off(two.extremum(period: 0.567, isBrightest: true), bright), 0.03)
        // With a trend
        let slow = curve([.init(name: "", times: t, values: zip(t, y).map { $1 + 0.5 * sin(($0 - zero) / 8) }, errors: error)])
        XCTAssertLessThan(try off(slow.extremum(period: 0.567, isBrightest: true, trendWindow: 5), bright), 0.03)
        // Points in a small part of the cycle, or the same, tell nothing
        XCTAssertNil(magnitudes.extremum(period: 1000, isBrightest: true))
        XCTAssertNil(curve([.init(name: "", times: t, values: t.map { _ in 5 }, errors: nil)]).extremum(period: 0.567, isBrightest: true))
        XCTAssertNil(curve([]).extremum(period: 0.567, isBrightest: true))
    }

    func testSiderealAliases() throws {
        // A star seen at the same sidereal time for a season of each year
        let year = 365.25, sidereal = 1 + 1 / year, own = 0.7648571
        let times = (0..<400).map { i -> Double in
            let night = Double(i / 100) * year + Double(i % 100) * 1.3
            return (night * sidereal).rounded() / sidereal + 0.1 * Double(i * 7919 % 101) / 101
        }.sorted()
        let found = try XCTUnwrap(Periodogram(times: times, values: times.map { sin(2 * .pi * own * $0) }, errors: nil, periods: 0.5...6)), period = 1 / own
        XCTAssertEqual(found.peaks[0].period, period, accuracy: 1e-4)
        XCTAssertEqual(found.aliases(of: period, day: 1).filter { abs($0.days) == 1 }.map(\.name), ["−1/d −1/yr", "+1/d +1/yr"])
        for (frequency, name) in [(own + sidereal, "+1/d +1/yr"), (sidereal - own, "−1/d −1/yr"), (own + 1, "+1/d"), (1 - own, "−1/d"), (own + 1 / year, "+1/yr")] {
            XCTAssertEqual(found.relation(1 / frequency, to: period, day: 1), name)
        }
        XCTAssertNil(found.relation(1 / (own + 0.4), to: period, day: 1))
    }

    func testAliases() throws {
        let (t, y, error) = variable(300, period: 0.567, span: 60)
        let found = try XCTUnwrap(Periodogram(times: t, values: y, errors: error, periods: 0.1...20)), own = 1 / 0.567
        let aliases = found.aliases(of: 0.567, day: 1)
        XCTAssertEqual(aliases.map(\.days), [-2, -1, 1, 2])
        XCTAssertEqual(aliases.map(\.name), ["−2/d", "−1/d", "+1/d", "+2/d"])
        // The first one is of a negative frequency
        for (alias, frequency) in zip(aliases, [2 - own, own - 1, own + 1, own + 2]) { XCTAssertEqual(alias.period, 1 / frequency, accuracy: 1e-9) }
        // Of what else is known of it
        XCTAssertEqual(found.relation(0.2835, to: 0.567, day: nil), "P/2")
        XCTAssertEqual(found.relation(1.134, to: 0.567, day: 1), "2P")
        XCTAssertEqual(found.relation(1 / (2 * own - 1), to: 0.567, day: 1), "P/2 −1/d")
        XCTAssertEqual([0.567, 1.134].map(found.strongest), [1, 2])
        XCTAssertEqual(found.sampling(day: 1).map(\.name), ["½ d", "1 d"])
        XCTAssertEqual(found.relation(1 / (own + 1.002), to: 0.567, day: 1), "+1/d")
        XCTAssertEqual(found.relation(1 / (2 - own), to: 0.567, day: 1), "−2/d")
        XCTAssertNil(found.relation(0.9, to: 0.567, day: 1))
        // Too short for those of the year, and then seen in a half of each of them
        XCTAssertNil(found.relation(1 / (own + 1 / 365.25), to: 0.567, day: 1).flatMap { $0.hasSuffix("yr") ? $0 : nil })
        let long = variable(2000, period: 0.567, span: 1800), seasons = long.t.indices.filter { (long.t[$0] - 2_460_000).truncatingRemainder(dividingBy: 365.25) < 180 }
        let years = try XCTUnwrap(Periodogram(times: seasons.map { long.t[$0] }, values: seasons.map { long.y[$0] }, errors: nil, periods: 0.3...2))
        XCTAssertEqual(years.relation(1 / (own - 1 / 365.25), to: 0.567, day: 1), "−1/yr")
        XCTAssertNil(years.relation(1 / (own - 0.5 / 365.25), to: 0.567, day: 1))
        // The window, directly
        let sine = try XCTUnwrap(Periodogram(times: t, values: t.map { sin(2 * Double.pi * $0 / 0.567) }, errors: error, periods: 0.1...20))
        let expected = sine.expected(for: 0.567), start = t.min()!, w = error.map { 1 / ($0 * $0) }, total = w.reduce(0, +)
        for i in stride(from: 0, to: expected.count, by: 53) {
            let seen = [found.frequency(i) - own, found.frequency(i) + own].map { f -> Double in
                let angle = t.map { 2 * Double.pi * f * ($0 - start) }
                return pow(zip(angle, w).reduce(0) { $0 + cos($1.0) * $1.1 } / total, 2) + pow(zip(angle, w).reduce(0) { $0 + sin($1.0) * $1.1 } / total, 2)
            }
            XCTAssertEqual(expected[i], seen.max()!, accuracy: 0.05)
        }
        // Without gaps there are none
        let even = (0..<3000).map { Double($0) * 0.02 }, space = try XCTUnwrap(Periodogram(times: even, values: even.map { sin($0 * 5) }, errors: nil, periods: 0.1...20))
        XCTAssertTrue(space.aliases(of: 1.2566, day: 1).isEmpty)
        XCTAssertTrue(space.sampling(day: 1).isEmpty)
        // Nor in less than a day
        XCTAssertTrue(space.aliases(of: 1.2566, day: 86400).isEmpty)
        XCTAssertTrue(space.expected(for: 1000).allSatisfy { $0 == 0 })
    }

    func testFolding() throws {
        XCTAssertEqual(Periodogram.phases([10, 10.5, 12.25, 9.75, 8], period: 2, epoch: 10), [0, 0.25, 0.125, 0.875, 0])
        // Just before the epoch, where the difference is lost in rounding
        XCTAssertEqual(Periodogram.phases([-1e-20], period: 1, epoch: 0), [0])
        let phases = (0..<1000).map { Double($0) / 1000 }
        let medians = Periodogram.medians(phases: phases + [0.5, .nan], values: phases.map { $0 < 0.5 ? 1 : 2 } + [1e6, 3])
        XCTAssertEqual(medians.phases.count, 50)
        XCTAssertEqual(medians.values, (0..<50).map { $0 < 25 ? 1 : 2 })
        // Of times at equal steps, and at random
        XCTAssertEqual(try XCTUnwrap(Periodogram.usualRange(times: (0..<1000).map { Double($0) * 0.02 }, isDays: true)).lowerBound, 0.04, accuracy: 1e-6)
        let nights = variable(300, period: 1, span: 200).t
        XCTAssertLessThanOrEqual(try XCTUnwrap(Periodogram.usualRange(times: nights, isDays: true)).lowerBound, 0.1)
        XCTAssertNil(Periodogram.usualRange(times: [1, 2, 3], isDays: true))
    }

    // MARK: Spectra and light curves

    private func table(_ fptr: UnsafeMutablePointer<fitsfile>, _ columns: [(name: String, format: String, unit: String, values: [Double])],
                       rows: Int, name: String = "DATA", _ status: inout Int32) {
        func pointers(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] { strings.map { strdup($0) } }
        var names = pointers(columns.map(\.name)), formats = pointers(columns.map(\.format)), units = pointers(columns.map(\.unit))
        ffcrtb(fptr, BINARY_TBL, Int64(rows), Int32(columns.count), &names, &formats, &units, name, &status)
        for (i, column) in columns.enumerated() {
            var values = column.values
            ffpcld(fptr, Int32(i + 1), 1, 1, Int64(values.count), &values, &status)
        }
        for pointer in names + formats + units { free(pointer) }
    }

    private func plot(_ url: URL, hdu: Int = 0) throws -> Plot? {
        let file = try FITSFile(url: url)
        return file.plot(for: file.hdus[hdu])
    }

    private let flux = (0..<100).map { 1 + Double($0 % 7) }

    func testLinearAxis() throws {
        let url = try write { self.image($0, [100], self.flux, ["CRVAL1  = 5000.0", "CDELT1  = 2.0", "CRPIX1  = 11.0", "CUNIT1  = 'Angstrom'"], &$1) }
        let plot = try XCTUnwrap(self.plot(url))
        XCTAssertEqual(plot.series[0].x[10], 5000)
        XCTAssertEqual(plot.series[0].x[11], 5002)
        XCTAssertEqual(plot.series[0].y, flux)
        XCTAssertEqual(plot.xLabel, "Wavelength, Å")
        XCTAssertTrue(plot.notes.isEmpty)
    }

    func testLogarithmicAxes() throws {
        let iraf = try write("a.fits") { self.image($0, [100], self.flux, ["CRVAL1  = 3.6", "CD1_1   = 0.0001", "DC-FLAG = 1"], &$1) }
        XCTAssertEqual(try XCTUnwrap(self.plot(iraf)).series[0].x[99], pow(10, 3.6099), accuracy: 1e-6)

        let standard = try write("b.fits") { self.image($0, [100], self.flux, ["CTYPE1  = 'WAVE-LOG'", "CRVAL1  = 5000.0", "CDELT1  = 1.0"], &$1) }
        XCTAssertEqual(try XCTUnwrap(self.plot(standard)).series[0].x[50], 5000 * exp(50 / 5000.0), accuracy: 1e-6)

        let sdss = try write("c.fits") { self.image($0, [100, 5], (0..<5).flatMap { _ in self.flux }, ["COEFF0  = 3.58", "COEFF1  = 0.0001"], &$1) }
        let plot = try XCTUnwrap(self.plot(sdss))
        XCTAssertEqual(plot.series.count, 1)
        XCTAssertEqual(plot.series[0].x[0], pow(10, 3.58), accuracy: 1e-6)
    }

    func testNoAxis() throws {
        let url = try write { self.image($0, [100], self.flux, [], &$1) }
        let plot = try XCTUnwrap(self.plot(url))
        XCTAssertEqual(plot.xLabel, "Pixel")
        XCTAssertEqual(plot.series[0].x.first, 1)
    }

    func testRowsOfWavelengthAndFlux() throws {
        let wave = (0..<100).map { 4000 + Double($0) }
        let url = try write { self.image($0, [100, 3], wave + self.flux + self.flux, [], &$1) }
        let plot = try XCTUnwrap(self.plot(url))
        XCTAssertEqual(plot.series[0].x, wave)
        XCTAssertEqual(plot.series[0].error, flux)
    }

    func testMultispec() throws {
        // The second order is a Chebyshev polynomial from 6000 to 6200, its text split between records inside a word
        let text = "wtype=multispec spec1 = \"1 1 0 5000. 2. 100 0. 1. 2.\" spec2 = \"2 2 2 6000. 2. 100 0. 1. 2. 1. 0. 1 2 1. 100. 6100. 100.\""
        let characters = Array(text)
        let cards = stride(from: 0, to: characters.count, by: 68).enumerated().map { i, start -> String in
            let part = String(characters[start..<min(start + 68, characters.count)])
            return String(format: "WAT2_%03d= '", i + 1) + part + "'"
        }
        let url = try write {
            self.image($0, [100, 2], self.flux + self.flux, ["CTYPE1  = 'MULTISPE'", "WAT1_001= 'wtype=multispec label=Wavelength units=angstroms'"] + cards, &$1)
        }
        let plot = try XCTUnwrap(self.plot(url))
        XCTAssertEqual(plot.series.count, 2)
        XCTAssertEqual(plot.series[0].x[1], 5002)
        XCTAssertEqual(plot.series[1].x[0], 6000, accuracy: 1e-6)
        XCTAssertEqual(plot.series[1].x[99], 6200, accuracy: 1e-6)
        XCTAssertEqual(plot.xLabel, "Wavelength, Å")
    }

    func testCompanionWavelengths() throws {
        let wave = (0..<100).map { 4000 + Double($0 * $0) }
        let url = try write {
            self.image($0, [], [], [], &$1)
            self.image($0, [100], wave, ["EXTNAME = 'B_WAVELENGTH'"], &$1)
            self.image($0, [100], self.flux, ["EXTNAME = 'B_FLUX'"], &$1)
        }
        XCTAssertEqual(try XCTUnwrap(self.plot(url, hdu: 2)).series[0].x, wave)
    }

    func testAxisInversion() throws {
        for cards in [["CTYPE1  = 'WAVE'", "CRVAL1  = 4000.0"], ["CTYPE1  = 'WAVE-LOG'", "CRVAL1  = 4000.0"], ["DC-FLAG = 1", "CRVAL1  = 3.6", "CDELT1  = 0.001"]] {
            let url = try write(UUID().uuidString) { self.image($0, [100], self.flux, ["CRPIX1  = 5.0"] + (cards.count < 3 ? ["CDELT1  = 2.0"] : []) + cards, &$1) }
            let axis = try XCTUnwrap(SpectralAxis(FITSFile(url: url).hdus[0].header, axis: 1))
            XCTAssertEqual(axis.pixel(value: axis.value(pixel: 42)), 42, accuracy: 1e-6)
        }
    }

    func testTwoDimensionalSpectra() throws {
        let pixels = [Double](repeating: 1, count: 12_000)
        let wave = ["CTYPE1  = 'wave'", "CRVAL1  = 3317.0", "CDELT1  = 1.2", "CRPIX1  = 1.0", "CTYPE2  = 'Y'", "CRVAL2  = 0.0", "CDELT2  = 0.5", "CRPIX2  = 51.0"]
        let url = try write {
            self.image($0, [120, 100], pixels, wave, &$1)
            self.image($0, [120, 100], pixels, ["EXTNAME = 'ERR'"], &$1)
            self.image($0, [100, 120], pixels, ["EXTNAME = 'OTHER'"], &$1)
            self.image($0, [100, 120], pixels, ["CTYPE2  = 'WAVE'", "CRVAL2  = 1.5", "CDELT2  = -0.001", "CUNIT2  = 'um'"], &$1)
            self.image($0, [120, 100], pixels, ["CRVAL1  = 4000.0", "CDELT1  = 1.0"], &$1)
            self.image($0, [120, 100], pixels, ["COEFF0  = 3.5", "COEFF1  = 0.0001"], &$1)
        }
        let file = try FITSFile(url: url), found = file.hdus.map { SpectralAxis.ofImage($0, primary: file.hdus[0]) }
        let axis = try XCTUnwrap(found[0])
        XCTAssertTrue(axis.isHorizontal)
        XCTAssertEqual(axis.axis.title, "Wavelength, Å")
        XCTAssertEqual(axis.axis.value(pixel: 11), 3329, accuracy: 1e-9)
        // The errors have the size of the spectrum
        XCTAssertEqual(found[1]?.axis.value(pixel: 11) ?? 0, 3329, accuracy: 1e-9)
        XCTAssertEqual(found[1]?.slit?.value(pixel: 53) ?? 0, 1, accuracy: 1e-9)
        XCTAssertNil(found[2])
        let vertical = try XCTUnwrap(found[3])
        XCTAssertFalse(vertical.isHorizontal)
        XCTAssertNil(vertical.slit)
        XCTAssertEqual(vertical.axis.title, "Wavelength, µm")
        // It may be anything
        XCTAssertNil(found[4])
        // Its own axis, and not that of the first one
        XCTAssertEqual(found[5]?.axis.value(pixel: 11) ?? 0, pow(10, 3.501), accuracy: 1e-6)
        // It is still an image
        XCTAssertNil(file.plot(for: file.hdus[0]))
    }

    func testImagesAreNotSpectra() throws {
        let url = try write { self.image($0, [100, 100], (0..<10_000).map(Double.init), ["CTYPE1  = 'RA---TAN'", "CRVAL1  = 10.0", "CDELT1  = 0.1"], &$1) }
        XCTAssertNil(try plot(url))
    }

    func testTableColumns() throws {
        let logs = (0..<100).map { 3.6 + Double($0) * 1e-4 }
        let url = try write {
            self.table($0, [("flux", "E", "", self.flux), ("loglam", "D", "", logs), ("ivar", "E", "", [0] + [Double](repeating: 4, count: 99))], rows: 100, &$1)
        }
        let series = try XCTUnwrap(self.plot(url, hdu: 1)).series[0]
        XCTAssertEqual(series.x[0], pow(10, 3.6), accuracy: 1e-6)
        XCTAssertEqual(series.error?[1], 0.5)
        XCTAssertEqual(series.error?[0].isNaN, true)
    }

    func testTableOfArrays() throws {
        let wave = (0..<100).map { 300 + Double($0) }
        let url = try write {
            self.table($0, [("WAVE", "100D", "nm", wave + wave), ("FLUX", "100D", "", self.flux + self.flux), ("ERR", "100D", "", self.flux + self.flux)], rows: 2, &$1)
        }
        let plot = try XCTUnwrap(self.plot(url, hdu: 1))
        XCTAssertEqual(plot.series.count, 2)
        XCTAssertEqual(plot.series[1].x, wave)
        XCTAssertEqual(plot.series[1].error, flux)
        XCTAssertEqual(plot.xLabel, "Wavelength, nm")
    }

    func testXRayAndLightCurve() throws {
        let index = (0..<100).map(Double.init)
        let url = try write {
            self.table($0, [("CHANNEL", "J", "", index), ("COUNTS", "J", "count", self.flux)], rows: 100, name: "SPECTRUM", &$1)
            self.table($0, [("TIME", "D", "s", index), ("RATE", "E", "", self.flux)], rows: 100, name: "RATE", &$1)
            self.table($0, [("RA", "D", "deg", index), ("FLUX", "E", "", self.flux)], rows: 100, name: "CATALOG", &$1)
        }
        XCTAssertEqual(try plot(url, hdu: 1)?.kind, "X-ray spectrum")
        XCTAssertEqual(try plot(url, hdu: 2)?.kind, "Light curve")
        XCTAssertNil(try plot(url, hdu: 3))
    }

    func testQualityFlags() throws {
        let time = (0..<100).map(Double.init)
        let flags = time.map { $0 < 10 ? 8.0 : 0 }, values = zip(flux, flags).map { $1 > 0 ? 1000 : $0 }
        let url = try write {
            self.table($0, [("TIME", "D", "d", time), ("FLUX", "E", "", values), ("QUALITY", "J", "", flags)], rows: 100, &$1)
            self.table($0, [("TIME", "D", "d", time), ("FLUX", "E", "", values), ("QUALITY", "J", "", flags.map { 8 - $0 })], rows: 100, &$1)
        }
        let plot = try XCTUnwrap(self.plot(url, hdu: 1))
        XCTAssertEqual(plot.series.map(\.isFlagged), [true, false])
        XCTAssertEqual(plot.series.map(\.x.count), [10, 90])
        // Mostly non-zero: not flags of bad data
        XCTAssertEqual(try self.plot(url, hdu: 2)?.series.count, 1)
    }

    /// The light curves of TESS by different pipelines, with their own names of everything.
    func testPipelines() throws {
        let time = (0..<100).map { 1500 + Double($0) }, ones = time.map { _ in 1.0 }, twos = time.map { _ in 2.0 }, fours = time.map { _ in 4.0 }
        // Pointing to the Earth, stray light, and nothing
        let flags = (0..<100).map { $0 < 10 ? 8.0 : $0 < 30 ? 4096 : 0 }, empty = ""
        let url = try write { file, status in
            func add(_ columns: [(String, String, String, [Double])], mission: String? = "TESS", sector: Double? = nil) {
                self.table(file, columns, rows: 100, &status)
                if let mission { ffpkys(file, "TELESCOP", mission, nil, &status) }
                if let sector { ffpkys(file, "ORIGIN", "MIT/QLP", nil, &status); ffpkyd(file, "SECTOR", sector, 3, nil, &status) }
            }
            add([("TIME", "D", empty, time), ("RAW_FLUX", "E", empty, twos), ("CORR_FLUX", "E", empty, fours), ("FLUX_ERR", "E", empty, ones), ("QUALITY", "J", empty, flags), ("FLUX_BKG", "E", empty, ones)])
            add([("TIME", "D", "BTJD, d", time), ("PSF_FLUX_RAW", "D", "e-/s", ones), ("PSF_FLUX_COR", "D", "e-/s", twos), ("DQUALITY", "I", empty, flags)])
            add([("time", "D", empty, time), ("psf_flux", "D", empty, ones), ("cal_psf_flux", "D", empty, twos), ("TESS_flags", "J", empty, flags), ("TGLC_flags", "J", empty, flags.map { 1 - min($0, 1) })])
            add([("TMID_BJD", "D", empty, time.map { $0 + 2_457_000 }), ("IRM1", "D", empty, ones), ("IRE1", "D", empty, fours), ("TFA1", "D", empty, twos)])
            add([("TIME", "D", empty, time), ("LC_INIT", "D", empty, ones), ("LC_INIT_ERR", "D", empty, twos), ("MODEL_INIT", "D", empty, ones)])
            add([("TIME", "D", "d", time), ("FLUX", "D", empty, ones), ("QUALITY", "J", empty, flags)], mission: nil)
            // Of Kepler, where 4096 is something else, and the times are from another date
            add([("TIME", "D", empty, time), ("PDCSAP_FLUX", "D", empty, ones), ("SAP_QUALITY", "J", empty, flags.map { $0 * 4 })], mission: "Kepler")
            // Of QLP, with a flag of its own that is another one later
            for sector in [55.0, 56] { add([("TIME", "D", "d", time), ("SAP_FLUX", "E", empty, ones), ("QUALITY", "J", empty, (0..<100).map { $0 < 10 ? 4096 : $0 < 30 ? 1_073_741_824 : 0 })], sector: sector) }
        }
        let file = try FITSFile(url: url), plots = try (1...7).map { try XCTUnwrap(file.plot(for: file.hdus[$0])) }
        XCTAssertEqual(plots.map(\.flagLevel), [.severe, .severe, .severe, nil, nil, .all, .severe])
        XCTAssertEqual(plots.map(\.brightness), ["corr_flux", "psf_flux_cor", "cal_psf_flux", "tfa1", "lc_init", "flux", "pdcsap_flux"])
        XCTAssertEqual(plots.map { $0.series.last?.error?.first }, [2, nil, nil, 4, 2, nil, nil])
        XCTAssertEqual(file.plot(for: file.hdus[1], brightness: "raw_flux")?.series.last?.error?.first, 1)
        XCTAssertEqual(plots.map(\.invertedY), [false, false, false, true, false, false, false])
        XCTAssertEqual(plots.map { $0.invertedY ? nil : $0.dates?.text(1500) }, ["2019-01-16 12:00:00", "2019-01-16 12:00:00", "2019-01-16 12:00:00", nil, "2019-01-16 12:00:00", nil, "2013-02-09 12:00:00"])
        XCTAssertEqual(plots[3].dates?.text(2_458_500), "2019-01-16 12:00:00")
        XCTAssertEqual(plots.map(\.timeUnit), ["d", "d", "d", "d", "d", "d", "d"])
        // The same times, whatever they are called and counted from
        XCTAssertEqual(plots[1].converted(to: plots[0])?.series.last?.x.last, 1599)
        XCTAssertEqual(plots[6].converted(to: plots[0])?.series.last?.x.last, 1599 - 2167)
        // Not those that may be of another clock
        XCTAssertNil(plots[5].converted(to: plots[1]))

        func flagged(_ hdu: Int, _ level: FlagLevel) -> Int? { file.plot(for: file.hdus[hdu], flags: level).map { $0.series.filter(\.isFlagged).reduce(0) { $0 + $1.x.count } } }
        XCTAssertEqual(FlagLevel.allCases.map { flagged(1, $0) }, [30, 10, 0])
        XCTAssertEqual(FlagLevel.allCases.map { flagged(2, $0) }, [30, 10, 0])
        // Those of the pipeline too, which are most of them here and so mean nothing
        XCTAssertEqual(FlagLevel.allCases.map { flagged(3, $0) }, [0, 10, 0])
        // What the flags mean is not known
        XCTAssertEqual(FlagLevel.allCases.map { flagged(6, $0) }, [30, 30, 0])
        XCTAssertEqual(FlagLevel.allCases.map { flagged(7, $0) }, [30, 30, 0])
        XCTAssertEqual(flagged(8, .severe), 10)
        XCTAssertEqual(flagged(9, .severe), 20)
        XCTAssertEqual((1...7).map { FITSFile.flagLevels(of: file.hdus[$0], primary: file.hdus[0]).count }, [3, 3, 3, 0, 0, 2, 3])
    }

    /// A transit search of SPOC: a dip of 1 % for 0.1 d every 2 d from 1500.5, with a gap.
    func testTransits() throws {
        let times = (0..<1000).map { 1500 + Double($0) / 100 + ($0 >= 500 ? 20 : 0) }
        let model = times.map { abs(($0 - 1500.5).remainder(dividingBy: 2)) < 0.0501 ? -0.01 : 0 }
        let url = try write { file, status in
            self.image(file, [0], [], [], &status)
            self.table(file, [("TIME", "D", "BJD - 2457000, days", times), ("LC_INIT", "E", "dimensionless", model.enumerated().map { $0.offset == 7 ? .nan : $0.element + 0.001 }), ("MODEL_INIT", "E", "dimensionless", model),
                              ("LC_WHITE", "E", "", model), ("MODEL_WHITE", "E", "", model)], rows: 1000, name: "TCE_1", &status)
            for card in ["TELESCOP= 'TESS'", "SECTORS = '0000001000000000000000000000000011100'", "TESSMAG = 10.05599976", "TEFF    = 6776.0", "TPERIOD = 2.0", "TEPOCH  = 1500.5", "TDUR    = 2.4", "TDEPTH  = 10000.0", "TSNR    = 55.5", "NTRANS  = 5"] { ffprec(file, card, &status) }
        }
        let file = try FITSFile(url: url), plot = try XCTUnwrap(file.plot(for: file.hdus[1])), transit = try XCTUnwrap(plot.transit)
        XCTAssertEqual(plot.brightness, "lc_init")
        XCTAssertEqual([transit.period, transit.epoch], [2, 1500.5])
        XCTAssertEqual(try XCTUnwrap(transit.duration), 0.1, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(transit.depth), 0.01, accuracy: 1e-12)
        let line = try XCTUnwrap(transit.model)
        // Without the point that is not there, and broken at the gap
        XCTAssertEqual(line.x.count, 1000)
        XCTAssertEqual(line.y.filter(\.isNaN).count, 1)
        XCTAssertEqual(try XCTUnwrap(transit.shape.x.first), -0.05, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(transit.shape.x.last), 0.05, accuracy: 1e-6)
        let folded = try XCTUnwrap(transit.folded(middle: 0.25, over: -0.6...1.6))
        XCTAssertEqual(folded.x, folded.x.sorted())
        XCTAssertEqual([folded.x.first, folded.x.last, folded.y.first, folded.y.last], [-0.6, 1.6, 0, 0])
        XCTAssertEqual(folded.x.filter { abs($0 - 0.25) < 0.03 }.count, transit.shape.x.count)
        // In the middle of one at the end of the range
        XCTAssertNotEqual(transit.folded(middle: -0.6, over: -0.6...1.6)?.y.first, 0)
        XCTAssertTrue(try XCTUnwrap(file.plot(for: file.hdus[1], brightness: "lc_white")?.transit).shape.x.isEmpty)

        let rows = Dictionary(uniqueKeysWithValues: Overview.rows(of: file.hdus[1], primary: file.hdus[0]).map { ($0.title, $0.value) })
        XCTAssertEqual(["Sectors", "Magnitude", "Star", "Transits", "Epoch", "Depth", "Duration"].map { rows[$0] }, ["6, 32–34", "10.056", "6776 K", "5, every 2 d", "1500.50000", "1 %", "2.4 h"])
    }

    func testColumnHistogram() throws {
        func histogram(_ values: [Double], rows: [Int]? = nil, withAll: Bool = false, range: ClosedRange<Double>? = nil, count: Int? = nil, integers: Bool = false, log: Bool = false) -> ColumnHistogram? {
            ColumnHistogram(values, rows: rows, withAll: withAll, range: range, count: count, isOfIntegers: integers, isLogarithmic: log)
        }
        // By numpy.histogram, with the bins "auto" and given ones
        let values = (0..<500).map { i -> Double in Double((i * 7919) % 1000) / 100 + Double((i * i) % 37) / 10 }
        let usual = try XCTUnwrap(histogram(values + [.nan, .infinity]))
        XCTAssertEqual(usual.counts, [27, 40, 71, 27, 40, 53, 132, 67, 34, 9])
        XCTAssertEqual(usual.bins.edges[1], 1.329, accuracy: 1e-12)
        XCTAssertEqual([usual.total, usual.undefined, usual.outside], [500, 2, 0])
        XCTAssertEqual(histogram(values, range: 2...9, count: 7)?.counts, [65, 46, 19, 22, 51, 28, 113])
        XCTAssertEqual(HistogramBins(Array(values[..<12]))?.count, 5)
        let logarithmic = try XCTUnwrap(histogram(values, count: 8, log: true))
        XCTAssertEqual(Array(logarithmic.counts[1..<7]), [2, 5, 4, 13, 61, 91])
        XCTAssertEqual([logarithmic.total, logarithmic.outside], [499, 1])

        // Whole numbers: each has a bin, or as many of them are in each
        let whole = (0..<1000).map { Double($0 % 10) }
        let single = try XCTUnwrap(histogram(whole, integers: true))
        XCTAssertEqual(single.bins.edges, (0...10).map { Double($0) - 0.5 })
        XCTAssertEqual(single.counts, [Int](repeating: 100, count: 10))
        XCTAssertEqual(histogram((0..<100).map(Double.init), count: 30, integers: true)?.counts, [Int](repeating: 4, count: 25))
        XCTAssertEqual(histogram(whole, range: 2.2...5.9, integers: true)?.bins.edges, [2.5, 3.5, 4.5, 5.5])
        let few = try XCTUnwrap(HistogramBins([1, 2, 3, 1000], count: 30, isOfIntegers: true, isLogarithmic: true))
        XCTAssertEqual(Array(few.edges.prefix(3)), [0.5, 1.5, 2.5])
        XCTAssertTrue(few.edges.allSatisfy { $0 - $0.rounded(.down) == 0.5 })
        // Scaled ones are not such
        XCTAssertEqual(HistogramBins([0.25, 0.5, 1], isOfIntegers: true)?.isOfIntegers, false)

        // A filter, with the same bins for all of the rows
        let part = try XCTUnwrap(histogram(whole, rows: [1, 2, 11], withAll: true, integers: true))
        XCTAssertEqual(part.counts, [0, 2, 1, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(part.all, single.counts)

        // Whatever there is
        XCTAssertNil(histogram([]))
        XCTAssertNil(histogram([.nan]))
        XCTAssertNil(histogram([-1, 0], log: true))
        XCTAssertNil(histogram([1, 2], range: 5...6))
        XCTAssertEqual(histogram([3, 3, 3])?.counts, [3])
        XCTAssertEqual(histogram([1e18, 1e18], integers: true)?.counts, [2])
        XCTAssertEqual(histogram([1, 1.0000000000000002], count: 100)?.total, 2)
        XCTAssertNil(histogram([-1.7e308, 1.7e308]))
        let far = try XCTUnwrap(histogram((0..<1000).map { Double($0 % 100) } + [1e12]))
        XCTAssertLessThanOrEqual(far.bins.count, 300)
        XCTAssertEqual(far.total, 1001)
    }

    func testRangeFilters() throws {
        func real(_ range: ClosedRange<Double>, _ name: String = "MAG") -> String? { RangeFilter.condition(name, in: range, isOfIntegers: false) }
        XCTAssertEqual(real(17.512345...18.498765), "MAG >= 17.512 && MAG <= 18.499")
        XCTAssertEqual(real(-123456.7...98765.4), "MAG >= -123000 && MAG <= 98800")
        XCTAssertEqual(real(0.0123456...98765.4), "MAG >= 0.0123 && MAG <= 98800")
        XCTAssertEqual(real(0...0.5), "MAG >= 0.0 && MAG <= 0.500")
        XCTAssertEqual(real(1...2, "B-V"), "$B-V$ >= 1.00 && $B-V$ <= 2.00")
        XCTAssertEqual(RangeFilter.condition("N", in: 2.3...5.9, isOfIntegers: true), "N >= 3 && N <= 5")
        XCTAssertEqual(RangeFilter.condition("N", in: 2.3...3.9, isOfIntegers: true), "N == 3")
        XCTAssertNil(RangeFilter.condition("N", in: 2.3...2.9, isOfIntegers: true))
        XCTAssertEqual(RangeFilter.adding("A > 1", to: "", insteadOf: nil), "A > 1")
        XCTAssertEqual(RangeFilter.adding("A > 1", to: "B > 2 || C", insteadOf: nil), "(B > 2 || C) && A > 1")
        XCTAssertEqual(RangeFilter.adding("A > 3", to: "B > 2 && A > 1 && C", insteadOf: "A > 1"), "B > 2 && A > 3 && C")
        XCTAssertEqual(RangeFilter.adding("A > 3", to: "A > 15", insteadOf: "A > 1"), "A > 15 && A > 3")
        XCTAssertEqual(RangeFilter.adding("A > 3", to: "BA > 1", insteadOf: "A > 1"), "BA > 1 && A > 3")

        // All of it is understood by CFITSIO
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try "B-V,T,a.b,N\n0.5,1.5,-3.5,1\n1.5,2.5,1e6,2\n2.5,3.5,2e6,3\n".write(to: url, atomically: true, encoding: .utf8)
        let file = try FITSFile(url: url), table = try XCTUnwrap(file.hdus.first { if case .table = $0.content { return true } else { return false } })
        for (name, range) in [("B-V", 1.0...2), ("T", 2...3), ("a.b", 0...1.5e6), ("N", 1.5...2.5)] as [(String, ClosedRange<Double>)] {
            let condition = try XCTUnwrap(RangeFilter.condition(name, in: range, isOfIntegers: name == "N"))
            XCTAssertEqual(try file.rows(of: table, matching: condition), [false, true, false], condition)
        }
    }

    func testTextHistograms() throws {
        let values = TextValues(["b", "a", "", "b", "c", "a10", "a2", "b", "a"])
        let usual = values.ranked(rows: nil, byName: false)
        XCTAssertEqual(usual.names, ["b", "a", "c", "a10", "a2"])
        XCTAssertEqual(usual.values.map { $0.isNaN ? -1 : $0 }, [0, 1, -1, 0, 2, 3, 4, 0, 1])
        XCTAssertEqual(values.ranked(rows: nil, byName: true).names, ["a", "a2", "a10", "b", "c"])
        // Only those that the rows have
        XCTAssertEqual(values.ranked(rows: [1, 2, 4, 8], byName: false).names, ["a", "c"])
        XCTAssertNil(TextValues([""]).ranked(rows: nil, byName: false).range)
        let many = TextValues((0..<200).map { "\($0 < 100 ? 0 : $0)" }).ranked(rows: nil, byName: false)
        XCTAssertEqual([many.names.count, many.count], [50, 101])
        let histogram = try XCTUnwrap(ColumnHistogram(many.values, rows: nil, withAll: false, range: many.range, count: many.names.count, isOfIntegers: true, isLogarithmic: false))
        XCTAssertEqual(histogram.counts, [100] + [Int](repeating: 1, count: 49))
        XCTAssertEqual(histogram.outside, 51)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try "CLASS,T,OK,N\nSTAR,it's,true,1\nRR Lyr,b,false,2\n,\"6\"\"\",true,3\nSTAR,b,true,4\n".write(to: url, atomically: true, encoding: .utf8)
        let file = try FITSFile(url: url)
        guard let table = file.hdus.last, case .table(_, let columns) = table.content else { return XCTFail() }
        func rows(_ i: Int, _ values: [String]) throws -> [Bool] { try file.rows(of: table, matching: try XCTUnwrap(RangeFilter.condition(columns[i], isAnyOf: values))) }
        XCTAssertEqual(columns.map(\.hasHistogram), [true, true, true, true])
        XCTAssertEqual(try file.readTextValues(columns[0], of: table).ranked(rows: nil, byName: false).names, ["STAR", "RR Lyr"])
        XCTAssertEqual(RangeFilter.condition(columns[0], isAnyOf: ["STAR", "RR Lyr"]), "(CLASS == 'STAR' || CLASS == 'RR Lyr')")
        XCTAssertEqual(try rows(0, ["STAR"]), [true, false, false, true])
        XCTAssertEqual(try rows(0, ["STAR", "RR Lyr"]), [true, true, false, true])
        XCTAssertEqual(try rows(1, ["it's"]), [true, false, false, false])
        XCTAssertEqual(try rows(1, ["6\""]), [false, false, true, false])
        XCTAssertNil(RangeFilter.condition(columns[1], isAnyOf: ["'\""]))
        if columns[2].isText == false {
            XCTAssertEqual(try file.readTextValues(columns[2], of: table).ranked(rows: nil, byName: false).names, ["T", "F"])
            XCTAssertEqual(try rows(2, ["F"]), [false, true, false, false])
        }
        XCTAssertEqual(RangeFilter.adding("N > 1", to: "(A == 'x' || B)", insteadOf: nil), "(A == 'x' || B) && N > 1")
        XCTAssertEqual(RangeFilter.adding("N > 1", to: "A == '||'", insteadOf: nil), "A == '||' && N > 1")
        XCTAssertEqual(RangeFilter.adding("N > 1", to: "(A) || B", insteadOf: nil), "((A) || B) && N > 1")
    }

    func testFreeNames() {
        XCTAssertEqual(FileNames.free(["a.fits", "b.fits", "A.fits", "a 2.fits", "c", "c"]) { ["b.fits", "b 2.fits"].contains($0) }, ["a.fits", "b 3.fits", "A 2.fits", "a 2 2.fits", "c", "c 2"])
    }

    func testSavingFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("saved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try write {
            self.image($0, [0], [], ["OBJECT  = 'M 51'"], &$1)
            self.table($0, [("TIME", "D", "d", [1, 2, 3]), ("FLUX", "2E", "", [1, 2, 3, 4, 5, 6])], rows: 3, name: "PIXELS", &$1)
            self.image($0, [2, 2], [1, 2, 3, 4], [], &$1)
        }
        let bytes = try Data(contentsOf: url), new = folder.appendingPathComponent("new.fits")
        // From the disk, and from the memory over it
        let file = try FITSFile(url: url)
        try file.save(to: new)
        XCTAssertEqual(try Data(contentsOf: new), bytes)
        let came = try XCTUnwrap(MAST.read(bytes, name: "came.fits").first)
        _ = try came.readPlane(came.hdus[2], maxSize: 10)
        try came.save(to: new)
        XCTAssertEqual(try Data(contentsOf: new), bytes)
        XCTAssertThrowsError(try file.save(to: url))
        XCTAssertEqual(try Data(contentsOf: url), bytes)

        // Compressed, and of another format
        let packed = folder.appendingPathComponent("packed.fits.gz"), tool = Process()
        (tool.executableURL, tool.arguments) = (URL(fileURLWithPath: "/usr/bin/gzip"), ["-k", new.path])
        try tool.run()
        tool.waitUntilExit()
        try FileManager.default.moveItem(at: folder.appendingPathComponent("new.fits.gz"), to: packed)
        try FITSFile(url: packed).save(to: new)
        XCTAssertEqual(try Data(contentsOf: new), bytes)
        let text = folder.appendingPathComponent("some.csv")
        try "a,b\n1,x\n2,yy\n".write(to: text, atomically: true, encoding: .utf8)
        let table = try FITSFile(url: text)
        try table.save(to: new)
        let read = try FITSFile(url: new)
        XCTAssertFalse(read.isConverted)
        XCTAssertEqual(read.hdus.map(\.header.cards.count), table.hdus.map(\.header.cards.count))
        guard case .table(let count, let columns) = read.hdus[1].content else { return XCTFail() }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(columns.map(\.name), ["a", "b"])
        XCTAssertEqual(read.cellText(columns[1], of: read.hdus[1], row: 1), "yy")
        // The file is still good to be used after it
        XCTAssertEqual(try table.readColumn(columns[0], of: table.hdus[1], count: 2), [1, 2])
    }

    func testExposure() {
        func exposure(_ cards: String...) -> String? {
            let hdu = FITSHDU(index: 0, header: FITSHeader(cards: cards.map { FITSCard($0) }), content: .image(axes: [], bitpix: 8))
            return Overview.rows(of: hdu, primary: hdu).first { $0.title == "Exposure" }?.value
        }
        XCTAssertEqual(exposure("EXPOSURE=   0.0018333333333333 / [d] time on source"), "158.4 s")
        XCTAssertEqual(exposure("EXPOSURE=               17.25 / [d] time on source"), "17.25 d")
        XCTAssertEqual(exposure("EXPTIME =                 200 / [s] time on source", "EXPOSURE=               17.25 / [d] time on source"), "200 s")
        XCTAssertEqual(exposure("EXPTIME =                  30"), "30 s")
    }

    /// Pixels around a star in the cells of a table: 6 by 5 of them, 40 times, over a background that changes.
    func testPixelFile() throws {
        let times = (0..<40).map { 1500 + Double($0) / 48 }, flags = (0..<40).map { $0 == 3 ? 4.0 : 0 }
        func light(_ x: Int, _ y: Int, _ row: Int) -> Double {
            let level = Double(10 + row) + Double((x * 7 + y * 3) % 5) * 0.1
            // The star, and a brighter neighbour with a gap between them
            return level + (row == 20 ? 2 : 1) * ([[2, 2]: 100.0, [2, 3]: 40, [3, 2]: 30, [1, 2]: 20][[x, y]] ?? 0) + ([[5, 4]: 300.0, [5, 3]: 50][[x, y]] ?? 0)
        }
        let flux = (0..<40).flatMap { row in (0..<5).flatMap { y in (0..<6).map { x in row == 7 ? .nan : light(x, y, row) } } }
        let url = try write { file, status in
            self.image(file, [0], [], [], &status)
            self.table(file, [("TIME", "D", "BJD - 2457000, days", times), ("FLUX", "30E", "e-/s", flux), ("FLUX_ERR", "30E", "e-/s", flux.map { _ in 2 }), ("QUALITY", "J", "", flags)], rows: 40, name: "PIXELS", &status)
            for card in ["TDIM2   = '(6,5)'", "1CTYP2  = 'RA---TAN'", "2CTYP2  = 'DEC--TAN'", "1CRPX2  = 3.0", "2CRPX2  = 3.0", "1CRVL2  = 150.0", "2CRVL2  = 20.0", "1CUNI2  = 'deg'", "2CUNI2  = 'deg'", "1CDLT2  = -0.006", "2CDLT2  = 0.006",
                         "1CRPX3  = 99.0", "1CRV2P  = 99", "TELESCOP= 'TESS'", "SECTOR  = 12", "RADESYS = 'ICRS'", "RA_OBJ  = 150.0", "DEC_OBJ = 20.0"] { ffprec(file, card, &status) }
            self.table(file, [("TIME", "D", "d", times), ("FLUX", "30E", "", flux)], rows: 40, name: "LISTS", &status)
        }
        let file = try FITSFile(url: url)
        XCTAssertNil(PixelFile(file.hdus[2], primary: file.hdus[0]))
        let pixels = try XCTUnwrap(PixelFile(file.hdus[1], primary: file.hdus[0]))
        XCTAssertEqual([pixels.width, pixels.height, pixels.count], [6, 5, 40])
        XCTAssertFalse(pixels.isBackgroundSubtracted)
        XCTAssertEqual(pixels.image.header.double("CRPIX1"), 3)
        XCTAssertNil(pixels.image.header.string("TDIM2"))
        let sky = try XCTUnwrap(SkyCoordinates(pixels.image.header)?.position(x: 3, y: 3))
        XCTAssertEqual(pixels.target.x, 2.5, accuracy: 1e-6)
        XCTAssertTrue(pixels.isTargetKnown)
        // Next to a brighter star, it is still of its own one if the position is known
        let pair: [Double] = [0, 0, 0, 0, 0, 0,  0, 9, 9, 30, 9, 0,  0, 40, 20, 100, 30, 0,  0, 9, 5, 30, 9, 0,  0, 0, 1, 0, 0, 0]
        let own = PixelFile.aperture(pair, width: 6, height: 5, around: (1.6, 2.5), reach: 0.75), other = PixelFile.aperture(pair, width: 6, height: 5, around: (2.4, 2.5), reach: 1.6)
        XCTAssertTrue(own[13] && !own[15])
        XCTAssertTrue(other[15] && !other[13])
        XCTAssertEqual(sky.longitude, 150, accuracy: 1e-9)

        // As any other image
        XCTAssertEqual(try file.readPlane(pixels.image, maxSize: 100, plane: 9).pixels.map(Double.init), (0..<30).map { light($0 % 6, $0 / 6, 9) }.map { Double(Float($0)) })
        XCTAssertEqual(try file.readTile(pixels.image, plane: 9, x: 2, y: 1, width: 3, height: 2, binning: 1), [(2, 1), (3, 1), (4, 1), (2, 2), (3, 2), (4, 2)].map { Float(light($0.0, $0.1, 9)) })
        XCTAssertEqual(try file.readPixel(pixels.image, plane: 20, x: 2, y: 3), Double(Float(light(2, 3, 20))))
        XCTAssertEqual(file.graphKind(of: file.hdus[0]), nil)
        // And the usual ones are read as before after it
        XCTAssertEqual(try file.readColumn(pixels.time, of: file.hdus[1], count: 2), Array(times.prefix(2)))

        let frames = try file.readFrames(pixels)
        XCTAssertEqual(frames.isBad.indices.filter { frames.isBad[$0] }, [3])
        XCTAssertEqual(frames.best, 20)
        XCTAssertNil(frames.pipeline)
        // Without the neighbour
        XCTAssertEqual(frames.automatic.indices.filter { frames.automatic[$0] }, [13, 14, 15, 20])
        let curve = try file.readCurve(pixels, frames, pixels: frames.automatic, sky: frames.sky, background: .uniform)
        XCTAssertEqual(curve.flux[5], 190, accuracy: 1)
        XCTAssertEqual(curve.flux[30], 190, accuracy: 1)
        XCTAssertEqual(curve.flux[20], 380, accuracy: 1)
        XCTAssertTrue(curve.flux[7].isNaN)
        XCTAssertEqual(curve.errors?[5], 4)
        XCTAssertEqual(try file.readCurve(pixels, frames, pixels: frames.automatic, sky: frames.sky, background: .none).flux[30], 190 + 4 * 40, accuracy: 2)
        XCTAssertThrowsError(try file.readCurve(pixels, frames, pixels: frames.automatic.map { _ in false }, sky: frames.sky, background: .uniform))
        XCTAssertThrowsError(try file.readCurve(pixels, frames, pixels: frames.automatic, sky: frames.automatic, background: .gradient))
        XCTAssertEqual(try file.readCurve(pixels, frames, pixels: frames.automatic, sky: frames.sky, background: .gradient).flux[30], 190, accuracy: 1)
        // A plane, with a star and a moving one in it
        let xs = (0..<100).map { Double($0 % 10) - 2 }, ys = (0..<100).map { Double($0 / 10) - 7 }
        var slope = zip(xs, ys).map { 5 + 0.5 * $0 - 0.25 * $1 }
        (slope[42], slope[43], slope[3]) = (900, 200, .nan)
        XCTAssertEqual(PixelFile.level(slope, xs, ys, isPlane: true), 5, accuracy: 1e-9)
        XCTAssertGreaterThan(PixelFile.level(slope, xs, ys, isPlane: false), 6)
        // A line is not enough for it
        XCTAssertEqual(PixelFile.level(Array(slope[20..<30]), Array(xs[20..<30]), Array(ys[20..<30]), isPlane: true), 7.5, accuracy: 1e-9)
        XCTAssertTrue(PixelFile.level([.nan], [0], [0], isPlane: true).isNaN)

        let made = try curve.table(name: "curve"), plot = try XCTUnwrap(made.plot(for: made.hdus[1]))
        XCTAssertTrue(plot.isLightCurve)
        XCTAssertEqual(plot.flagLevel, .severe)
        XCTAssertEqual(plot.series.map(\.x.count), [1, 38])
        XCTAssertEqual(plot.telescope, "TESS")
        XCTAssertEqual(plot.dates?.text(1500), "2019-01-16 12:00:00")
    }

    func testMAST() throws {
        let url = MAST.search(ra: 84.2912, dec: -80.4691)
        XCTAssertTrue(try XCTUnwrap(url.absoluteString.removingPercentEncoding).contains("\"position\":\"84.291200, -80.469100, 0.005833\""))
        func answer(_ text: String) -> Data { Data(text.utf8) }
        func row(_ pipeline: String, _ sector: Int, _ star: String, _ distance: Double, _ name: String) -> String {
            "{\"provenance_name\":\"\(pipeline)\",\"sequence_number\":\(sector),\"target_name\":\"\(star)\",\"distance\":\(distance),\"t_exptime\":120,\"dataURL\":\"mast:A/\(name)\"}"
        }
        XCTAssertNil(try MAST.products(answer("{\"status\":\"EXECUTING\"}")))
        XCTAssertThrowsError(try MAST.products(answer("")))
        XCTAssertThrowsError(try MAST.products(answer("{\"status\":\"ERROR\",\"msg\":\"bad\"}")))
        let rows = [row("QLP", 13, "77", 0, "q13.fits"), row("SPOC", 27, "77", 0, "b_lc.fits"), row("SPOC", 1, "77", 0, "a_lc.fits"), row("SPOC", 1, "5", 9.5, "c_lc.fits"), row("SPOC", 1, "77", 0, "a_lc.fits"), row("OLD", 1, "x", 0, "a.txt"), row("SPOC", 27, "77", 0, "b_fast-lc.fits"), row("SPOC", 65, "77", 0, "tess2018-s0001-s0065-77_dvt.fits"), "{\"provenance_name\":null}"]
        let products = try XCTUnwrap(try MAST.products(answer("{\"status\":\"COMPLETE\",\"data\":[\(rows.joined(separator: ","))]}")))
        XCTAssertEqual(products.count, 10)
        let cutouts = try MAST.cutouts(answer("{\"results\":[{\"sector\":\"0046\"},{\"sector\":\"0022\"},{\"sector\":\"0046\"}]}"))
        XCTAssertEqual(cutouts.map(\.sector), [22, 46])
        XCTAssertThrowsError(try MAST.cutouts(answer("no")))
        let parts = answer("{\"results\":[{\"sectorName\":\"tess-s0007-3-2\",\"sector\":\"0007\",\"camera\":\"3\",\"ccd\":\"2\"},{\"sectorName\":\"tess-s0109-3-3\",\"sector\":\"0109\",\"camera\":\"3\",\"ccd\":\"3\"}]}")
        XCTAssertTrue(try XCTUnwrap(MAST.images(of: parts)?.absoluteString.removingPercentEncoding).contains("[\"tess-s0007-3-2\",\"tess-s0109-3-3\"]"))
        XCTAssertNil(MAST.images(of: answer("{\"results\":[]}")))
        let told = try MAST.cutouts(parts, images: answer("{\"status\":\"COMPLETE\",\"data\":[{\"obs_id\":\"tess-s0007-3-2\",\"t_min\":58491.1276,\"t_max\":58515.5857,\"t_exptime\":1425.599406}]}"))
        XCTAssertEqual(told.map(\.dates), ["2019-01-08 – 2019-02-01", nil])
        XCTAssertEqual(told.map(\.exposure), [1800, nil])
        XCTAssertEqual(told.map(\.place), ["camera 3, CCD 2", "camera 3, CCD 3"])
        XCTAssertEqual(try MAST.cutouts(parts, images: answer("bad")).count, 2)
        let sections = MAST.sections(cutouts + products)
        XCTAssertEqual(sections.map(\.name), ["SPOC", "QLP", "SPOC, searches for transits", "SPOC, target pixels", "Cutouts of the full images (TESScut)"])
        XCTAssertEqual(sections[0].products.map(\.name), ["a_lc.fits", "b_fast-lc.fits", "b_lc.fits", "c_lc.fits"])
        XCTAssertEqual(sections[2].products.map(\.sectors), ["Sectors 1–65"])
        XCTAssertEqual(sections[3].products.map(\.name), ["a_tp.fits", "b_fast-tp.fits", "b_tp.fits", "c_tp.fits"])
        XCTAssertEqual(sections[3].products[0].url?.absoluteString, "https://mast.stsci.edu/api/v0.1/Download/file?uri=mast:A/a_tp.fits")
        XCTAssertEqual(sections[0].products[3].star, "TIC 5")
        XCTAssertEqual(MAST.cutout(cutouts[0], ra: 180, dec: 10, size: 15).absoluteString, "https://mast.stsci.edu/tesscut/api/v0.1/astrocut?ra=180.000000&dec=10.000000&x=15&y=15&units=px&sector=22")

        // What comes: a file, an archive of them, or an error
        let plain = try Data(contentsOf: write { self.image($0, [100], self.flux, [], &$1) })
        func bytes(_ values: [(Int, Int)]) -> Data { Data(values.flatMap { value, count in (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }) }
        let packed = try (plain as NSData).compressed(using: .zlib) as Data, name = Data("a/b.fits".utf8)
        func archive(size: Int) -> Data {
            var body = Data(), list = Data()
            for (method, content) in [(0, plain), (8, packed)] {
                list += bytes([(0x02014b50, 4), (0, 6), (method, 2), (0, 8), (content.count, 4), (method == 0 ? plain.count : size, 4), (name.count, 2), (0, 12), (body.count, 4)]) + name
                body += bytes([(0x04034b50, 4), (0, 4), (method, 2), (0, 16), (name.count, 2), (0, 2)]) + name + content
            }
            return body + list + bytes([(0x06054b50, 4), (0, 6), (2, 2), (list.count, 4), (body.count, 4), (0, 2)])
        }
        XCTAssertEqual(try MAST.read(plain, name: "x.fits").map(\.url.lastPathComponent), ["x.fits"])
        let good = archive(size: plain.count), files = try MAST.read(good, name: "x")
        XCTAssertEqual(files.map(\.url.lastPathComponent), ["b.fits", "b.fits"])
        XCTAssertEqual(files[1].plot(for: files[1].hdus[0])?.series[0].y, flux)
        XCTAssertThrowsError(try MAST.read(archive(size: plain.count + 1), name: "x"))
        XCTAssertThrowsError(try MAST.read(good.dropLast(30), name: "x"))
        // Damaged anywhere, it is an error or another file, and not a crash
        for i in stride(from: 0, to: good.count, by: 97) {
            var bad = good
            bad[i] ^= 0xff
            _ = try? MAST.unzip(bad)
        }
        for i in 1...160 {
            var bad = good
            bad[good.count - i] = 0xff
            _ = try? MAST.unzip(bad)
        }
        XCTAssertThrowsError(try MAST.read(answer("{\"msg\":\"Missing sector\"}"), name: "x")) { XCTAssertEqual($0.localizedDescription, "Missing sector") }
    }

    func testGapsAndPadding() throws {
        // Undefined points stay to break the line, zeros at the ends do not
        var values = [0, 0, 0] + flux + [0, 0]
        values[50] = .nan
        let series = try XCTUnwrap(self.plot(write { self.image($0, [105], values, [], &$1) })).series[0]
        XCTAssertEqual(series.x.count, 100)
        XCTAssertEqual(series.x.first, 4)
        XCTAssertEqual(series.y.indices.filter { series.y[$0].isNaN }, [47])
    }

    func testRangeKeepsLinesAndDropsSpikesAndNoise() throws {
        var y = (0..<4000).map { 1 + 0.01 * sin(Double($0) * 1.7) }
        XCTAssertNil(Plot(kind: "", series: [.init(x: y, y: y)], xLabel: "", yLabel: "").typicalRange)
        for i in 0..<21 { y[2000 + i] += 20 * exp(-pow(Double(i - 10) / 3, 2)) }
        // Neither of these ends at the edge of a block
        for i in Array(0..<200) + Array(3790..<4000) { y[i] = i % 2 == 0 ? 500 : -500 }
        y[3000] = 1e4
        y[3500] = .nan
        let range = try XCTUnwrap(Plot(kind: "", series: [.init(x: y, y: y)], xLabel: "", yLabel: "").typicalRange)
        XCTAssertTrue(range.contains(21) && range.contains(0.9))
        XCTAssertLessThan(range.upperBound, 30)
        XCTAssertGreaterThan(range.lowerBound, -5)
    }

    func testDecimalStyle() throws {
        let style = DecimalStyle(digits: 4)
        XCTAssertEqual(try ["5302.86", " 5302,86 ", "-3e2"].map(style.parse), [5302.86, 5302.86, -300])
        for text in ["", "1,234.5", "nan", "5 000"] { XCTAssertThrowsError(try style.parse(text), text) }
        XCTAssertEqual([12345.5, 0, 1.00004].map(style.format), ["12345.5", "0", "1"])
    }

    /// A strong narrow line.
    private func fitted(at center: Double, in range: ClosedRange<Double>) throws -> LineFit {
        let x = Array(stride(from: range.lowerBound, through: range.upperBound, by: 0.25))
        return try XCTUnwrap(LineFit(x: x, y: spectrum(x, .gaussian, height: 5, center: center, fwhm: 3, noise: 0.01) { _ in 1 }, error: nil, range: range, shape: .gaussian))
    }

    func testLineIdentity() throws {
        let groups = SpectralLines.all.filter { ["H", "Nebular"].contains($0.name) }, hydrogen = try XCTUnwrap(groups.first)
        // Where they are put is where they are found, in air and in vacuum, and in any unit
        for (unit, scale) in [("Å", 1.0), ("nm", 0.1)] {
            for isVacuum in [false, true] {
                for z in [-0.001, 0, 0.02, 3] {
                    for (line, place) in zip(hydrogen.all, try XCTUnwrap(hydrogen.positions(unit: unit, isVacuum: isVacuum, redshift: z))) {
                        let found = try XCTUnwrap(line.redshift(at: .init(value: place.position, error: 0.1 * scale), unit: unit, isVacuum: isVacuum))
                        // Below 2000 Å both are in vacuum
                        if isVacuum || line.wavelength > 2000 && place.position / scale > 2000 || line.wavelength < 2000 { XCTAssertEqual(found.value, z, accuracy: 1e-8) }
                        XCTAssertEqual(found.error, 0.1 * scale / place.position * (1 + z), accuracy: 1e-6)
                    }
                }
            }
        }
        // Lyman alpha, seen in air at a redshift of 3
        XCTAssertEqual(try XCTUnwrap(hydrogen.positions(unit: "Å", isVacuum: false, redshift: 3)).first!.position, 4862.68 - 1.358, accuracy: 0.003)

        func closest(_ x: Double, _ range: ClosedRange<Double>, _ z: Double = 0) throws -> SpectralLines.Line? {
            SpectralLines.identify([try fitted(at: x, in: range)], known: [nil], of: groups, unit: "Å", isVacuum: false, redshift: z)[0]
        }
        XCTAssertEqual(try closest(6564, 6500...6600)?.label, "Hα")
        XCTAssertEqual(try closest(6580, 6500...6600)?.wavelength, 6583.45)
        XCTAssertNil(try closest(6400, 6390...6410))
        XCTAssertEqual(try closest(6694, 6650...6720, 0.02)?.label, "Hα")
        XCTAssertNil(hydrogen.all[0].redshift(at: .init(value: 1, error: 1), unit: "Hz", isVacuum: true))
    }

    func testCorrelatedNoise() throws {
        var seed: UInt64 = 21
        func noise() -> Double {
            func uniform() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (Double(seed >> 11) + 0.5) / 9007199254740992 }
            return (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform())
        }
        let own = (0..<4002).map { _ in 0.03 * noise() }
        let smooth = (0..<4000).map { i -> Double in
            let sum: Double = own[i] + 2 * own[i + 1] + own[i + 2]
            return sum / 6.0.squareRoot()
        }
        XCTAssertEqual(LineFit.correlation(own), [])
        let correlation = LineFit.correlation(smooth)
        XCTAssertEqual(try XCTUnwrap(correlation.first), 0.667, accuracy: 0.12)
        XCTAssertEqual(1 + 2 * correlation.reduce(0, +), 2.67, accuracy: 0.7)
        XCTAssertEqual(LineFit.correlation([1, 2, 3]), [])
        XCTAssertEqual(LineFit.correlation([Double](repeating: 1, count: 500)), [])

        // The errors are what the results differ by, with any noise
        for noise in [own, smooth] {
            let x = (0..<4000).map(Double.init), centers = (0..<40).map { 50 + 100 * Double($0) }
            let y = x.indices.map { i -> Double in
                let away: Double = (x[i].truncatingRemainder(dividingBy: 100) - 50) / 12
                return 1 + noise[i] + 0.3 * exp(-4 * log(2) * away * away)
            }
            let fits = try centers.map { try XCTUnwrap(LineFit(x: x, y: y, error: nil, range: ($0 - 35)...($0 + 35), shape: .gaussian)) }
            func scatter(_ values: [Double]) -> Double { (values.reduce(0) { $0 + $1 * $1 } / Double(values.count)).squareRoot() }
            XCTAssertEqual(scatter(zip(fits, centers).map { ($0.center.value - $1) / $0.center.error }), 1, accuracy: 0.35)
            XCTAssertEqual(scatter(fits.map { ($0.flux.value - 0.3 * 12 * 1.0645) / $0.flux.error }), 1, accuracy: 0.35)
        }
    }

    func testRedshiftSearch() throws {
        func plot(_ lines: [(wavelength: Double, fwhm: Double, height: Double)], redshift: Double) -> Plot {
            // Regular waves are enough for the noise
            let x = (0..<2700).map { 3800 + 2 * Double($0) }
            let y = x.indices.map { i -> Double in
                var value = 1 + 0.02 * sin(Double(i * i % 1009))
                for line in lines { value += line.height * exp(-4 * log(2) * pow((x[i] - line.wavelength * (1 + redshift)) / line.fwhm, 2)) }
                return value
            }
            var plot = Plot(kind: "Spectrum", series: [Plot.Series(x: x, y: y)], xLabel: "", yLabel: "")
            (plot.wavelengthUnit, plot.isVacuum) = ("Å", true)
            return plot
        }
        func matches(_ plot: Plot) -> [RedshiftSearch.Match] { plot.redshifts(of: plot.lines(over: .init(), shape: .gaussian, search: .init()).flatMap(\.lines)) }

        // In vacuum
        let galaxy = try XCTUnwrap(matches(plot([(3728.5, 10, 0.8), (4862.7, 9, 0.4), (4960.3, 9, 0.3), (5008.2, 9, 0.9), (6564.6, 9, 1.2), (6585.3, 9, 0.4)], redshift: 0.2)).first)
        XCTAssertEqual(galaxy.kind, .galaxy)
        XCTAssertEqual(galaxy.redshift.value, 0.2, accuracy: 0.0002)
        XCTAssertGreaterThanOrEqual(galaxy.count, 5)
        XCTAssertEqual(galaxy.groups, ["H", "Nebular"])

        let quasar = try XCTUnwrap(matches(plot([(1215.67, 60, 2), (1549.1, 70, 0.9), (1908.7, 80, 0.5)], redshift: 2.5)).first)
        XCTAssertEqual(quasar.kind, .quasar)
        XCTAssertEqual(quasar.redshift.value, 2.5, accuracy: 0.005)

        let star = try XCTUnwrap(matches(plot([(3934.8, 10, -0.5), (3969.6, 10, -0.5), (4341.7, 12, -0.3), (4862.7, 12, -0.4), (6564.6, 12, -0.4)], redshift: -0.0003)).first)
        XCTAssertEqual(star.kind, .star)
        XCTAssertEqual(star.redshift.value, -0.0003, accuracy: 0.0002)

        // Among many lines of something else, which are weaker, and with one of the gas on the way
        func line(_ center: Double, _ depth: Double) throws -> LineFit {
            let x = (-40...40).map { center + 0.05 * Double($0) }
            let y = x.indices.map { 1 - depth * exp(-4 * log(2) * pow((x[$0] - center) / 0.4, 2)) + 0.01 * sin(Double($0 * $0 % 101)) }
            return try XCTUnwrap(LineFit(x: x, y: y, error: nil, range: x[0]...x[80], shape: .gaussian))
        }
        let own = try [4101.73, 4340.46, 4481.2, 4861.32, 5018.44, 5169.03, 6347.11, 6371.37, 6562.79].map { try line($0 * (1 + 70 / 299_792.458), 0.5) }
        let others = try (0..<250).map { try line(4010.3 + 17.37 * Double($0), 0.1 + 0.0005 * Double($0 * 37 % 100)) }
        let rich = try XCTUnwrap(RedshiftSearch.matches(own + others + [line(5890.4, 0.5)], range: 4000...8700, unit: "Å", isVacuum: false).first)
        XCTAssertEqual(rich.kind, .star)
        XCTAssertEqual(rich.redshift.value * 299_792.458, 70, accuracy: 2)
        XCTAssertEqual(rich.total, 40)

        // Nothing to compare
        XCTAssertTrue(plot([], redshift: 0).redshifts(of: []).isEmpty)
        var other = plot([(5000, 10, 1)], redshift: 0)
        let fits = other.lines(over: .init(), shape: .gaussian, search: .init()).flatMap(\.lines)
        XCTAssertFalse(fits.isEmpty)
        other.wavelengthUnit = nil
        XCTAssertTrue(other.redshifts(of: fits).isEmpty)
    }

    func testLineSearch() throws {
        var seed: UInt64 = 11
        func noise() -> Double {
            func uniform() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (Double(seed >> 11) + 0.5) / 9007199254740992 }
            return (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform())
        }
        let x = (0..<1500).map { 5000 + 2 * Double($0) }, level = x.map { 2 + ($0 - 5000) / 3000 }
        // Two are blended, one is narrow over a broad one, and one is in the band of the atmosphere
        let lines: [(center: Double, fwhm: Double, amplitude: Double)] = [(5300, 12, 0.5), (5600, 10, -0.4), (5900, 14, 0.6), (5918, 14, 0.4), (6300, 150, 0.4), (6310, 9, 0.5), (7650, 20, -1)]
        var y = level
        for i in x.indices {
            for line in lines { y[i] += line.amplitude * exp(-4 * log(2) * pow((x[i] - line.center) / line.fwhm, 2)) }
            y[i] += 0.02 * noise()
        }
        var plot = Plot(kind: "Spectrum", series: [Plot.Series(x: x, y: y)], xLabel: "", yLabel: "")
        plot.wavelengthUnit = "Å"
        let groups = plot.lines(over: .init(), shape: .gaussian, search: .init()), found = groups.flatMap(\.lines)
        XCTAssertEqual(found.count, 6, "\(found.map(\.center))")
        for line in lines.dropLast() {
            let fit = try XCTUnwrap(found.min { abs($0.center.value - line.center) + abs($0.fwhm.value - line.fwhm) < abs($1.center.value - line.center) + abs($1.fwhm.value - line.fwhm) })
            XCTAssertEqual(fit.center.value, line.center, accuracy: max(5 * fit.center.error, 0.02 * line.fwhm))
            XCTAssertEqual(fit.amplitude.value, line.amplitude, accuracy: max(5 * fit.amplitude.error, 0.03))
            XCTAssertEqual(fit.fwhm.value, line.fwhm, accuracy: max(5 * fit.fwhm.error, 0.05 * line.fwhm))
            let own = 2 + (line.center - 5000) / 3000
            XCTAssertEqual(fit.continuum.value, own, accuracy: 0.05)
            XCTAssertEqual(try XCTUnwrap(fit.equivalentWidth).value, -fit.flux.value / fit.continuum.value, accuracy: 1e-6)
        }
        XCTAssertEqual(groups.filter { $0.lines.count > 1 }.map(\.lines.count).sorted(), [2, 2])

        // Of one kind, over a threshold, and without those known
        XCTAssertEqual(plot.lines(over: .init(), shape: .gaussian, search: .init(kind: .absorption)).flatMap(\.lines).map { $0.center.value.rounded() }, [5600])
        XCTAssertTrue(plot.lines(over: .init(), shape: .gaussian, search: .init(threshold: 500)).isEmpty)
        let first = try XCTUnwrap(found.first), rest = plot.lines(over: .init(), known: [0: [first]], shape: .gaussian, search: .init()).flatMap(\.lines)
        XCTAssertEqual(rest.count, 5)
        XCTAssertFalse(rest.contains { abs($0.center.value - first.center.value) < 20 })
        let other = try XCTUnwrap(LineFit.refitted([first], x: x, y: y, error: nil, shape: .lorentzian)?.first)
        XCTAssertEqual(other.center.value, first.center.value, accuracy: 0.5)
        XCTAssertEqual(other.shape, .lorentzian)

        // Nothing in the noise, or without it
        let empty = Plot(kind: "Spectrum", series: [Plot.Series(x: x, y: x.map { _ in 1 + 0.1 * noise() })], xLabel: "", yLabel: "")
        XCTAssertTrue(empty.lines(over: .init(), shape: .gaussian, search: .init()).isEmpty)
        let flat = Plot(kind: "Spectrum", series: [Plot.Series(x: x, y: level)], xLabel: "", yLabel: "")
        XCTAssertTrue(flat.lines(over: .init(), shape: .gaussian, search: .init()).isEmpty)
    }

    func testCrossCorrelation() throws {
        let c = SpectralLines.lightSpeed
        var seed: UInt64 = 5
        func random() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / 9007199254740992
        }
        let lines = (0..<120).map { _ in (5000 + 400 * random(), 0.6 * pow(random(), 2)) }
        func plot(_ lines: [(Double, Double)], velocity: Double, noise: Double, start: Double = 5000, isVacuum: Bool = true) -> Plot {
            let x = (0..<3000).map { start + 0.13 * Double($0) }
            var y = x.map { 2 + sin($0 / 150) }
            for (place, depth) in lines {
                let place = place * (1 + velocity / c)
                for i in max(Int((place - start) / 0.13) - 8, 0)..<max(min(Int((place - start) / 0.13) + 9, 3000), max(Int((place - start) / 0.13) - 8, 0)) {
                    let away = (x[i] - place) / 0.4
                    y[i] *= 1 - depth * exp(-4 * log(2) * away * away)
                }
            }
            y = y.map { $0 + noise * (random() + random() + random() - 1.5) * 4 }
            var plot = Plot(kind: "Spectrum", series: [Plot.Series(x: isVacuum ? x : x.map(SpectralLines.air), y: y)], xLabel: "", yLabel: "")
            (plot.wavelengthUnit, plot.isVacuum) = ("Å", isVacuum)
            return plot
        }
        func find(_ plot: Plot, _ template: CrossCorrelation.Template, _ range: ClosedRange<Double> = -500...500) throws -> CrossCorrelation {
            try XCTUnwrap(CrossCorrelation(plot, .init(), template: template, range: range.lowerBound / c...range.upperBound / c))
        }

        // One in air, the other in vacuum, and with pixels of their own
        let star = plot(lines, velocity: 123.4, noise: 0.05, isVacuum: false), template = plot(lines, velocity: 0, noise: 0, start: 5000.05)
        let found = try find(star, .spectrum(template, .init())), peak = try XCTUnwrap(found.peaks.first)
        XCTAssertGreaterThan(peak.significance, 10)
        XCTAssertGreaterThan(peak.height, 0.6)
        XCTAssertLessThan(peak.redshift.error * c, 0.6)
        XCTAssertEqual(peak.redshift.value * c, 123.4, accuracy: 4 * peak.redshift.error * c)
        XCTAssertEqual(peak.width * c, 33, accuracy: 12)
        XCTAssertFalse(found.isInverted)
        XCTAssertEqual(found.redshifts.count, found.values.count)

        // Lines of the list are in absorption, and are given in air
        let list = SpectralLines(name: "Own", isSky: false, lines: lines.filter { $0.1 > 0.1 }.map { (label: "", wavelength: SpectralLines.air($0.0)) })
        let listed = try find(star, .lines([list]))
        XCTAssertTrue(listed.isInverted)
        XCTAssertEqual(try XCTUnwrap(listed.peaks.first).redshift.value * c, 123.4, accuracy: 2)

        // Vacuum by the history of the header
        XCTAssertTrue(FITSFile.isVacuum(FITSHeader(cards: [FITSCard("HISTORY All wavelengths are in vacuum w/ model adjusted")])))
        XCTAssertFalse(FITSFile.isVacuum(FITSHeader(cards: [FITSCard("COMMENT Wavelengths are in air, not those of vacuum")])))

        // A large shift, and a part of the spectrum that has nothing in common with the template
        let far = try XCTUnwrap(CrossCorrelation(plot(lines, velocity: 0.03 * c, noise: 0.05, start: 5150), .init(), template: .spectrum(template, .init()), range: 0...0.06))
        XCTAssertEqual(try XCTUnwrap(far.peaks.first).redshift.value, 0.03, accuracy: 1e-5)
        XCTAssertNil(CrossCorrelation(star, .init(), template: .spectrum(plot(lines, velocity: 0, noise: 0, start: 8000), .init()), range: -0.001...0.001))
        XCTAssertNil(CrossCorrelation(Plot(kind: "", series: star.series, xLabel: "", yLabel: ""), .init(), template: .spectrum(template, .init()), range: -0.001...0.001))
    }

    func testContinuum() throws {
        var seed: UInt64 = 7
        func noise() -> Double {
            func uniform() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (Double(seed >> 11) + 0.5) / 9007199254740992 }
            return (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform())
        }
        let x = (0..<1500).map { 4000 + 2.5 * Double($0) }
        func level(_ x: Double) -> Double { 1e-15 * (3 - 2 * pow((x - 6000) / 3000, 2)) }
        func line(_ x: Double, _ at: Double, _ width: Double) -> Double { exp(-4 * log(2) * pow((x - at) / width, 2)) }
        func worst(_ continuum: Continuum?, _ level: (Double) -> Double) throws -> Double {
            let continuum = try XCTUnwrap(continuum)
            return x.map { abs(continuum.value(at: $0) / level($0) - 1) }.max()!
        }
        // Emission, narrow and broad, and absorption
        let y = x.map { (x: Double) -> Double in
            let emission: Double = 1.5 * line(x, 5007, 15) + 0.8 * line(x, 6563, 150), absorption: Double = 0.6 * line(x, 5890, 20)
            return level(x) * (1 + emission - absorption + 0.02 * noise())
        }
        XCTAssertLessThan(try worst(Continuum(x: x, y: y), level), 0.03)
        // The other way along the axis, and values that may be negative
        XCTAssertLessThan(try worst(Continuum(x: x.reversed(), y: y.reversed()), level), 0.03)
        let faint = try XCTUnwrap(Continuum(x: x, y: x.map { 0.1 + noise() + 20 * line($0, 5007, 15) }))
        XCTAssertLessThan(x.map { abs(faint.value(at: $0) - 0.1) }.max()!, 0.4)
        // Under a forest of lines only the upper one is right, and it is not over the noise when there are none
        let centers = (0..<250).map { (i: Int) -> Double in 4000 + 15 * Double(i) + Double(i * i % 7) }
        let forest = x.map { (x: Double) -> Double in
            var part = 1.0
            for center in centers { part *= 1 - 0.5 * line(x, center, 7) }
            return level(x) * (part + 0.005 * noise())
        }
        let upper = Continuum.Options(level: .upper)
        XCTAssertGreaterThan(try worst(Continuum(x: x, y: forest), level), 0.2)
        XCTAssertLessThan(try worst(Continuum(x: x, y: forest, options: upper), level), 0.1)
        // Less sure at the ends
        let calm = try XCTUnwrap(Continuum(x: x, y: x.map { level($0) * (1 + 0.02 * noise()) }, options: upper))
        XCTAssertLessThan(x[60..<1440].map { abs(calm.value(at: $0) / level($0) - 1) }.max()!, 0.02)
        // What is ignored or has no error does not matter
        let bad = zip(x, y).map { (6800...6950).contains($0) ? 0.3 * $1 : $1 }
        XCTAssertLessThan(try worst(Continuum(x: x, y: bad, ignored: [6790...6960]), level), 0.03)
        XCTAssertLessThan(try worst(Continuum(x: x, y: bad, error: x.map { (6800...6950).contains($0) ? 0 : 1 }), level), 0.03)
        XCTAssertNil(Continuum(x: [1, 2, 3], y: [1, 2, 3]))
        XCTAssertNil(Continuum(x: x, y: x.map { _ in .nan }))
        XCTAssertNil(Continuum(x: x, y: x.map { _ in 0 }))
        XCTAssertLessThan(try worst(Continuum(x: x, y: x.map { _ in 2 }), { _ in 2 }), 1e-6)

        var plot = Plot(kind: "Spectrum", series: [Plot.Series(x: x, y: y, error: y.map { $0 * 0.02 })], xLabel: "", yLabel: "")
        plot.wavelengthUnit = "Å"
        let flat = plot.without(plot.continua(.init()), isRatio: true).series[0], difference = plot.without(plot.continua(.init()), isRatio: false).series[0]
        XCTAssertEqual(flat.y[403], y[403] / level(x[403]), accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(flat.error)[200], 0.02, accuracy: 0.005)
        XCTAssertEqual(difference.y[403] * 1e15, (y[403] - level(x[403])) * 1e15, accuracy: 0.1)
        plot.isLightCurve = true
        XCTAssertFalse(plot.hasContinuum)
    }

    func testLineSets() throws {
        let sets = LineSet.extended
        XCTAssertEqual(sets.map(\.name), ["H Series", "Hot Stars", "Cool Stars", "Supernovae", "Forbidden", "UV Resonance", "DIBs", "Night Sky", "He-Ne-Ar", "Cu-Ar", "Fe-Ar", "Hg-Kr-Xe"])
        XCTAssertEqual(sets.map(\.isFixed), [false, false, false, false, false, false, false, true, true, true, true, true])
        for set in sets { XCTAssertGreaterThan(set.lines.count, 30 - 1, set.name) }
        // Those that are among the usual ones too are the same
        let usual = SpectralLines.all.flatMap(\.all)
        var common = 0
        for set in sets {
            for line in set.lines {
                guard let same = usual.filter({ $0.label == line.label }).min(by: { abs($0.wavelength - line.wavelength) < abs($1.wavelength - line.wavelength) }), abs(same.wavelength - line.wavelength) < 1 else { continue }
                common += 1
                XCTAssertEqual(same.wavelength, line.wavelength, accuracy: line.wavelength < 9000 ? 0.15 : 0.7, "\(set.name) \(line.label)")
            }
        }
        XCTAssertGreaterThan(common, 60)

        // To a file and back
        let again = LineSet.parse(LineSet.text(sets), name: "file")
        XCTAssertEqual(again.map(\.name), sets.map(\.name))
        XCTAssertEqual(again.map(\.isFixed), sets.map(\.isFixed))
        for (a, b) in zip(again, sets) {
            XCTAssertEqual(a.lines.map(\.label), b.lines.map(\.label))
            XCTAssertEqual(a.lines.map(\.wavelength), b.lines.map(\.wavelength))
        }
        // Lists of IRAF, and of others
        let iraf = LineSet.parse("# units Angstroms\n\n3187.743    HeI\r\n3520.5      NeI 3520.472 blend\nnot a line\n-5 a\n4000\n", name: "henear")
        XCTAssertEqual(iraf.map(\.name), ["henear"])
        XCTAssertEqual(iraf[0].lines.map(\.label), ["HeI", "NeI 3520.472 blend", ""])
        XCTAssertEqual(iraf[0].lines.map(\.wavelength), [3187.743, 3520.5, 4000])
        XCTAssertEqual(LineSet.parse("# units nm\n656.28, \"Ha\"", name: "a")[0].lines[0].wavelength, 6562.8, accuracy: 1e-6)
        XCTAssertEqual(LineSet.parse("656.28, \"Ha\"", name: "a")[0].lines[0].label, "Ha")
        XCTAssertTrue(LineSet.parse("nothing\n# set: Empty\n", name: "a").isEmpty)
        // Fixed ones do not move
        let lamp = SpectralLines(name: "Lamp", isSky: true, lines: [("a", 5000)])
        XCTAssertEqual(try XCTUnwrap(lamp.positions(unit: "Å", isVacuum: false, redshift: 0.1))[0].position, 5000)
    }

    func testSpectralLines() throws {
        let hydrogen = try XCTUnwrap(SpectralLines.all.first { $0.name == "H" })
        func alpha(_ unit: String, _ isVacuum: Bool, _ z: Double) -> Double? {
            hydrogen.positions(unit: unit, isVacuum: isVacuum, redshift: z)?.first { $0.label == "Hα" }?.position
        }
        XCTAssertEqual(try XCTUnwrap(alpha("Å", false, 0)), 6562.79, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(alpha("Å", true, 0)), 6564.60, accuracy: 0.01)
        // Shifted in vacuum, and then seen in air
        XCTAssertEqual(try XCTUnwrap(alpha("nm", false, 1)), 1312.56159, accuracy: 1e-5)
        XCTAssertNil(alpha("keV", false, 0))
        // The sky stays where it is
        let sky = try XCTUnwrap(SpectralLines.all.first(where: \.isSky))
        XCTAssertEqual(sky.positions(unit: "Å", isVacuum: false, redshift: 1)?.first?.position, 4358.34)
        let own = SpectralLines(name: "Custom", lines: [("a", 5000), ("a", 1500)])
        XCTAssertEqual(own.positions(unit: "nm", isVacuum: false, redshift: 0.1)?.map { ($0.position * 1e5).rounded() / 1e5 }, [550.00062, 165])
        XCTAssertEqual(SpectralLines.all.map(\.lines.count), [19, 17, 27, 19, 6])
        // Bands of the atmosphere stay too, and are ranges
        let bands = try XCTUnwrap(sky.ranges(unit: "nm", isVacuum: false, redshift: 1)), inVacuum = try XCTUnwrap(sky.ranges(unit: "Å", isVacuum: true, redshift: 0))
        XCTAssertEqual(bands.map(\.label), ["O₂ γ", "O₂ B", "H₂O", "O₂ A", "H₂O", "H₂O"])
        XCTAssertEqual(bands[3].range.lowerBound, 758.58, accuracy: 1e-9)
        XCTAssertEqual(bands[3].range.upperBound, 770.3, accuracy: 1e-9)
        XCTAssertEqual(inVacuum[3].range.lowerBound, 7587.89, accuracy: 0.02)
        XCTAssertTrue(hydrogen.ranges(unit: "Å", isVacuum: false, redshift: 0)?.isEmpty == true)
        XCTAssertNil(sky.ranges(unit: "keV", isVacuum: false, redshift: 0))
        // A line is never taken for a band
        XCTAssertEqual(SpectralLines.identify([try fitted(at: 7605, in: 7580...7700)], known: [nil], of: [sky], unit: "Å", isVacuum: false, redshift: 0), [nil])
    }

    // MARK: Tables

    func testTableText() throws {
        // Next to each other, and too long for floating point
        let ids: [Int64] = [4_611_686_018_427_387_905, 4_611_686_018_427_387_904, -7, 4_611_686_018_427_387_906]
        let url = try write { fptr, status in
            self.table(fptr, [("ID", "K", "", []), ("NAME", "8A", "", []), ("MAG", "E", "mag", [12.3, .nan, 1e-5, 7]), ("RA", "D", "deg", [10.123456789, 1, 2, 3]),
                              ("N", "I", "", [5, 3, 5, 4]), ("VEC", "5D", "", (0..<20).map { Double($0) + 0.5 }), ("PAIR", "2J", "", (0..<8).map(Double.init)),
                              ("LONG", "PA(200)", "", [])],
                       rows: 4, &status)
            var ids = ids
            ffpcljj(fptr, 1, 1, 1, 4, &ids, &status)
            for (i, name) in ["Vega", "", "Altair", "Deneb"].enumerated() {
                name.withCString { text in
                    var pointer: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: text)
                    _ = ffpcls(fptr, 2, Int64(i + 1), 1, 1, &pointer, &status)
                }
                String(repeating: "x", count: 150 + i).withCString { text in
                    var pointer: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: text)
                    _ = ffpcls(fptr, 8, Int64(i + 1), 1, 1, &pointer, &status)
                }
            }
        }
        let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.last)
        guard case .table(4, let columns) = hdu.content else { return XCTFail("not a table") }
        let text = try file.readText(hdu, columns: columns, rows: [3, 0, 1, 2])
        XCTAssertEqual(text[0], ["4611686018427387906", "4611686018427387905", "4611686018427387904", "-7"])
        XCTAssertEqual(text[1], ["Deneb", "Vega", "", "Altair"])
        XCTAssertEqual(text[2], ["7.0", "12.3", "nan", "1e-05"])
        XCTAssertEqual(text[3], ["3.0", "10.123456789", "1.0", "2.0"])
        XCTAssertEqual(text[4], ["4", "5", "3", "5"])
        XCTAssertEqual(text[5][1], "0.5, 1.5, 2.5, … [5]")
        XCTAssertEqual(text[6][1], "0, 1")
        XCTAssertEqual(text[7].map(\.count), [153, 150, 151, 152])
        XCTAssertEqual(columns.map(\.isScalar), [true, true, true, true, true, false, false, false])

        func order(_ column: Int, _ ascending: Bool) throws -> [Int] { try file.order(of: hdu, by: columns[column], ascending: ascending) }
        XCTAssertEqual(try order(0, true), [2, 1, 0, 3])
        // Undefined ones are the last both ways, and equal ones keep their places
        XCTAssertEqual(try order(1, true), [2, 3, 0, 1])
        XCTAssertEqual(try order(2, true), [2, 3, 0, 1])
        XCTAssertEqual(try order(2, false), [0, 3, 2, 1])
        XCTAssertEqual(try order(4, true), [1, 3, 0, 2])
        XCTAssertEqual(try order(4, false), [0, 2, 3, 1])
    }

    func testTableFilter() throws {
        let ids: [Int64] = [4_611_686_018_427_387_904, 4_611_686_018_427_387_905, 4_611_686_018_427_387_906, 12]
        let url = try write { fptr, status in
            self.table(fptr, [("SOURCE_ID", "K", "", []), ("MAG", "E", "mag", [12, .nan, 18, 20]), ("DEC", "D", "deg", [-5, 5, 10, 20]),
                              ("NAME", "8A", "", []), ("B-V", "D", "", [0, 1, 2, 3]),
                              ("a.mag", "D", "", [1, 2, 3, 4]), ("a.b.list", "2D", "", [1, 2, 3, 4, 5, 6, 7, 8]), ("2MASS", "D", "", [4, 3, 2, 1]), ("a.id", "K", "", [])], rows: 4, &status)
            var ids = ids
            ffpcljj(fptr, 1, 1, 1, 4, &ids, &status)
            ffpcljj(fptr, 9, 1, 1, 4, &ids, &status)
            "Vega".withCString { text in
                var pointer: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: text)
                _ = ffpcls(fptr, 4, 3, 1, 1, &pointer, &status)
            }
        }
        let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.last)
        func rows(_ expression: String) throws -> [Int] {
            let good = try file.rows(of: hdu, matching: expression)
            return good.indices.filter { good[$0] }
        }
        XCTAssertEqual(try rows("MAG < 19"), [0, 2])
        XCTAssertEqual(try rows("mag > 0 && (DEC > 15 || DEC < 0)"), [0, 3])
        XCTAssertEqual(try rows("isnull(MAG)"), [1])
        XCTAssertEqual(try rows("NAME == 'Vega'"), [2])
        XCTAssertEqual(try rows("$B-V$ >= 2"), [2, 3])
        XCTAssertEqual(try rows("SOURCE_ID == 12"), [3])
        // Names that need dollars get them by themselves
        XCTAssertEqual(try rows("a.mag>2.5&&A.MAG<4"), [2])
        XCTAssertEqual(try rows("$a.mag$ > 2 && (2MASS)*2 == 4"), [2])
        XCTAssertEqual(try rows("a.b.list[2] >= 6.0"), [2, 3])
        XCTAssertEqual(try rows("NAME == 'a.mag' || MAG .gt. 19."), [3])
        XCTAssertEqual(try rows("a.id == 4611686018427387905"), [1])
        XCTAssertThrowsError(try rows("a.none > 1"))
        XCTAssertEqual(try rows("1 == 2"), [])
        // Only the row itself, and not those next to it
        XCTAssertEqual(try rows("SOURCE_ID == 4611686018427387905"), [1])
        XCTAssertEqual(try rows(" source_id > 4611686018427387904 "), [1, 2])
        XCTAssertEqual(try rows("SOURCE_ID != 4611686018427387905"), [0, 2, 3])
        XCTAssertThrowsError(try rows("SOURCE_ID == 4611686018427387905 && MAG < 19"))
        // Digits of these are not of long integers
        XCTAssertEqual(try rows("DEC > 9.50000000000000000000 && NAME != '4611686018427387905'"), [2, 3])
        for wrong in ["MAG <", "NOTHING > 1", "MAG + 1", "NAME > "] {
            XCTAssertThrowsError(try rows(wrong)) { XCTAssertFalse($0.localizedDescription.isEmpty) }
        }
        // And still works after those
        XCTAssertEqual(try rows("DEC > 0"), [1, 2, 3])
        XCTAssertEqual(try file.readValues(XCTUnwrap(hdu.content.columns.first { $0.name == "B-V" }), of: hdu), [0, 1, 2, 3])
    }

    // MARK: Line fits

    /// The same noise every time, of about a unit scatter.
    private func noise(_ count: Int) -> [Double] {
        var state: UInt64 = 42
        return (0..<count).map { _ in
            (0..<12).reduce(-6.0) { sum, _ in
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return sum + Double(state >> 33) / Double(1 << 31)
            }
        }
    }

    private func spectrum(_ x: [Double], _ shape: LineFit.Shape, height: Double, center: Double, fwhm: Double, noise level: Double,
                          continuum: (Double) -> Double) -> [Double] {
        let noise = noise(x.count)
        return x.indices.map { (i: Int) -> Double in
            let line = height * shape.value((x[i] - center) / fwhm)
            return continuum(x[i]) + line + level * noise[i]
        }
    }

    func testLineFits() throws {
        let x = (0..<400).map { 6500 + Double($0) * 0.5 }
        for (shape, height) in [(LineFit.Shape.gaussian, 5.0), (.gaussian, -1.2), (.lorentzian, 5), (.lorentzian, -1.2)] {
            let y = spectrum(x, shape, height: height, center: 6563.2, fwhm: 8, noise: 0.05) { 2 + 0.002 * ($0 - 6563) }
            let fit = try XCTUnwrap(LineFit(x: x, y: y, error: nil, range: 6520...6620, shape: shape))
            func check(_ value: LineFit.Value, _ expected: Double, line: UInt = #line) {
                XCTAssertGreaterThan(value.error, 0, line: line)
                XCTAssertLessThan(abs(value.value - expected), 4 * value.error, "\(shape) \(height)", line: line)
            }
            check(fit.center, 6563.2)
            check(fit.fwhm, 8)
            check(fit.amplitude, height)
            check(fit.continuum, 2.0004)
            check(fit.flux, height * 8 * shape.area)
            check(try XCTUnwrap(fit.equivalentWidth), -height * 8 * shape.area / 2.0004)
            XCTAssertLessThan(fit.center.error, 0.2)
            XCTAssertEqual(fit.value(at: 6563.2), 2 + height, accuracy: 0.1)
            // The same with the wavelengths going down
            let reversed = try XCTUnwrap(LineFit(x: x.reversed(), y: y.reversed(), error: nil, range: 6520...6620, shape: shape))
            XCTAssertEqual(reversed.center.value, fit.center.value, accuracy: 1e-4)
        }
    }

    func testMotionOfTheEarth() throws {
        // Time, position, longitude, latitude, and the barycentric correction of astropy
        let known: [(Double, Double, Double, Double, Double, Double)] = [
            (53956.878432, 342.16693, -45.37183, 161.5138, -19.4619, 2.51702),
            (52408.212857, 297.97293, -10.46307, 17.8537, -56.4173, 26.27554),
            (58186.479402, 193.73159, -19.90957, 103.8343, -20.5847, 16.20024),
            (52936.213066, 48.25501, -11.17311, -106.7561, -25.8993, 5.39452),
            (58131.381771, 100.94715, -1.69724, 173.0654, 65.0154, -4.95007),
            (57683.823964, 194.84167, -26.50127, -122.1653, 66.0903, 3.11051),
            (54031.200247, 41.71162, 14.29885, 99.6059, 19.6904, 6.68765),
            (61052.709834, 14.25344, 3.27788, -14.6391, -51.8946, -29.86609),
            (56223.242960, 306.94782, 10.71256, -86.3649, 49.1846, -25.98181),
            (53916.177927, 183.92000, 30.40177, -126.7481, 46.5515, -24.48321),
            (56957.520855, 283.35490, -38.08046, 108.8511, -35.1279, -26.69045),
            (46427.170804, 307.88171, 46.26682, 135.5534, 1.3483, -11.93242),
        ]
        for (mjd, ra, dec, longitude, latitude, velocity) in known {
            XCTAssertEqual(EarthMotion.velocity(mjd: mjd, ra: ra, dec: dec, place: (latitude, longitude)), velocity, accuracy: 0.015)
        }
        func motion(_ cards: String...) -> EarthMotion? { EarthMotion([FITSHeader(cards: cards.map { FITSCard($0) })]) }
        // As at Ondrejov, with the middle after midnight; what is given there is heliocentric
        let place = ["LATITUDE=             49.91056", "LONGITUD=             14.78361"], position = ["RA      = '09:52:21.307'", "DEC     = '+02:40:05.20'"], time = ["DATE-OBS= '2026-03-07'", "UT      = '23:07:52'", "EXPTIME =                 8001"]
        func made(_ cards: [String]) -> EarthMotion? { EarthMotion([FITSHeader(cards: cards.map { FITSCard($0) })]) }
        let plain = try XCTUnwrap(made(place + position + time + ["UTMIDDLE= '00:14:32'", "VHELIO  =    -8.76158405018993"]))
        XCTAssertEqual(try XCTUnwrap(plain.velocity), -8.7657, accuracy: 0.015)
        XCTAssertEqual(plain.state, .unknown); XCTAssertEqual(plain.given, "VHELIO = -8.76158"); XCTAssertTrue(plain.isMiddle && plain.hasPlace)
        // The same from the exposure, and when the middle is told wrong
        XCTAssertEqual(try XCTUnwrap(made(place + position + time)?.velocity), plain.velocity!, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(made(place + position + time + ["UTMIDDLE= '10:15:13'"])?.velocity), plain.velocity!, accuracy: 0.002)
        // LAMOST: corrected already, the time being of the middle, and what is given of the other sign
        let lamost = try XCTUnwrap(motion("DATE-OBS= '2015-10-13T16:06:35.97' / The observation median UTC", "EXPTIME =               5400.0", "RA      =            20.764236", "DEC     =             45.67636",
                                          "LONGITUD=               117.58", "LATITUDE=                40.39", "HELIO   =                    T", "HELIO_RV=             -7.38704"))
        XCTAssertEqual(lamost.state, .applied); XCTAssertEqual(try XCTUnwrap(lamost.velocity), 7.3848, accuracy: 0.025)
        // BTA: the time is local too, the coordinates are of the date, and the place is only a name
        let bta = try XCTUnwrap(motion("DATE-OBS= '2026/11/11'", "TIME-OBS= '18:39:10.791'", "UT      = '15:38:49.90'", "EXPTIME =            1800.0096", "RA      = '20:58:22.76'", "DEC     = '+49:39:26.2'",
                                       "EPOCH   =              2026.86", "OBSERVAT= 'SAO RAS'"))
        XCTAssertEqual(try XCTUnwrap(bta.velocity), -12.8528, accuracy: 0.015); XCTAssertTrue(bta.hasPlace)
        // SAAO: hours without a word, so the other ones are taken
        let saao = try XCTUnwrap(motion("DATE-OBS= '2017-05-16'", "UTC-OBS = '01:45:43.705'", "EXPTIME =               1600.0", "RA      =       15.81168611111", "DEC     =      -55.12838888889",
                                        "TELRA   = '15:48:43.39'", "TELDEC  = '-55:08:01.95'", "SITELAT =             -32.3795", "SITELONG=               20.812"))
        XCTAssertEqual(try XCTUnwrap(saao.velocity), 5.555, accuracy: 0.025)
        // Without the place, the time of the day, or anything
        let geocentric = try XCTUnwrap(made(position + time))
        XCTAssertFalse(geocentric.hasPlace); XCTAssertEqual(geocentric.velocity!, plain.velocity!, accuracy: 0.5)
        XCTAssertNil(made(place + position + ["DATE-OBS= '2026-03-07'", "MJD     =                61106"]))
        XCTAssertNil(motion("OBJECT  = 'M31'"))
        XCTAssertNil(try XCTUnwrap(made(place + position + time + ["TELESCOP= 'HST'", "SPECSYS = 'BARYCENT'"])).velocity)
        XCTAssertEqual(made(place + position + time + ["SPECSYS = 'TOPOCENT'"])?.state, .absent)
        XCTAssertEqual(made(place + position + time + ["DOPCOR01= '7.3 all'"])?.state, .applied)
    }

    func testFittedLines() throws {
        let groups = SpectralLines.all, z = 0.01, x = (0..<4000).map { 4800 + Double($0) * 0.5 }
        func line(_ group: String, _ label: String) throws -> SpectralLines.Line { try XCTUnwrap(groups.first { $0.name == group }?.all.last { $0.label == label }) }
        let known = [try line("H", "Hβ"), try line("Nebular", "[O III]"), try line("H", "Hα")]
        func item(_ line: SpectralLines.Line, at center: Double, series: Int = 0, isKnown: Bool = true) throws -> FittedLines.Item {
            let y = spectrum(x, .gaussian, height: 3, center: center, fwhm: 9, noise: 0.05) { _ in 2 }
            let fit = try XCTUnwrap(LineFit(x: x, y: y, error: nil, range: center - 60...center + 60, shape: .gaussian))
            return .init(fit: fit, line: isKnown ? line : nil, redshift: isKnown ? line.redshift(at: fit.center, unit: "Å", isVacuum: false) : nil, series: series)
        }
        func place(_ line: SpectralLines.Line) throws -> Double { SpectralLines.air(try XCTUnwrap(line.position(unit: "Å", isVacuum: true)) * (1 + z)) }
        // Neither those of the sky, nor of another spectrum, nor unknown ones are in the mean
        let items = try known.map { try item($0, at: place($0)) } + [item(line("Sky", "O I"), at: 6363.78), item(known[0], at: 5000, series: 1), item(known[0], at: 5300, isKnown: false)]
        let lines = FittedLines(items: items, unit: "Å", isVacuum: false, isSpectrum: true), mean = try XCTUnwrap(lines.redshift(series: 0))
        XCTAssertEqual(mean.count, 3)
        XCTAssertLessThan(abs(mean.mean.value - z), 4 * mean.mean.error)
        XCTAssertNil(lines.redshift(series: 1))
        // Equal weights, and then values that differ by more than their errors
        let even = try XCTUnwrap(LineFit.Value.mean([.init(value: 1, error: 1), .init(value: 2, error: 1)])), far = try XCTUnwrap(LineFit.Value.mean([.init(value: 0, error: 1), .init(value: 10, error: 1)]))
        XCTAssertEqual(even.value, 1.5); XCTAssertEqual(even.error, 0.5.squareRoot(), accuracy: 1e-12)
        XCTAssertEqual(far.value, 5); XCTAssertEqual(far.error, 5, accuracy: 1e-12)

        let table = try lines.table(name: "lines"), hdu = try XCTUnwrap(table.hdus.last)
        // Not to be taken for a spectrum, having a flux
        XCTAssertNil(table.graphKind(of: hdu)); XCTAssertNil(table.plot(for: hdu))
        guard case .table(let rows, let columns) = hdu.content else { return XCTFail() }
        XCTAssertEqual(rows, 6); XCTAssertEqual(columns.count, 25)
        let text = lines.text.components(separatedBy: "\n").map { $0.components(separatedBy: "\t") }
        XCTAssertEqual(text.count, 7); XCTAssertEqual(Set(text.map(\.count)), [25])
        XCTAssertEqual(text[1][0], "Hβ"); XCTAssertEqual(text[6][0], ""); XCTAssertEqual(text[6][1], "")
        // A light curve has none of what is for wavelengths
        let curve = try FittedLines(items: [items[5]], unit: nil, isVacuum: false, isSpectrum: false).table(name: "peaks")
        XCTAssertNil(curve.plot(for: try XCTUnwrap(curve.hdus.last)))
    }

    func testBlendedLines() throws {
        let x = (0..<150).map { 6480 + Double($0) * 1.2 }, noise = noise(150)
        typealias Line = (height: Double, center: Double, fwhm: Double)
        func blend(_ lines: [Line], _ shape: LineFit.Shape = .gaussian) -> [Double] {
            x.indices.map { i in lines.reduce(2 + 0.001 * (x[i] - 6563)) { $0 + $1.height * shape.value((x[i] - $1.center) / $1.fwhm) } + 0.05 * noise[i] }
        }
        func fit(_ y: [Double], _ count: Int, _ shape: LineFit.Shape = .gaussian, sharesWidth: Bool = false) -> [LineFit] {
            LineFit.lines(x: x, y: y, error: nil, range: 6490...6640, model: .init(shape: shape, count: count, sharesWidth: sharesWidth))
        }
        // H alpha with [N II], where the lines overlap; also in absorption
        let nitrogen: [Line] = [(0.5, 6548.05, 14), (2, 6562.79, 14), (1.5, 6583.45, 14)]
        for (sign, shape) in [(1.0, LineFit.Shape.gaussian), (-0.5, .gaussian), (1, .lorentzian)] {
            for sharesWidth in [false, true] {
                let lines = nitrogen.map { ($0.height * sign, $0.center, $0.fwhm) as Line }, found = fit(blend(lines, shape), 3, shape, sharesWidth: sharesWidth)
                XCTAssertEqual(found.count, 3)
                for (line, its) in zip(lines, found) {
                    XCTAssertLessThan(abs(its.center.value - line.center), 4 * its.center.error)
                    XCTAssertLessThan(abs(its.fwhm.value - line.fwhm), 4 * its.fwhm.error)
                    XCTAssertLessThan(abs(its.flux.value - line.height * line.fwhm * shape.area), 4 * its.flux.error)
                    XCTAssertEqual(its.together, 3)
                }
                if sharesWidth { XCTAssertEqual(Set(found.map(\.fwhm.value)).count, 1) }
                XCTAssertEqual(LineFit.value(of: found, at: 6563), lines.reduce(2) { $0 + $1.height * shape.value((6563 - $1.center) / $1.fwhm) }, accuracy: 0.05)
            }
        }
        // No more lines than there are, and none in the noise
        XCTAssertEqual(fit(blend([(2, 6563, 14)]), 3).count, 1)
        XCTAssertEqual(fit(blend([(2, 6550, 12), (1, 6580, 12)]), 3).count, 2)
        XCTAssertEqual(fit(blend([]), 3).count, 0)
        // A narrow line over a broad one, which are the same line
        let both = fit(blend([(1, 6564, 60), (3, 6563, 8)]), 2)
        XCTAssertEqual(both.map { ($0.fwhm.value / 10).rounded() }.sorted(), [1, 6])
        func names(_ fits: [LineFit], _ known: [SpectralLines.Line?]? = nil) -> [String?] {
            SpectralLines.identify(fits, known: known ?? fits.map { _ in nil }, of: SpectralLines.all.filter { $0.name != "Sky" }, unit: "Å", isVacuum: false, redshift: 0).map { $0?.label }
        }
        XCTAssertEqual(names(both), ["Hα", "Hα"])
        let three = fit(blend(nitrogen), 3)
        XCTAssertEqual(names(three), ["[N II]", "Hα", "[N II]"])
        XCTAssertEqual(names(three, [nil, nil, SpectralLines.all[0].all[0]]), ["[N II]", "Hα", "Lyα"])
    }

    func testLineFitUsesErrorsAndRange() throws {
        let x = (0..<400).map(Double.init)
        var y = spectrum(x, .gaussian, height: 3, center: 150, fwhm: 12, noise: 0.03) { _ in 1 }
        // A stronger line outside of the range, a spike with a large error, a masked point and an undefined one
        for i in 250..<400 { y[i] += 50 * LineFit.Shape.gaussian.value((Double(i) - 300) / 10) }
        var error = [Double](repeating: 0.03, count: 400)
        (y[120], error[120]) = (100, 1000)
        (y[130], error[130]) = (500, 0)
        y[140] = .nan
        let fit = try XCTUnwrap(LineFit(x: x, y: y, error: error, range: 90...220, shape: .gaussian))
        XCTAssertEqual(fit.center.value, 150, accuracy: 0.1)
        XCTAssertEqual(fit.fwhm.value, 12, accuracy: 0.3)
        XCTAssertLessThan(fit.center.error, 0.1)
    }

    func testNoLineToFit() {
        let x = (0..<300).map(Double.init)
        let y = spectrum(x, .gaussian, height: 0, center: 0, fwhm: 1, noise: 0.1) { 5 + 0.01 * $0 }
        XCTAssertNil(LineFit(x: x, y: y, error: nil, range: 50...250, shape: .gaussian))
        XCTAssertNil(LineFit(x: x, y: y, error: nil, range: 50...53, shape: .gaussian))
        XCTAssertNil(LineFit(x: x, y: x.map { _ in 1 }, error: nil, range: 50...250, shape: .gaussian))
    }

    func testNarrowLineInManyPoints() throws {
        let x = (0..<100_000).map(Double.init)
        let y = spectrum(x, .gaussian, height: 4, center: 70_123, fwhm: 300, noise: 0.1) { _ in 1 }
        let fit = try XCTUnwrap(LineFit(x: x, y: y, error: nil, range: 0...99_999, shape: .gaussian))
        XCTAssertEqual(fit.center.value, 70_123, accuracy: 3)
        XCTAssertEqual(fit.fwhm.value, 300, accuracy: 6)
    }

    // MARK: Profiles and plots

    func testProfile() throws {
        // A slope, which the interpolation has to follow exactly: x + 1000 y at the centres of the pixels
        let slope = (0..<300 * 200).map { Double($0 % 300) + 1000 * Double($0 / 300) }
        let url = try write { self.image($0, [300, 200, 2], slope + slope.map { -$0 }, [], &$1) }
        let file = try FITSFile(url: url), hdu = file.hdus[0]
        let from = CGPoint(x: 290.5, y: 190.5), to = CGPoint(x: 10.5, y: 20.5)
        let (distances, values) = try file.readProfile(hdu, plane: 0, from: from, to: to)
        let length = hypot(280.0, 170.0)
        XCTAssertEqual(distances.count, Int(length.rounded()) + 1)
        XCTAssertEqual(try XCTUnwrap(distances.last), length, accuracy: 1e-9)
        for (distance, value) in zip(distances, values) {
            let t = distance / length
            XCTAssertEqual(value, 290 - 280 * t + 1000 * (190 - 170 * t), accuracy: 1e-6)
        }
        XCTAssertEqual(try file.readProfile(hdu, plane: 1, from: from, to: to).values[0], -190_290)
        // Along a row, over the whole width
        let row = try file.readProfile(hdu, plane: 0, from: CGPoint(x: 0.5, y: 3.5), to: CGPoint(x: 299.5, y: 3.5)).values
        XCTAssertEqual(row, (0..<300).map { 3000 + Double($0) })
        // Up to the very corners, and past them
        let edge = try file.readProfile(hdu, plane: 0, from: CGPoint(x: 300, y: 200), to: CGPoint(x: 310, y: 200)).values
        XCTAssertEqual(edge[0], 199_299)
        XCTAssertTrue(edge[1].isNaN)
    }

    func testWideProfile() throws {
        // Squares across the line, whose mean over offsets of -2...2 is 2, in a frame with an undefined pixel
        let pixels = (0..<100 * 100).map { i -> Double in i == 5030 ? .nan : pow(Double(i / 100) - 50, 2) + Double(i % 100) * 10 }
        let url = try write { self.image($0, [100, 100], pixels, [], &$1) }
        let file = try FITSFile(url: url), hdu = file.hdus[0]
        func values(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ width: Int) throws -> [Double] {
            try file.readProfile(hdu, plane: 0, from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2), width: width).values
        }
        let wide = try values(10.5, 50.5, 90.5, 50.5, 5)
        XCTAssertEqual(wide.count, 81)
        XCTAssertEqual(wide[0], 102, accuracy: 1e-9)
        XCTAssertEqual(wide[80], 902, accuracy: 1e-9)
        // Without the undefined one, which has the lowest value
        XCTAssertEqual(wide[20], 302.5, accuracy: 1e-9)
        // The same backwards, and an even width: offsets of half a pixel, each interpolated between 0 and 1
        XCTAssertEqual(try values(90.5, 50.5, 10.5, 50.5, 5).last!, 102, accuracy: 1e-9)
        XCTAssertEqual(try values(10.5, 50.5, 20.5, 50.5, 2)[0], 100.5, accuracy: 1e-9)
        // Partly outside of the image: only the rows inside count
        XCTAssertEqual(try values(10.5, 99.5, 20.5, 99.5, 3)[0], 100 + (49 * 49 + 48 * 48) / 2, accuracy: 1e-9)
        // Slanted, over many boxes: a plane keeps its values under averaging
        let slope = try write("slope.fits") { self.image($0, [400, 300], (0..<120_000).map { Double($0 % 400) + 3 * Double($0 / 400) }, [], &$1) }
        let other = try FITSFile(url: slope)
        let (distances, slanted) = try other.readProfile(other.hdus[0], plane: 0, from: CGPoint(x: 30.5, y: 30.5), to: CGPoint(x: 330.5, y: 230.5), width: 21)
        for (distance, value) in zip(distances, slanted) {
            let t = distance / hypot(300.0, 200.0)
            XCTAssertEqual(value, 30 + 300 * t + 3 * (30 + 200 * t), accuracy: 1e-6)
        }
    }

    func testProfileOverUndefinedPixels() throws {
        let url = try write { self.image($0, [5, 3], (0..<15).map { $0 == 7 ? .nan : Double($0) }, [], &$1) }
        let file = try FITSFile(url: url)
        let values = try file.readProfile(file.hdus[0], plane: 0, from: CGPoint(x: 0.5, y: 1.5), to: CGPoint(x: 4.5, y: 1.5)).values
        XCTAssertEqual(values.map(\.isNaN), [false, false, true, false, false])
        XCTAssertEqual(values[1], 6)
        // A single point
        XCTAssertEqual(try file.readProfile(file.hdus[0], plane: 0, from: CGPoint(x: 0.5, y: 0.5), to: CGPoint(x: 0.5, y: 0.5)).values, [0, 0])
    }

    // MARK: Radial profiles

    /// Round stars over a noisy background, at positions from the corner of the image. With `beta`, Moffat ones of the same FWHM.
    private func field(_ stars: [(x: Double, y: Double, peak: Double, sigma: Double)], beta: Double? = nil, undefined: Set<Int> = [],
                       isResampled: Bool = false) throws -> FITSFile {
        var seed: UInt64 = 1
        func noise() -> Double {
            // The sum of twelve uniform numbers is close enough to normal
            (0..<12).reduce(-6.0) { sum, _ in
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return sum + Double(seed >> 32) / 4294967296
            }
        }
        var background = (0..<100 * 100).map { _ in 2 * noise() }
        if isResampled {
            // Each pixel shares its noise with the neighbours
            background = background.indices.map { i in
                [0, 1, 100, 101].reduce(0) { $0 + background[(i + $1) % background.count] } / 2
            }
        }
        let pixels = (0..<100 * 100).map { i -> Double in
            let value = stars.reduce(100 + background[i]) { sum, star in
                let dx = Double(i % 100) + 0.5 - star.x, dy = Double(i / 100) + 0.5 - star.y
                let square = (dx * dx + dy * dy) / (2 * star.sigma * star.sigma)
                guard let beta else { return sum + star.peak * exp(-square) }
                return sum + star.peak * pow(1 + square / log(2.0) * (pow(2, 1 / beta) - 1), -beta)
            }
            return undefined.contains(i) ? .nan : value
        }
        return try FITSFile(url: write(UUID().uuidString) { self.image($0, [100, 100], pixels, [], &$1) })
    }

    private func radial(_ file: FITSFile, _ x: Double, _ y: Double, radius: Double = 15, reach: Double? = 7.5) throws -> RadialProfile {
        try file.readRadialProfile(file.hdus[0], plane: 0, around: CGPoint(x: x, y: y), radius: radius, reach: reach)
    }

    private func check(_ profile: RadialProfile, at x: Double, _ y: Double, accuracy: Double = 0.03, line: UInt = #line) {
        XCTAssertTrue(profile.isCentered, line: line)
        XCTAssertEqual(Double(profile.center.x), x, accuracy: accuracy, line: line)
        XCTAssertEqual(Double(profile.center.y), y, accuracy: accuracy, line: line)
    }

    func testRadialProfile() throws {
        let file = try field([(40.3, 55.8, 1000, 1.8)])
        let profile = try radial(file, 44, 53)
        check(profile, at: 40.3, 55.8)
        let fit = try XCTUnwrap(profile.fit)
        XCTAssertEqual(fit.fwhm, 2.3548 * 1.8, accuracy: 0.03)
        XCTAssertEqual(fit.amplitude, 1000, accuracy: 10)
        XCTAssertEqual(fit.background, 100, accuracy: 0.5)
        XCTAssertEqual(profile.medians[0], 1000, accuracy: 150)
        XCTAssertEqual(try XCTUnwrap(profile.medians.last), 100, accuracy: 2)
        XCTAssertEqual(Double(profile.values.count), .pi * 225, accuracy: 20)
        for (pixel, radius) in zip(profile.pixels, profile.radii) {
            XCTAssertEqual(hypot(Double(pixel.x - profile.center.x), Double(pixel.y - profile.center.y)), radius, accuracy: 1e-9)
        }

        // Sharp and wide ones
        for sigma in [0.9, 5.0] {
            let profile = try radial(field([(50.6, 50.2, 500, sigma)]), 52, 49, radius: 20)
            check(profile, at: 50.6, 50.2, accuracy: 0.06)
            XCTAssertEqual(try XCTUnwrap(profile.fit).fwhm, 2.3548 * sigma, accuracy: 0.12 * sigma)
        }
    }

    func testMoffatFit() throws {
        // As in stacked images of good seeing, where a Gaussian is far too wide
        for (beta, sigma) in [(2.5, 3.0), (4.0, 1.5)] {
            let profile = try radial(field([(50.3, 49.6, 1000, sigma)], beta: beta), 51, 50, radius: 20)
            check(profile, at: 50.3, 49.6)
            let fit = try XCTUnwrap(profile.fit)
            XCTAssertEqual(fit.fwhm, 2.3548 * sigma, accuracy: 0.02 * 2.3548 * sigma)
            XCTAssertEqual(fit.beta, beta, accuracy: 0.06 * beta)
            XCTAssertEqual(fit.amplitude, 1000, accuracy: 20)
            XCTAssertEqual(fit.background, 100, accuracy: 1)
            XCTAssertEqual(fit.value(at: fit.fwhm / 2), fit.background + fit.amplitude / 2, accuracy: 1e-6)
        }
        // A faint one does not tell the shape
        XCTAssertEqual(try XCTUnwrap(try radial(field([(50, 50, 12, 2)], beta: 3), 50, 50).fit).beta, .infinity)
    }

    func testLargeCircle() throws {
        // The core is a tiny part of all the pixels
        let profile = try radial(field([(50.3, 49.6, 1000, 1.5)]), 50, 50, radius: 45)
        XCTAssertEqual(try XCTUnwrap(profile.fit).fwhm, 2.3548 * 1.5, accuracy: 0.05)
        XCTAssertLessThanOrEqual(profile.pixels.count, 46 * 200)
        XCTAssertGreaterThan(profile.radii.filter { $0 < 3 }.count, 25)
    }

    func testCentringWithNeighbour() throws {
        // The faint one is taken when pointed at, in spite of the bright one, and is not pulled towards it
        let file = try field([(50.2, 50.7, 200, 1.5), (59.5, 50.5, 5000, 1.5)])
        check(try radial(file, 51.5, 50), at: 50.2, 50.7, accuracy: 0.1)
        check(try radial(file, 58, 51.5), at: 59.5, 50.5)
    }

    func testCentringWithoutSource() throws {
        let file = try field([(20, 20, 1000, 1.5)])
        let empty = try radial(file, 70, 70)
        XCTAssertFalse(empty.isCentered)
        XCTAssertEqual(empty.center, CGPoint(x: 70, y: 70))
        XCTAssertNil(empty.fit)
        // Asked not to, or too far from the star
        XCTAssertEqual(try radial(file, 21, 21, reach: nil).center, CGPoint(x: 21, y: 21))
        XCTAssertFalse(try radial(file, 31, 20).isCentered)

        for isResampled in [false, true] {
            let file = try field([], isResampled: isResampled)
            for i in 0..<25 {
                let profile = try radial(file, 18 + 16 * Double(i % 5), 18 + 16 * Double(i / 5), radius: 10, reach: 10)
                XCTAssertFalse(profile.isCentered, "\(i) \(isResampled)")
            }
        }
    }

    func testRadialProfileAtEdges() throws {
        // In the corner, and with undefined pixels at the side of the star
        check(try radial(field([(3.4, 2.6, 2000, 1.5)]), 4, 4), at: 3.4, 2.6)
        let file = try field([(50.5, 50.5, 1000, 2)], undefined: Set((0..<100).map { $0 * 100 + 56 }))
        let profile = try radial(file, 49, 51)
        check(profile, at: 50.5, 50.5, accuracy: 0.1)
        XCTAssertTrue(profile.values.allSatisfy(\.isFinite))
        XCTAssertThrowsError(try radial(file, -100, 50))
    }

    func testSeparation() throws {
        let url = try write {
            self.image($0, [4, 4], (0..<16).map(Double.init), ["CTYPE1  = 'RA---ARC'", "CTYPE2  = 'DEC--ARC'", "CRVAL1  = 359.9", "CRVAL2  = 60.0", "CRPIX1  = 1.0", "CRPIX2  = 1.0", "CDELT1  = -0.1", "CDELT2  = 0.1"], &$1)
        }
        let sky = try XCTUnwrap(SkyCoordinates(try FITSFile(url: url).hdus[0].header))
        let corner = CGPoint(x: 0.5, y: 0.5)
        XCTAssertEqual(try XCTUnwrap(sky.separation(from: corner, to: CGPoint(x: 3.5, y: 4.5))), 0.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(sky.separation(from: corner, to: CGPoint(x: -29.5, y: 0.5))), 3, accuracy: 1e-9)
    }

    func testAxis() {
        func labels(_ axis: PlotAxis, _ count: Int) -> [String] { axis.ticks(count: count).map(\.label) }
        XCTAssertEqual(labels(PlotAxis(0...1), 5), ["0.0", "0.2", "0.4", "0.6", "0.8", "1.0"])
        XCTAssertEqual(labels(PlotAxis(4990...7010), 4), ["5000", "6000", "7000"])
        let small = PlotAxis(0...3e-17)
        XCTAssertEqual(small.exponent, -17)
        XCTAssertEqual(labels(small, 3), ["0", "1", "2", "3"])
        XCTAssertEqual(small.position(small.ticks(count: 3)[3].value), 1, accuracy: 1e-9)

        let log = PlotAxis(1...1000, isLogarithmic: true)
        XCTAssertEqual(labels(log, 4), ["1", "10", "100", "1000"])
        XCTAssertEqual(labels(PlotAxis(1...20, isLogarithmic: true), 5), ["1", "2", "5", "10", "20"])
        XCTAssertEqual(labels(PlotAxis(850...13_000, isLogarithmic: true), 3), ["1000", "2000", "5000", "10000"])
        XCTAssertEqual(log.position(10), 1.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(log.value(at: log.position(50)), 50, accuracy: 1e-9)
        XCTAssertTrue(log.position(-1).isNaN)
        XCTAssertEqual(labels(PlotAxis(100...104, isLogarithmic: true), 4), ["100", "101", "102", "103", "104"])
        XCTAssertFalse(PlotAxis(-1...1, isLogarithmic: true).isLogarithmic)
    }

    func testAxisRange() {
        XCTAssertEqual(PlotAxis(covering: [.nan, 0, 100, .infinity]).range, -5...105)
        XCTAssertEqual(PlotAxis(covering: [7, 7]).range, 6.3...7.7)
        // Only of the points in sight, flat or undefined as they may be
        XCTAssertEqual(PlotAxis(covering: [([1, 2, 3, 4], [-50, 0, .nan, 100]), ([2, 9], [40, 1000])], over: 2...4).range, -5...105)
        XCTAssertEqual(PlotAxis(covering: [([1], [5])], over: 2...4).range, PlotAxis(covering: []).range)
        XCTAssertEqual(PlotAxis.range(of: [[3, .nan], [-2, 0.5, .infinity]], isLogarithmic: false), -2...3)
        XCTAssertEqual(PlotAxis.range(of: [[3, .nan], [-2, 0.5]], isLogarithmic: true), 0.5...3)
        XCTAssertEqual(PlotAxis.range(of: [[-3, -2]], isLogarithmic: true), -3...(-2))
        XCTAssertNil(PlotAxis.range(of: [[.nan], []], isLogarithmic: false))
        XCTAssertEqual(PlotAxis(covering: []).range.upperBound, 1.05)
        let log = PlotAxis(covering: [-5, 0, 1, 100], isLogarithmic: true)
        XCTAssertTrue(log.isLogarithmic && log.range.lowerBound < 1 && log.range.lowerBound > 0.5)
        XCTAssertFalse(PlotAxis(covering: [-5, -1], isLogarithmic: true).isLogarithmic)
    }

    func testReducedRuns() {
        // A hundred points in each column, with a spike and a gap
        var points = (0..<1000).map { CGPoint(x: Double($0) / 100, y: 1) }
        points[250].y = 50
        points[600].y = .nan
        let runs = reducedRuns(points)
        XCTAssertEqual(runs.count, 2)
        XCTAssertTrue(runs[0].contains(points[250]))
        XCTAssertEqual(runs[0].first, points[0])
        XCTAssertEqual(runs[1].last, points[999])
        XCTAssertLessThan(runs.joined().count, 45)
    }

    func testPointDensity() {
        let axis = PlotAxis(0...10)
        let few = PointDensity(x: [0, 9.9, 10, 5, .nan, 11], y: [0, 0, 10, .nan, 1, 1], xAxis: axis, yAxis: axis, columns: 2, rows: 2)
        XCTAssertEqual(few.counts, [1, 1, 0, 1])
        XCTAssertEqual(few.pointCount, 3)
        XCTAssertFalse(few.isCrowded)
        let flipped = PointDensity(x: [1], y: [1], xAxis: axis, yAxis: axis, isFlippedX: true, isFlippedY: true, columns: 2, rows: 2)
        XCTAssertEqual(flipped.counts, [0, 0, 0, 1])
        // Values that have no place on a logarithmic axis
        let log = PointDensity(x: [-1, 0, 2, 50], y: [1, 1, 1, 1], xAxis: PlotAxis(1...100, isLogarithmic: true), yAxis: axis, columns: 2, rows: 1)
        XCTAssertEqual(log.counts, [1, 1])

        // One value repeated does not set the scale
        let x = (0..<20_000).map { Double($0 % 1000) / 100 } + [Double](repeating: 5, count: 5000)
        let many = PointDensity(x: x, y: x.map { _ in 5 }, xAxis: axis, yAxis: axis, columns: 1000, rows: 1)
        XCTAssertTrue(many.isCrowded)
        XCTAssertLessThan(many.typicalHighest, 100)
        // The same number of points, each in its own place
        let apart = (0..<20_000).map { (Double($0 % 200) / 20, Double($0 / 200) / 10) }
        XCTAssertFalse(PointDensity(x: apart.map(\.0), y: apart.map(\.1), xAxis: axis, yAxis: axis, columns: 400, rows: 200).isCrowded)
    }

    // MARK: Catalogues

    func testPixelsOfPositions() throws {
        func sky(_ code: String, _ cards: [String] = []) throws -> SkyCoordinates {
            let url = try write(UUID().uuidString) {
                self.image($0, [4, 4], (0..<16).map(Double.init), ["CTYPE1  = 'RA---\(code)'", "CTYPE2  = 'DEC--\(code)'", "CRVAL1  = 359.9", "CRVAL2  = 60.0", "CRPIX1  = 400.0", "CRPIX2  = 600.0", "CD1_1   = -0.0009", "CD1_2   = 0.0003", "CD2_1   = 0.0002", "CD2_2   = 0.001"] + cards, &$1)
            }
            return try XCTUnwrap(SkyCoordinates(try FITSFile(url: url).hdus[0].header))
        }
        let sip = ["A_ORDER = 3", "B_ORDER = 3", "A_2_0   = 2.0E-5", "A_0_3   = 1.0E-8", "B_1_1   = -3.0E-5", "B_0_2   = 1.0E-5"]
        let tpv = ["PV1_0   = 0.001", "PV1_1   = 1.01", "PV1_4   = 0.02", "PV1_7   = 0.03", "PV2_1   = 0.99", "PV2_5   = -0.02", "PV2_11  = 0.01"]
        for (code, cards) in [("TAN", []), ("SIN", []), ("ARC", []), ("STG", []), ("ZEA", []), ("ZPN", ["PV2_1   = 1.0", "PV2_3   = 42.0"]),
                              ("TAN-SIP", sip), ("TPV", tpv)] {
            let sky = try sky(code, cards)
            for (x, y) in [(1.0, 1.0), (400, 600), (400, 601), (950, 20), (0.6, 1000.4), (1000, 1000)] {
                let at = try XCTUnwrap(sky.position(x: x, y: y))
                let back = try XCTUnwrap(sky.pixel(longitude: at.longitude, latitude: at.latitude, width: 1000, height: 1000), "\(code) \(x) \(y)")
                XCTAssertEqual(back.x, x, accuracy: 1e-4, code)
                XCTAssertEqual(back.y, y, accuracy: 1e-4, code)
            }
            let outside = try XCTUnwrap(sky.position(x: 1010, y: 500))
            XCTAssertNil(sky.pixel(longitude: outside.longitude, latitude: outside.latitude, width: 1000, height: 1000), code)
            // The other side of the sky, and all over it
            XCTAssertNil(sky.pixel(longitude: 179.9, latitude: -60, width: 1000, height: 1000), code)
            for longitude in stride(from: 10.0, to: 350, by: 10) {
                for latitude in stride(from: -90.0, through: 90, by: 10) {
                    XCTAssertNil(sky.pixel(longitude: longitude, latitude: latitude, width: 1000, height: 1000), code)
                }
            }
        }
        XCTAssertFalse(try sky("TAN").isB1950)
        XCTAssertTrue(try sky("TAN", ["EQUINOX = 1950.0"]).isB1950)
        XCTAssertFalse(try sky("TAN", ["EQUINOX = 1950.0", "RADESYS = 'ICRS'"]).isB1950)
    }

    func testPositionsInOtherSystems() throws {
        // By astropy, for a position in ICRS. Its galactic coordinates are by FK5, 0.02 arcseconds away
        for (type, more, longitude, latitude, accuracy) in [("", [], 150.1, 2.2, 1e-9), ("", ["RADESYS = 'FK4'", "EQUINOX = 1950.0"], 149.4536904, 2.4404948, 2e-4),
                                                              ("G", [], 236.8136647, 42.1026480, 1e-5), ("E", [], 151.4006548, -9.3764583, 2e-5)] as [(String, [String], Double, Double, Double)] {
            let names = type.isEmpty ? ["RA---TAN", "DEC--TAN"] : ["\(type)LON-TAN", "\(type)LAT-TAN"]
            let cards = ["CTYPE1  = '\(names[0])'", "CTYPE2  = '\(names[1])'", "CRVAL1  = \(longitude)", "CRVAL2  = \(latitude)", "CRPIX1  = 50.0", "CRPIX2  = 50.0", "CDELT1  = -0.001", "CDELT2  = 0.001"] + more
            let sky = try XCTUnwrap(SkyCoordinates(FITSHeader(cards: cards.map { FITSCard($0) })))
            let at = try XCTUnwrap(sky.pixel(ra: 150.1, dec: 2.2, width: 100, height: 100))
            XCTAssertEqual(at.x, 50, accuracy: accuracy / 0.001)
            XCTAssertEqual(at.y, 50, accuracy: accuracy / 0.001)
            let back = try XCTUnwrap(sky.equatorialPosition(x: at.x, y: at.y))
            XCTAssertEqual(back.ra, 150.1, accuracy: 1e-8)
            XCTAssertEqual(back.dec, 2.2, accuracy: 1e-8)
            XCTAssertNil(sky.pixel(ra: 151, dec: 2.2, width: 100, height: 100))
        }
    }

    func testCatalogueMarks() throws {
        let url = try write { fptr, status in
            self.image(fptr, [100, 50], [Double](repeating: 0, count: 5000), ["CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'", "CRVAL1  = 30.0", "CRVAL2  = 0.0", "CRPIX1  = 1.0", "CRPIX2  = 1.0", "CDELT1  = -0.001", "CDELT2  = 0.001"], &status)
            self.table(fptr, [("ID", "J", "", [1, 2]), ("_RAJ2000", "D", "deg", [1, 2]), ("_DEJ2000", "D", "deg", [1, 2]), ("x", "D", "", [1, 2]), ("y", "D", "", [1, 2])], rows: 2, &status)
        }
        let file = try FITSFile(url: url), columns = try XCTUnwrap(file.hdus.last).content.columns
        func names(_ kind: PositionKind, isEquatorial: Bool = true) -> [String]? {
            kind.columns(in: columns, isEquatorial: isEquatorial).map { [columns[$0.x].name, columns[$0.y].name] }
        }
        XCTAssertEqual(names(.sky), ["_RAJ2000", "_DEJ2000"])
        XCTAssertEqual(names(.pixels), ["x", "y"])
        XCTAssertNil(names(.sky, isEquatorial: false))

        let sky = SkyCoordinates(file.hdus[0].header)
        func marks(_ x: [Double], _ y: [Double], _ kind: PositionKind, units: (String?, String?) = (nil, nil), passing: [Bool]? = nil) -> CatalogueMarks {
            CatalogueMarks(x: x, y: y, units: units, kind: kind, passing: passing, sky: sky, width: 100, height: 50)
        }
        // The centre of the first pixel is at a half from the corner
        XCTAssertEqual(marks([1, 100.5, 101, .nan, 50], [1, 50.5, 1, 1, 10], .pixels).points, [[0.5, 0.5], [100, 50], [49.5, 9.5]])
        XCTAssertEqual(marks([0], [0], .pixelsFromZero).points, [[0.5, 0.5]])
        let some = marks([1, 2, 3], [1, 2, 3], .pixels, passing: [false, true, true])
        XCTAssertEqual(some.rows, [1, 2])
        XCTAssertEqual(some.indices(of: [0, 2, 7]), [1])
        XCTAssertEqual(some.indices(of: []), [])
        XCTAssertEqual(some.nearest(to: CGPoint(x: 2.4, y: 2.6), within: 1), 1)
        XCTAssertNil(some.nearest(to: CGPoint(x: 10, y: 10), within: 1))
        XCTAssertEqual(marks([30, 31], [0, 0], .sky).points, [[0.5, 0.5]])
        XCTAssertEqual(marks([2], [0], .sky, units: ("h", "deg")).points, [[0.5, 0.5]])
        XCTAssertEqual(marks([Double.pi / 6], [0], .sky, units: ("rad", "rad")).points.count, 1)
    }

    // MARK: Other formats

    /// The names of the columns with their formats, and the cells as they are shown.
    private func other(_ name: String, _ content: String) throws -> (columns: [String], rows: [[String]], file: FITSFile) {
        let url = directory.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.last)
        guard case .table(let count, let columns) = hdu.content else { throw XCTSkip("Not a table") }
        let cells = try file.readText(hdu, columns: columns, rows: Array(0..<count))
        return (columns.map { "\($0.name) \($0.format)" + ($0.unit.map { " \($0)" } ?? "") }, (0..<count).map { row in cells.map { $0[row] } }, file)
    }

    func testCommaSeparated() throws {
        let table = try other("some.csv", "\u{feff}SOURCE_ID,ra,name,mag,flag,long\r\n4611686018427387905,10.50,\"Vega, \"\"A\"\"\",1.5,True,123456789012345678901\r\n2,1e1,é,,False,1\r\n\r\n3,-3,\"two\nlines\",nan,,2")
        XCTAssertEqual(table.columns, ["SOURCE_ID 1K", "ra 1D", "name 9A", "mag 1D", "flag 1L", "long 21A"])
        XCTAssertEqual(table.rows.map { $0[0] }, ["4611686018427387905", "2", "3"])
        XCTAssertEqual(table.rows.map { $0[1] }, ["10.5", "10.0", "-3.0"])
        XCTAssertEqual(table.rows.map { $0[2] }, ["Vega, \"A\"", "é", "two\nlines"])
        XCTAssertEqual(table.rows[0][5], "123456789012345678901")
        XCTAssertEqual(table.file.hdus[1].name, "some")
        XCTAssertNil(table.file.problem)
        XCTAssertTrue(table.file.isConverted)
        // And what is done with any other table
        let file = table.file, hdu = file.hdus[1]
        XCTAssertEqual(try file.rows(of: hdu, matching: "mag > 1 && flag"), [true, false, false])
        XCTAssertEqual(try file.rows(of: hdu, matching: "SOURCE_ID == 4611686018427387905"), [true, false, false])
        XCTAssertEqual(try file.rows(of: hdu, matching: "isnull(mag)"), [false, true, true])

        // Undefined integers
        let some = try other("null.csv", "a;b\n1;x\n;y\nNULL;z\n4;-")
        XCTAssertEqual(some.columns, ["a 1J", "b 1A"])
        XCTAssertTrue(try some.file.readValues(some.file.hdus[1].content.columns[0], of: some.file.hdus[1])[1].isNaN)
        XCTAssertEqual(some.rows.map { $0[1] }, ["x", "y", "z", "-"])
        // A line that is too short, and one that is too long
        let odd = try other("odd.csv", "a,b\n1,2\n3\n4,5,6\n7,8,\n" + String(repeating: "1,1\n", count: 10))
        XCTAssertEqual(odd.file.problem, "2 lines do not have 2 values")
        XCTAssertEqual(odd.rows[3], ["7", "8"])
        XCTAssertThrowsError(try other("empty.csv", "\n\n"))
    }

    func testTextTables() throws {
        // With no names at all, in a comment, and in a line of their own
        XCTAssertEqual(try other("a.txt", "  1  2.5  Vega\n 10 -3.0  Deneb\n").columns, ["col1 1J", "col2 1D", "col3 5A"])
        XCTAssertEqual(try other("b.txt", "# made by hand\n# x y\n1 2\n3 4\n# end\n").columns, ["x 1J", "y 1J"])
        let quoted = try other("c.dat", "name\t mag\n\"a b\"\t1\nc\t2\n")
        XCTAssertEqual(quoted.columns, ["name 3A", "mag 1J"])
        XCTAssertEqual(quoted.rows, [["a b", "1"], ["c", "2"]])

        let sextractor = try other("d.cat", "#   1 NUMBER                 Running object number\n#   2 FLUX_APER              Flux vector within apertures      [count]\n#   4 ALPHA_J2000            Right ascension (J2000)      [deg]\n  1  10.5 20.5 150.1\n  2  11.5 21.5 150.2\n")
        XCTAssertEqual(sextractor.columns, ["NUMBER 1J", "FLUX_APER 1D count", "FLUX_APER_1 1D count", "ALPHA_J2000 1D deg"])

        let vizier = try other("e.tsv", "#Name: II/246\nRAJ2000\tDEJ2000\t2MASS\ndeg\tdeg\t \n----------\t----------\t----------------\n10.5\t-1.5\t00420000-0130000\n11.5\t \t00460000-0130000\n")
        XCTAssertEqual(vizier.columns, ["RAJ2000 1D deg", "DEJ2000 1D deg", "2MASS 16A"])
        XCTAssertEqual(vizier.rows.count, 2)
        XCTAssertEqual(vizier.rows[0][2], "00420000-0130000")

        let ecsv = try other("f.ecsv", "# %ECSV 1.0\n# ---\n# datatype:\n# - {name: ra, unit: deg, datatype: float64}\n# - {name: id, datatype: string}\n# - {name: 'pm x', unit: mas / yr, datatype: float32}\n# schema: astropy-2.0\nra id \"pm x\"\n1.0 007 \"\"\n2.0 008 1.5\n")
        XCTAssertEqual(ecsv.columns, ["ra 1D deg", "id 3A", "pm x 1D mas / yr"])
        XCTAssertEqual(ecsv.rows.map { $0[1] }, ["007", "008"])
    }

    func testVOTables() throws {
        // As astropy writes the same table
        func file(_ data: String) -> String {
            """
            <?xml version="1.0"?><!-- <TABLE> --><VOTABLE xmlns:v="x"><RESOURCE><TABLE name="a &gt; b">
            <FIELD datatype="long" name="SOURCE_ID"><DESCRIPTION>An  identifier</DESCRIPTION></FIELD><FIELD datatype="double" name="ra" unit="deg"/>
            <FIELD datatype="double" name="dec" unit='deg'/><FIELD arraysize="6" datatype="unicodeChar" name="name"/>
            <FIELD datatype="float" name="mag"/><FIELD datatype="bit" name="flag"/><FIELD arraysize="2" datatype="double" name="arr"/>
            <DATA>\(data)</DATA></TABLE></RESOURCE></VOTABLE>
            """
        }
        let binary = "QAAAAAAAAAFAJQAAAAAAAL/4AAAAAAAAAFYAZQBnAGEAIABBP8AAAAgAAAAAAAAAAD/wAAAAAAAAAAAAAAAAAAJAJgAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAf8AAAABAAAAAAAAAAEAIAAAAAAAAAAAAAAAAAANAKIAAAAAAAEAIAAAAAAAAAHgALAAiAHkAIgAAQEAAAAhAEAAAAAAAAEAUAAAAAAAA"
        let binary2 = "AEAAAAAAAAABQCUAAAAAAAC/+AAAAAAAAABWAGUAZwBhACAAQT/AAAAIAAAAAAAAAAA/8AAAAAAAAAgAAAAAAAAAAkAmAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAEAAAAAAAAAAQAgAAAAAAAAAAAAAAAAAAANAKIAAAAAAAEAIAAAAAAAAAHgALAAiAHkAIgAAQEAAAAhAEAAAAAAAAEAUAAAAAAAA"
        let text = "<TABLEDATA><TR><TD>4611686018427387905</TD><TD> 10.5 </TD><TD>-1.5</TD><TD>Vega A</TD><TD>1.5</TD><TD>1</TD><TD>0 1</TD></TR><v:TR><v:TD>2</v:TD><TD>11</TD><TD>2</TD><TD/><TD></TD><TD>0</TD><TD>2 3</TD></v:TR><TR><TD>3</TD><TD>12.25</TD><TD>3</TD><TD>x,&quot;<![CDATA[y\"]]></TD><TD>3</TD><TD>1</TD><TD>4 5</TD></TR></TABLEDATA>"
        for (kind, data) in [("text", text), ("binary", "<BINARY><STREAM encoding=\"base64\">\(binary)</STREAM></BINARY>"),
                             ("binary2", "<BINARY2><STREAM encoding='base64'>\n\(binary2)\n</STREAM></BINARY2>")] {
            let table = try other("a.vot", file(data))
            XCTAssertEqual(table.columns, ["SOURCE_ID 1K", "ra 1D deg", "dec 1D deg", "name 6A", "mag 1E", "flag 1L", "arr 2D"], kind)
            XCTAssertEqual(table.rows.map { $0[0] }, ["4611686018427387905", "2", "3"], kind)
            XCTAssertEqual(table.rows.map { $0[2] }, ["-1.5", "2.0", "3.0"], kind)
            XCTAssertEqual(table.rows.map { $0[3] }, ["Vega A", "-", "x,\"y\""], kind)
            XCTAssertEqual(table.rows.map { $0[5] }, ["T", "F", "T"], kind)
            XCTAssertEqual(table.rows.map { $0[6] }, ["0.0, 1.0", "2.0, 3.0", "4.0, 5.0"], kind)
            let hdu = table.file.hdus[1]
            XCTAssertEqual(try table.file.rows(of: hdu, matching: "isnull(mag)"), [false, true, false], kind)
            XCTAssertEqual(hdu.name, "a > b")
            XCTAssertEqual(hdu.header.string("TCOMM1"), "An identifier")
        }
        // Values of any length, and undefined integers with a number for them
        let lists = try other("b.xml", "<VOTABLE><TABLE><FIELD name='n' datatype='int'><VALUES null='-1'/></FIELD><FIELD name='s' datatype='char' arraysize='*'/><FIELD name='v' datatype='short' arraysize='*'/><DATA><BINARY><STREAM encoding='base64'>/////wAAAAJhYgAAAAIAAQAC</STREAM></BINARY></DATA></TABLE></VOTABLE>")
        XCTAssertEqual(lists.columns, ["n 1J", "s 2A", "v 1QJ(2)"])
        XCTAssertEqual(lists.rows, [["", "ab", "1, 2"]].map { [lists.rows[0][0]] + $0.dropFirst() })
        XCTAssertEqual(try lists.file.rows(of: lists.file.hdus[1], matching: "isnull(n)"), [true])
        XCTAssertEqual(lists.file.hdus[1].name, "Table 1")
        XCTAssertThrowsError(try other("c.vot", file("<BINARY><STREAM encoding='base64'>QAAA</STREAM></BINARY>")))
        XCTAssertThrowsError(try other("d.vot", "<VOTABLE><RESOURCE><INFO name='QUERY_STATUS' value='ERROR'>No</INFO></RESOURCE></VOTABLE>"))
        XCTAssertThrowsError(try other("e.xml", "<html></html>"))
        // Damaged ones are to be refused, and not to crash or go on forever
        func damaged(_ inside: String) -> String { "<VOTABLE><RESOURCE><TABLE><FIELD name='a' \(inside)</TABLE></RESOURCE></VOTABLE>" }
        let stream = "<STREAM encoding='base64'>AAAAAAAAAAA=</STREAM>"
        for field in ["datatype='int' arraysize='0'", "datatype='int' arraysize='9223372036854775807x2'", "datatype='int' arraysize='4294967296x4294967296'", "datatype='bit' arraysize='-5'"] {
            XCTAssertThrowsError(try other("f.vot", damaged("\(field)/><DATA><BINARY>\(stream)</BINARY></DATA>")), field)
        }
        XCTAssertThrowsError(try other("g.vot", damaged("datatype='int' arraysize='9223372036854775807'/><DATA><TABLEDATA><TR/></TABLEDATA></DATA>")))
        XCTAssertThrowsError(try other("h.vot", damaged("datatype='int'/>\(stream)")))
        XCTAssertThrowsError(try other("i.vot", damaged("datatype='int'/><DATA><FIELD name='b' datatype='int'/><BINARY>\(stream)</BINARY></DATA>")))
        XCTAssertEqual(try other("j.vot", damaged("datatype='int' arraysize='1x2'/><DATA><BINARY>\(stream)</BINARY></DATA>")).rows, [["0, 0"]])
    }

    func testCompressedText() throws {
        // By gzip, with the name of the file in it
        let url = directory.appendingPathComponent("a.csv.gz")
        let data = try XCTUnwrap(Data(base64Encoded: "H4sICF+GLWsAA2EuY3N2ACtK1ElJTeYy1DPVMeIy1jHhAgCFWbabEQAAAA=="))
        try data.write(to: url)
        let file = try FITSFile(url: url)
        XCTAssertEqual(file.hdus.last?.name, "a")
        XCTAssertEqual(file.hdus.last?.content.columns.map(\.name), ["ra", "dec"])
        // Of two parts, the second with a header too
        try (data + data).write(to: url)
        guard case .table(let rows, _)? = try FITSFile(url: url).hdus.last?.content else { return XCTFail("Not a table") }
        XCTAssertEqual(rows, 5)
        try data.prefix(data.count - 12).write(to: url)
        XCTAssertThrowsError(try FITSFile(url: url))
    }

    func testParquet() throws {
        func open(_ name: String, _ text: String) throws -> (file: FITSFile, hdu: FITSHDU, columns: [FITSColumn], url: URL) {
            let url = directory.appendingPathComponent(name)
            try XCTUnwrap(Data(base64Encoded: text)).write(to: url)
            let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.last)
            return (file, hdu, hdu.content.columns, url)
        }
        // Written by pyarrow: compressed by Snappy, in two groups of rows, with structures and lists
        let some = try open("some.parquet", "UEFSMRUEFXAVVEwVDhUAEgAAOAQBAAUBBEACBQcIAEADDQgABA0IAAUNCDwGAAAAAAAAQAcAAAAAAABAFQAVFhUaLBUOFRAVBhUGHAAAAAsoAgAAAA4BAwOIxhoVBBVgFTxMFQwVABIAADAAADIBAATgPwkPAOgNCADwDQgk9D8AAAAAAAD4PxUAFRYVGiwVDhUQFQYVBhwAAAALKAIAAAADfQMDiMYCFQQVOBU2TBUIFQASAAAcGAMAAADDqTAJBzgxAwAAAMOpMwMAAADDqTIVABUUFRgsFQ4VEBUGFQYcAAAACiQCAAAAA3sCAyQNFQAVDhUSLBUOFQAVBhUGHAAAAAcYAgAAAAN3LRUEFXAVbEwVDhUAEgAAODD6/ATIkf////rsAMuTAQgM3PzNlQEIDMz40JcBCAy89NOZAQg4rPDWm/////qc7Nmd////FQAVFhUaLBUOFRAVBhUGHAAAAAsoAgAAAA4BAwOIxhoVBBU4FTxMFQ4VABIAABxs9vH///fx///48f//+fH///rx///78f///PH//xUAFRYVGiwVDhUQFQYVBhwAAAALKAIAAAAOAQMDiMYaFQQVcBVMTBUOFQASAAA4AP8NAQD+DQgA/Q0IAPwNCAD7DQg8+v/////////5/////////xUAFRYVGiwVDhUQFQYVBhwAAAALKAIAAAAOAQMDiMYaFQQVsAEVZkwVFhUAEgAAWAAAMgEABPA/CQ8A+A0IBABACRAABA0IAAgNCAAQDQgAEg0IABQNCCQWQAAAAAAAABhAFQAVNBU2LBUcFRAVBhUGHAAAABocAwAAAAWqKgUBBzT7v/8LBAUQMlR2mAoAABUEFZABFZYBTBUkFQASAABI8EcAAAAAAQAAAAIAAAADAAAABAAAAAUAAAAGAAAABwAAAAgAAAAJAAAACgAAAAsAAAAMAAAADQAAAA4AAAAPAAAAEAAAABEAAAAVABWCARWEASwVchUQFQYVBhwAAABBNAoAAAAF/PsYAQX49xoBAQ64A/3/KAMD9P8qAwUPIIhBijkIBDFIMQcltVhzD0YQxCDFHASCGKSYg5JarLkHIwAVBBVwFVJMFQ4VABIAADgAAA0BBJqZAQEEuT8JCAjJPzMFAQDTDRAE2T8JJyTgPzMzMzMzM+M/FQAVFhUaLBUOFRAVBhUGHAAAAAsoAgAAAA4CAwOIxhoVBBUeFSJMFQYVABIAAA84AQAAAGcBAAAAcgEAAABpFQAVFBUYLBUOFRAVBhUGHAAAAAokAgAAAA4CAgMkCRUEFSAVJEwVBBUAEgAAEDwAAAAAEEztQAAAAAAwTO1AFQAVKhUuLBUSFRAVBhUGHAAAABVQAwAAAAWIAAcAAAAFIRmSAQAAAQMkFQQVYhVOTBUOFQASAAAxGAMAAAAA/wAJBwABCQcAAgkHAAMJBzgEAwAAAAD/BQMAAAAA/wYVABUWFRosFQ4VEBUGFQYcAAAACygCAAAADgEDA4jGGhUEFVAVREwVChUAEgAAKAQIAAUBBEAJBQcIAEAKDQg8CwAAAAAAAEAMAAAAAAAAQBUAFRYVGiwVChUQFQYVBhwAAAALKAIAAAAKAQMDiEYAFQQVQBU2TBUIFQASAAAgAAAFAQT8PwUHCAACQAkIJARAAAAAAAAABkAVABUUFRgsFQoVEBUGFQYcAAAACiQCAAAAAx0CA+QAFQQVOBU2TBUIFQASAAAcGAMAAADDqTAJBzgxAwAAAMOpMgMAAADDqTMVABUUFRgsFQoVEBUGFQYcAAAACiQCAAAAAx4CA+QAFQAVDhUSLBUKFQAVBhUGHAAAAAcYAgAAAAoBChUEFVAVUEwVChUAEgAAKDD6jOjcn/////p85N+hAQgMbODiowEIOFzc5aX////6TNjop////xUAFRYVGiwVChUQFQYVBhwAAAALKAIAAAAKAQMDiEYAFQQVKBUsTBUKFQASAAAUTP3x///+8f////H//wDy//8B8v//FQAVFhUaLBUKFRAVBhUGHAAAAAsoAgAAAAoBAwOIRgAVBBVQFUBMFQoVABIAACgE+P8JAQD3CQcE//YNCDz1//////////T/////////FQAVFhUaLBUKFRAVBhUGHAAAAAsoAgAAAAoBAwOIRgAVBBWQARVcTBUSFQASAABIAAAFAQQcQAUHBAAeDQgAIA0IACENCAAiDQgAJA0IACUNCCQmQAAAAAAAACdAFQAVNBU2LBUUFRAVBhUGHAAAABocAwAAAAWqAgUBBzT/+w8ABAUQMlR2CAAAABUEFZABFZYBTBUkFQASAABI8EcAAAAAAQAAAAIAAAADAAAABAAAAAUAAAAGAAAABwAAAAgAAAAJAAAACgAAAAsAAAAMAAAADQAAAA4AAAAPAAAAEAAAABEAAAAVABVYFVosFTwVEBUGFQYcAAAALCgHAAAABfj3GgECAAELcAP0/yoDAgAFCSCIQYo5CAQxSDEHJbVYcw9GAAAAFQQVUBVMTBUKFQASAAAoAGYFAQzmP5qZAQEM6T/NzAEBROw/AAAAAAAA8D+amZmZmZnxPxUAFRYVGiwVChUQFQYVBhwAAAALKAIAAAAKAgMDiEYAFQQVHhUiTBUGFQASAAAPOAEAAAByAQAAAGkBAAAAZxUAFRQVGCwVChUQFQYVBhwAAAAKJAIAAAAKAgIDJAEVBBUgFSRMFQQVABIAABA8AAAAABBM7UAAAAAAMEztQBUAFSIVJiwVDhUQFQYVBhwAAAARQAIAAAADRAQAAAADJEMSAQMkFQQVRhU+TBUKFQASAAAjGAMAAAAA/wcJBwAICQc4CQMAAAAA/woDAAAAAP8LFQAVFhUaLBUKFRAVBhUGHAAAAAsoAgAAAAoBAwOIRgAVBBn8FjUAGAZzY2hlbWEVGAAVBCUCGAJpZAAVCiUCGAJyYQAVDCUCGARuYW1lJQBMHAAAABUAJQIYBGZsYWcAFQQlAhgEd2hlbiUSTIwSHBwAAAAAABUCJQIYA2RheSUMTGwAAAAVBCUCGANiaWclHEysE0ASAAAANQIYBHBhaXIVAhUGTDwAAAA1BBgEbGlzdBUCABUKJQIYB2VsZW1lbnQANQIYBHNvbWUVAhUGTDwAAAA1BBgEbGlzdBUCABUCJQIYB2VsZW1lbnQANQIYA29iahUEABUKJQIYA21hZwAVDCUCGARiYW5kJQBMHAAAADUCGAJsYxUCFQZMPAAAADUEGARsaXN0FQIANQIYB2VsZW1lbnQVAgAVCiUCGANtamQAFQwlAhgEYmxvYgAWGBksGdwmABwVBBk1AAYQGRgCaWQVAhYOFsgBFrABJngmCCksFQQVABUCABUAFRAVAgA8KQYZJgAOAAAAJgAcFQoZNQAGEBkYAnJhFQIWDha4ARaYASaQAia4ASksFQQVABUCABUAFRAVAgA8KQYZJgIMAAAAJgAcFQwZNQAGEBkYBG5hbWUVAhYOFo4BFpABJqIDJtACKSwVBBUAFQIAFQAVEBUCADwWJBkGGSYCDAAAACYAHBUAGSUGABkYBGZsYWcVAhYOFjQWOCbgA0kcFQAVABUCADwpBhkmAgwAAAAmABwVBBk1AAYQGRgEd2hlbhUCFg4WyAEWyAEmoAUmmAQpLBUEFQAVAgAVABUQFQIAPCkGGSYADgAAACYAHBUCGTUABhAZGANkYXkVAhYOFpABFpgBJrgGJuAFKSwVBBUAFQIAFQAVEBUCADwpBhkmAA4AAAAmABwVBBk1AAYQGRgDYmlnFQIWDhbIARaoASbgByb4BiksFQQVABUCABUAFRAVAgA8KQYZJgAOAAAAJgAcFQoZNQAGEBk4BHBhaXIEbGlzdAdlbGVtZW50FQIWHBaoAhbgASakCSagCCksFQQVABUCABUAFRAVAgA8KSYODhlGAAAGFgAAACYAHBUCGTUABhAZOARzb21lBGxpc3QHZWxlbWVudBUCFnIW3AIW5AImtgsmgAopLBUEFQAVAgAVABUQFQIAPCkmDmQZRgIEAGwAAAAmABwVChk1AAYQGSgDb2JqA21hZxUCFg4WyAEWrgEm0g0m5AwpLBUEFQAVAgAVABUQFQIAPCkGGTYAAA4AAAAmABwVDBk1AAYQGSgDb2JqBGJhbmQVAhYOFnQWfCbQDiaSDiksFQQVABUCABUAFRAVAgA8Fg4ZBhk2AAAOAAAAJgAcFQoZNQAGEBlIAmxjBGxpc3QHZWxlbWVudANtamQVAhYSFowBFpQBJs4PJo4PKSwVBBUAFQIAFQAVEBUCADwpJg4EGVYABgAADAAAACYAHBUMGTUABhAZGARibG9iFQIWDha6ARaqASaMESaiECksFQQVABUCABUAFRAVAgA8FioZBhkmAA4AAAAW6BIWDiYIFsQRABncJgAcFQQZNQAGEBkYAmlkFQIWChaoARagASasEibMESksFQQVABUCABUAFRAVAgA8KQYZJgAKAAAAJgAcFQoZNQAGEBkYAnJhFQIWChaWARaQASa+EybsEiksFQQVABUCABUAFRAVAgA8KQYZJgIIAAAAJgAcFQwZNQAGEBkYBG5hbWUVAhYKFo4BFpABJs4UJvwTKSwVBBUAFQIAFQAVEBUCADwWGBkGGSYCCAAAACYAHBUAGSUGABkYBGZsYWcVAhYKFjQWOCaMFUkcFQAVABUCADwpBhkmAAoAAAAmABwVBBk1AAYQGRgEd2hlbhUCFgoWqAEWrAEmsBYmxBUpLBUEFQAVAgAVABUQFQIAPCkGGSYACgAAACYAHBUCGTUABhAZGANkYXkVAhYKFoABFogBJrgXJvAWKSwVBBUAFQIAFQAVEBUCADwpBhkmAAoAAAAmABwVBBk1AAYQGRgDYmlnFQIWChaoARacASbUGCb4FyksFQQVABUCABUAFRAVAgA8KQYZJgAKAAAAJgAcFQoZNQAGEBk4BHBhaXIEbGlzdAdlbGVtZW50FQIWFBaIAhbWASaOGiaUGSksFQQVABUCABUAFRAVAgA8KSYKChlGAAACEgAAACYAHBUCGTUABhAZOARzb21lBGxpc3QHZWxlbWVudBUCFjwWrgIWtgImoBwm6hopLBUEFQAVAgAVABUQFQIAPCkmCjIZRgQCADYAAAAmABwVChk1AAYQGSgDb2JqA21hZxUCFgoWqAEWqAEmiB4moB0pLBUEFQAVAgAVABUQFQIAPCkGGTYAAAoAAAAmABwVDBk1AAYQGSgDb2JqBGJhbmQVAhYKFnQWfCaGHybIHiksFQQVABUCABUAFRAVAgA8FgoZBhk2AAAKAAAAJgAcFQoZNQAGEBlIAmxjBGxpc3QHZWxlbWVudANtamQVAhYOFoQBFowBJoQgJsQfKSwVBBUAFQIAFQAVEBUCADwpJgoEGVYAAgAADAAAACYAHBUMGTUABhAZGARibG9iFQIWChaeARaaASaqISbQICksFQQVABUCABUAFRAVAgA8Fh4ZBhkmAAoAAAAWxBAWCibMERaeEAAoIHBhcnF1ZXQtY3BwLWFycm93IHZlcnNpb24gMjQuMC4wGdwcAAAcAAAcAAAcAAAcAAAcAAAcAAAcAAAcAAAcAAAcAAAcAAAcAAAA9gcAAFBBUjE=")
        XCTAssertEqual(some.columns.map { "\($0.name) \($0.format)" }, ["id 1K", "ra 1D", "name 3A", "flag 1L", "when 23A", "day 10A", "big 20A", "pair 2D", "some 1QJ(18)", "obj.mag 1D", "obj.band 1A", "lc.mjd 1QD(2)", "blob 1QB(3)"])
        XCTAssertEqual(some.hdu.name, "some")
        let rows = try some.file.readText(some.hdu, columns: some.columns, rows: [0, 1, 2, 3, 11])
        XCTAssertEqual(rows, [
            ["4611686018427387905", "4611686018427387906", "4611686018427387907", "4611686018427387908", "4611686018427387916"],
            ["0.0", "nan", "0.5", "0.75", "2.75"], ["é0", "é1", "-", "é3", "é3"], ["T", "F", "T", "N", "F"],
            ["1955-01-01T00:00:00.250", "1955-04-11T00:00:00.250", "1955-07-20T00:00:00.250", "1955-10-28T00:00:00.250", "1958-01-05T00:00:00.250"],
            ["1960-02-29", "1960-03-01", "1960-03-02", "1960-03-03", "1960-03-11"],
            ["18446744073709551615", "18446744073709551614", "18446744073709551613", "18446744073709551612", "18446744073709551604"],
            ["0.0, nan", "1.0, 1.5", "2.0, 2.5", "3.0, nan", "11.0, 11.5"],
            ["", "0, 1, 2, … [9]", "0, 1, 2, … [18]", "", ""],
            ["0.0", "0.1", "0.2", "0.3", "1.1"], ["g", "r", "i", "g", "i"], ["", "60000.5", "60000.5, 60001.5", "", "60000.5, 60001.5"],
            [String](repeating: "[3 bytes]", count: 5),
        ])

        // By Zstandard, with the other encodings
        let packed = try open("packed.parquet", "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")
        XCTAssertEqual(try packed.file.readValues(packed.columns[0], of: packed.hdu).reduce(0, +), 792750)
        XCTAssertEqual(try packed.file.readValues(packed.columns[2], of: packed.hdu).filter(\.isFinite).reduce(0, +), 127840.75)
        XCTAssertEqual(try packed.file.readText(packed.hdu, columns: [packed.columns[1]], rows: Array(0..<1500))[0], (0..<1500).map { "star \($0 * $0 % 97) of \($0 % 13)" })

        // The unit and the description are from astropy
        let units = try open("units.parquet", "UEFSMRUEFSAVJEwVBBUAEgAAEDwAAAAAAAAlQAAAAAAAACZAFQAVEhUWLBUEFRAVBhUGHBgIAAAAAAAAJkAYCAAAAAAAACVAFgAoCAAAAAAAACZAGAgAAAAAAAAlQBERAAAACSACAAAABAEBAwIVBBksNQAYBnNjaGVtYRUCABUKJQIYAnJhABYEGRwZHCYAHBUKGTUABhAZGAJyYRUCFgQWzAEW1AEmSCYIHBgIAAAAAAAAJkAYCAAAAAAAACVAFgAoCAAAAAAAACZAGAgAAAAAAAAlQBERABksFQQVABUCABUAFRAVAgA8KQYZJgAEAAAAFswBFgQmCBbUAQAZLBgPdGFibGVfbWV0YV95YW1sGGNkYXRhdHlwZToKLSB7bmFtZTogcmEsIHVuaXQ6IGRlZywgZGF0YXR5cGU6IGZsb2F0NjQsIGRlc2NyaXB0aW9uOiAnUmlnaHQgYXNjZW5zaW9uLCBvZiB0aGUgc291cmNlJ30AGAxBUlJPVzpzY2hlbWEYgAMvLy8vL3hnQkFBQVFBQUFBQUFBS0FBNEFCZ0FGQUFnQUNnQUFBQUFCQkFBUUFBQUFBQUFLQUF3QUFBQUVBQWdBQ2dBQUFLQUFBQUFFQUFBQUFRQUFBQXdBQUFBSUFBd0FCQUFJQUFnQUFBQndBQUFBQkFBQUFHTUFBQUJrWVhSaGRIbHdaVG9LTFNCN2JtRnRaVG9nY21Fc0lIVnVhWFE2SUdSbFp5d2daR0YwWVhSNWNHVTZJR1pzYjJGME5qUXNJR1JsYzJOeWFYQjBhVzl1T2lBblVtbG5hSFFnWVhOalpXNXphVzl1TENCdlppQjBhR1VnYzI5MWNtTmxKMzBBRHdBQUFIUmhZbXhsWDIxbGRHRmZlV0Z0YkFBQkFBQUFGQUFBQUJBQUZBQUlBQVlBQndBTUFBQUFFQUFRQUFBQUFBQUJBeEFBQUFBY0FBQUFCQUFBQUFBQUFBQUNBQUFBY21FQUFBQUFCZ0FJQUFZQUJnQUFBQUFBQWdBQUFBQUEAGCBwYXJxdWV0LWNwcC1hcnJvdyB2ZXJzaW9uIDI0LjAuMBkcHAAAAMMCAABQQVIx")
        XCTAssertEqual(units.columns[0].unit, "deg")
        XCTAssertEqual(units.hdu.header.string("TCOMM1"), "Right ascension, of the source")

        // Damaged ones are to be refused, or read as something, but not to crash
        let data = try Data(contentsOf: some.url), url = directory.appendingPathComponent("damaged.parquet")
        try data.prefix(data.count - 20).write(to: url)
        XCTAssertThrowsError(try FITSFile(url: url))
        for i in stride(from: 4, to: data.count, by: 5) {
            var damaged = data
            damaged[i] ^= 0xff
            try damaged.write(to: url)
            _ = try? FITSFile(url: url)
        }

        // Made by hand: days near the ends of 64-bit integers, lengths of levels that overflow when added, and an old timestamp of the least number
        let days = try open("days.parquet", "UEFSMRYAFkAWQCwWCBYAFgYWBgAA/////////3+UBfX/////fwAAAAAAAACAAAAAAAAAAAAWAhksSAFzFgIAFgQmABgBYSYMABYIGRwZHCYIHBYEGRYAGRgBYRYAFggWYhZiJggAABZiFggAADgAAABQQVIx")
        XCTAssertEqual(try days.file.readText(days.hdu, columns: days.columns, rows: Array(0..<4)), [["-", "-", "-", "1970-01-01"]])
        XCTAssertThrowsError(try open("levels.parquet", "UEFSMRYGFhAWEFwWAhYAFgIWABb+//////////8BFv7//////////wESAAAFAAAAAAAAABYCGSxIAXMWAgAWBCYAGAFhABYCGRwZHCYIHBYEGRYAGRgBYRYAFgIWYBZgJggAABZgFgIAADYAAABQQVIx"))
        XCTAssertNoThrow(try open("old.parquet", "UEFSMRYAFhgWGCwWAhYAFgYWBgAAAAAAAAAAAICMPSUAFgIZLEgBcxYCABYGJgAYAWEAFgIZHBkcJggcFgYZFgAZGAFhFgAWAhY6FjomCAAAFjoWAgAANgAAAFBBUjE="))
    }

    func testLongText() throws {
        let long = String(repeating: "é", count: 20_000), table = try other("long.csv", "a,b\n1,\(long)\n2,x\n")
        XCTAssertEqual(table.rows.map { $0[1] }, [String(repeating: "é", count: 5000) + "...", "x"])
    }

    // MARK: Angles

    func testAnglesAsText() throws {
        for (text, value, unit) in [("10:00:36", 10.01, AngleText.Unit.none), (" 10 00 36.0 ", 10.01, .none), ("10h00m36s", 10.01, .hours), ("10h 00m 36.0s", 10.01, .hours),
                                    ("-00:30:00", -0.5, .none), ("−00 30 00", -0.5, .none), ("+02d30m", 2.5, .degrees), ("-02°30′36.0″", -2.51, .degrees), ("2d30'36''", 2.51, .degrees),
                                    ("10:30.6", 10.51, .none), ("150.25", 150.25, .none), ("-1.5", -1.5, .none)] {
            let angle = try XCTUnwrap(AngleText(text), text)
            XCTAssertEqual(angle.value, value, accuracy: 1e-12, text)
            XCTAssertEqual(angle.unit, unit, text)
        }
        for text in ["", "-", "nan", "10:", "10:61:00", "10:00:00:00", "10.5:30", "M 31", "10:00:36x", "J1000+02", "10h20h"] { XCTAssertNil(AngleText(text), text) }

        let table = try other("a.csv", "name,RA,DEC,far,marked\na,10:00:36,-02:30:00,150:09:00,10h00m36s\nb,,x,20:00:00,150d09m\n")
        let file = table.file, hdu = file.hdus[1], columns = hdu.content.columns
        let found = try XCTUnwrap(PositionKind.sky.columns(in: columns))
        XCTAssertEqual([found.x, found.y], [1, 2])
        func angles(_ i: Int, _ isRightAscension: Bool = true) throws -> [Double] { try file.readAngles(columns[i], of: hdu, isRightAscension: isRightAscension) }
        XCTAssertEqual(try angles(1)[0], 150.15, accuracy: 1e-9)
        XCTAssertTrue(try angles(1)[1].isNaN)
        XCTAssertEqual(try angles(2, false)[0], -2.5, accuracy: 1e-9)
        // More than 24 hours cannot be hours
        XCTAssertEqual(try angles(3)[0], 150.15, accuracy: 1e-9)
        XCTAssertEqual(try angles(3)[1], 20, accuracy: 1e-9)
        for angle in try angles(4) { XCTAssertEqual(angle, 150.15, accuracy: 1e-9) }
        // Numbers are taken first, and VizieR tells what the text is
        let both = try other("b.tsv", "RA\tDEC\tRAdeg\tDEdeg\n\"h:m:s\"\td:m:s\tdeg\tdeg\n--------\t---------\t------\t-----\n10 00 36\t-02 30 00\t150.15\t-2.5\n").file.hdus[1].content.columns
        XCTAssertEqual(PositionKind.sky.columns(in: both).map { [$0.x, $0.y] }, [2, 3])
    }

    func testAvro() throws {
        // Written by fastavro, by deflate
        let url = directory.appendingPathComponent("alerts.avro"), data = try XCTUnwrap(Data(base64Encoded: "T2JqAQQUYXZyby5jb2RlYw5kZWZsYXRlFmF2cm8uc2NoZW1hgg97InR5cGUiOiAicmVjb3JkIiwgIm5hbWUiOiAiYS5iLmFsZXJ0IiwgImZpZWxkcyI6IFt7ImRvYyI6ICJUaGUgaWRlbnRpZmllciIsICJuYW1lIjogImlkIiwgInR5cGUiOiAibG9uZyJ9LCB7Im5hbWUiOiAiY2FuZGlkYXRlIiwgInR5cGUiOiB7InR5cGUiOiAicmVjb3JkIiwgIm5hbWUiOiAiYS5iLmRldCIsICJmaWVsZHMiOiBbeyJuYW1lIjogImpkIiwgInR5cGUiOiAiZG91YmxlIn0sIHsibmFtZSI6ICJtYWdwc2YiLCAidHlwZSI6IFsibnVsbCIsICJmbG9hdCJdfSwgeyJuYW1lIjogImZpZCIsICJ0eXBlIjogImludCJ9XX19LCB7Im5hbWUiOiAicHJ2X2NhbmRpZGF0ZXMiLCAidHlwZSI6IFsibnVsbCIsIHsidHlwZSI6ICJhcnJheSIsICJpdGVtcyI6ICJhLmIuZGV0In1dfSwgeyJuYW1lIjogIm5hbWUiLCAidHlwZSI6IFsibnVsbCIsICJzdHJpbmciXX0sIHsibmFtZSI6ICJnb29kIiwgInR5cGUiOiAiYm9vbGVhbiJ9LCB7Im5hbWUiOiAiYmFuZCIsICJ0eXBlIjogeyJ0eXBlIjogImVudW0iLCAibmFtZSI6ICJhLmIuZSIsICJzeW1ib2xzIjogWyJnIiwgInIiXX19LCB7Im5hbWUiOiAid2hlbiIsICJ0eXBlIjogeyJsb2dpY2FsVHlwZSI6ICJ0aW1lc3RhbXAtbWlsbGlzIiwgInR5cGUiOiAibG9uZyJ9fSwgeyJuYW1lIjogImNvc3QiLCAidHlwZSI6IHsibG9naWNhbFR5cGUiOiAiZGVjaW1hbCIsICJwcmVjaXNpb24iOiA5LCAic2NhbGUiOiAyLCAidHlwZSI6ICJieXRlcyJ9fSwgeyJuYW1lIjogIm0iLCAidHlwZSI6IHsidHlwZSI6ICJtYXAiLCAidmFsdWVzIjogImZsb2F0In19LCB7Im5hbWUiOiAiYW55IiwgInR5cGUiOiBbIm51bGwiLCAiaW50IiwgInN0cmluZyJdfSwgeyJuYW1lIjogImhhc2giLCAidHlwZSI6IHsidHlwZSI6ICJmaXhlZCIsICJuYW1lIjogImEuYi5mIiwgInNpemUiOiAyfX0sIHsibmFtZSI6ICJjdXQiLCAidHlwZSI6IFsibnVsbCIsICJieXRlcyJdfV19ADAxMjM0NTY3ODlhYmNkZWYErgTt2DFLxDAUB/D0mVH8DA93Ue9maStWCOhx0A7ltmhbuKGttDmwW1FHB0dHV7+As+AmfhdXN02uHrckyIHj+0HaPEr+POgS3k3/y2NL2wEw9hAC8KH+8nX9GMJQ8YBxBvzt2YO7l4/3zwJuOVwz9upDpz8HDHa8b+hnsTifnkWIR2iR4D5e1lVRN2WLqsZTkcTYKlllsslsBxCPRTIVqTVvbzzSebJpZIeZVBJVd5XbU9YmYSpidPRn8qpFeZE3WBer5HmZV+28rlp33qEjb/xXN468kbO/jUVpEk1OnP9j8zwTRgghhBBC/o25a/u9uVDrpR+B2T8xQgghhBBCiMXW8No1w+z7cDnKHubVfHHAOChd/wARhZwwMTIzNDU2Nzg5YWJjZGVm"))
        try data.write(to: url)
        let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.last), columns = hdu.content.columns
        XCTAssertEqual(hdu.header.string("TCOMM1"), "The identifier")
        let cells = try file.readText(hdu, columns: columns, rows: [0, 1])
        XCTAssertEqual(zip(columns, cells).map { "\($0.name): \($1[0]) | \($1[1])" }, [
            "id: 4611686018427387905 | -2", "candidate.jd: 3.5 | 9.0", "candidate.magpsf: 18.0 | 17.5", "candidate.fid: 1 | 2",
            "prv_candidates.jd: 1.5, 2.5 | ", "prv_candidates.magpsf: 19.0, nan | ", "prv_candidates.fid: 1, 2 | ", "name: é | -", "good: T | F", "band: r | g",
            "when: 2026-01-02T03:04:05.250 | 2026-01-02T03:04:05.250", "cost: -1.25 | 300.0", "m.key: x, y | ", "m.value: 1.5, 2.0 | ",
            "any.int: 7 | -", "any.string: - | t", "hash: 01ff | 0000", "cut: [5760 bytes] | ",
        ])
        XCTAssertEqual(try file.readImage(columns[17], of: hdu, row: 0)?.pixels, [0, 1, 2, 3, 4, 5])
        let curve = try XCTUnwrap(FITSColumn.lightCurve(in: columns))
        XCTAssertEqual(try file.plotLists(of: hdu, row: 0, x: curve.x, y: curve.y, columns: columns).plot.pointCount, 3)
        XCTAssertEqual(try file.plotLists(of: hdu, row: 1, x: curve.x, y: curve.y, columns: columns).plot.series.map(\.x), [[9]])

        // Damaged ones are to be refused, or read as something, but not to crash
        try data.dropLast(20).write(to: url)
        XCTAssertThrowsError(try FITSFile(url: url))
        for i in stride(from: 4, to: data.count, by: 5) {
            var damaged = data
            damaged[i] ^= 0xff
            try damaged.write(to: url)
            _ = try? FITSFile(url: url)
        }
    }

    func testSaving() throws {
        let ids: [Int64] = [4_611_686_018_427_387_905, 2, 3, 4]
        let url = try write { fptr, status in
            var axes = 0
            ffcrim(fptr, BYTE_IMG, 0, &axes, &status)
            ffpkys(fptr, "OBSERVER", "Someone", nil, &status)
            self.table(fptr, [("ID", "K", "", []), ("MAG", "E", "mag", [1.1, .nan, 3, 4]), ("NAME", "8A", "", []), ("PAIR", "2D", "", [1, 2, 3, 4, 5, .nan, 7, 8]),
                              ("SHORT", "1PJ", "", []), ("LONG", "1QD", "", []), ("FLAG", "L", "", []), ("COUNT", "I", "", [5, 6, 7, 8]), ("BITS", "10X", "", [])], rows: 4, &status)
            var ids = ids
            ffpcljj(fptr, 1, 1, 1, 4, &ids, &status)
            for (row, name) in ["a,b", "say \"no\"", "", "-"].enumerated() where !name.isEmpty {
                name.withCString { text in
                    var pointer: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: text)
                    _ = ffpcls(fptr, 3, Int64(row + 1), 1, 1, &pointer, &status)
                }
            }
            for row in 1...4 where row != 3 {
                var list = (0..<row).map { Int32(row * 10 + $0) }, reals = [Double(row) + 0.5]
                ffpclk(fptr, 5, Int64(row), 1, Int64(row), &list, &status)
                ffpcld(fptr, 6, Int64(row), 1, 1, &reals, &status)
            }
            for i in [2, 4, 5] { ffpkys(fptr, "TCOMM\(i)", "about \(i)", nil, &status) }
            var flags: [CChar] = [1, 0, 1, 0], bits: [CChar] = [1, 0, 0, 0, 0, 0, 0, 0, 0, 1]
            ffpclx(fptr, 9, 1, 1, 10, &bits, &status)
            ffpcll(fptr, 7, 1, 1, 4, &flags, &status)
            ffpcks(fptr, &status)
        }
        let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.last), columns = hdu.content.columns
        // Those there and back again, some more than once
        for rows in [[3, 0, 1, 2], [1, 2], [0, 3, 0], []] {
            let copy = directory.appendingPathComponent("copy.fits")
            try file.save(hdu, rows: rows, to: copy, as: .fits, note: "MAG < 5")
            let new = try FITSFile(url: copy), saved = try XCTUnwrap(new.hdus.last)
            XCTAssertNil(new.problem)
            XCTAssertEqual(new.hdus.count, 2)
            XCTAssertEqual(new.hdus[0].header.string("OBSERVER"), "Someone")
            XCTAssertNil(saved.header.string("DATASUM"))
            XCTAssertEqual(try new.readText(saved, columns: saved.content.columns, rows: Array(rows.indices)), try file.readText(hdu, columns: columns, rows: rows))
        }
        XCTAssertThrowsError(try file.save(hdu, rows: nil, to: url, as: .fits))
        // Without some of the columns, also of those with lists
        for kept in [[3], [2, 5], [1, 4, 6, 9], [6, 7, 8], [1, 2, 3, 4, 5, 6, 7, 8, 9]] {
            let copy = directory.appendingPathComponent("columns.fits"), some = columns.filter { kept.contains($0.index) }, rows = [3, 0, 1]
            try file.save(hdu, rows: rows, columns: Set(kept), to: copy, as: .fits)
            let new = try FITSFile(url: copy), saved = try XCTUnwrap(new.hdus.last)
            XCTAssertNil(new.problem)
            XCTAssertEqual(saved.content.columns.map(\.name), some.map(\.name))
            XCTAssertEqual(saved.content.columns.map(\.unit), some.map(\.unit))
            XCTAssertEqual(saved.header.cards.filter { $0.key.hasPrefix("TCOMM") }.count, kept.filter { [2, 4, 5].contains($0) }.count)
            for (i, column) in some.enumerated() {
                XCTAssertEqual(try new.readWhole(saved.content.columns[i], of: saved, rows: [0, 1, 2]), try file.readWhole(column, of: hdu, rows: rows))
                if let comment = hdu.header.string("TCOMM\(column.index)") { XCTAssertEqual(saved.header.string("TCOMM\(i + 1)"), comment) }
            }
            // The lists left out take no place
            let heap = (kept.contains(5) ? 28 : 0) + (kept.contains(6) ? 24 : 0)
            XCTAssertEqual(saved.header.string("PCOUNT"), "\(heap)")
            try file.save(hdu, rows: rows, columns: Set(kept), to: copy.appendingPathExtension("csv"), as: .csv)
            XCTAssertTrue(try String(contentsOf: copy.appendingPathExtension("csv"), encoding: .utf8).hasPrefix(some.map(\.name).joined(separator: ",") + "\n"))
        }
        XCTAssertThrowsError(try file.save(hdu, rows: nil, columns: [], to: directory.appendingPathComponent("none.fits"), as: .fits))
        // Lists as a whole, and the rest as it is shown
        XCTAssertEqual(try file.readWhole(columns[4], of: hdu, rows: [3, 2]), ["[40, 41, 42, 43]", ""])
        XCTAssertEqual(try file.readWhole(columns[2], of: hdu, rows: [1]), ["say \"no\""])
        XCTAssertEqual(try file.readWhole(columns[1], of: hdu, rows: [0]), ["1.1"])

        let text = directory.appendingPathComponent("copy.csv")
        try file.save(hdu, rows: nil, to: text, as: .csv)
        XCTAssertEqual(try String(contentsOf: text, encoding: .utf8), """
        ID,MAG,NAME,PAIR,SHORT,LONG,FLAG,COUNT,BITS
        4611686018427387905,1.1,"a,b","[1.0, 2.0]",[10],[1.5],true,5,1000000001
        2,,"say ""no\""","[3.0, 4.0]","[20, 21]",[2.5],false,6,0000000000
        3,3.0,,"[5.0, null]",,,true,7,0000000000
        4,4.0,-,"[7.0, 8.0]","[40, 41, 42, 43]",[4.5],false,8,0000000000

        """)
        let again = try FITSFile(url: text), read = try XCTUnwrap(again.hdus.last)
        XCTAssertEqual(try again.readIntegers(read.content.columns[0], of: read, count: 4), ids)

        // Damaged ones are to be refused, or saved as something, but not to crash
        let data = try Data(contentsOf: url), bad = directory.appendingPathComponent("bad.fits")
        for i in Array(2880..<(2880 + 8 * 80)) + Array(stride(from: 2880 + 8 * 80, to: data.count, by: 19)) {
            var damaged = data
            damaged[i] ^= 0x7f
            try damaged.write(to: bad)
            guard let file = try? FITSFile(url: bad), let hdu = file.hdus.last, case .table(let rows, let columns) = hdu.content else { continue }
            _ = try? file.readText(hdu, columns: columns, rows: Array(0..<min(rows, 4)))
            for format in TableFormat.allCases { try? file.save(hdu, rows: nil, to: directory.appendingPathComponent("bad.\(format)"), as: format) }
            try? file.save(hdu, rows: nil, columns: [2, 5], to: directory.appendingPathComponent("bad.fits"), as: .fits)
        }

        // A table of another format, with texts in lists
        let other = try other("lists.vot", """
        <VOTABLE><RESOURCE><TABLE name="t"><FIELD name="n" datatype="int"/><FIELD name="x" datatype="double" arraysize="*"/>
        <DATA><TABLEDATA><TR><TD>1</TD><TD>1.5 2.5</TD></TR><TR><TD></TD><TD></TD></TR></TABLEDATA></DATA></TABLE></RESOURCE></VOTABLE>
        """), table = other.file.hdus[1]
        try other.file.save(table, rows: [1, 0], to: text, as: .csv)
        XCTAssertEqual(try String(contentsOf: text, encoding: .utf8), "n,x\n,\n1,\"[1.5, 2.5]\"\n")
        let fits = directory.appendingPathComponent("lists.fits")
        try other.file.save(table, rows: [1, 0], to: fits, as: .fits)
        let converted = try FITSFile(url: fits)
        XCTAssertEqual(try converted.readText(converted.hdus[1], columns: converted.hdus[1].content.columns, rows: [1]), [["1"], ["1.5, 2.5"]])
    }

    func testCSV() {
        XCTAssertEqual([1, 0.1, Double(Float(0.1)), 2461366.0220370, .nan, -.infinity].map { CSV.text($0) }, ["1.0", "0.1", "0.1", "2461366.022037", "", "-inf"])
        XCTAssertEqual(CSV.text([["Radius, pixels", "a\r\nb"], ["1", " \""]]), "\"Radius, pixels\",\"a\r\nb\"\n1,\" \"\"\"\n")
    }

    func testFolders() throws {
        func parts(_ name: String, _ meaning: Parquet.Meaning, integers: [Int64] = [], reals: [Double] = [], texts: [String] = [], defined: [UInt8], repeated: [UInt8] = []) throws -> ColumnParts {
            var values = Parquet.Values()
            (values.integers, values.reals) = (integers, reals)
            for text in texts { values.append(text.utf8) }
            return try ColumnParts(name: name, meaning, values, defined: defined, repeated: repeated, highest: repeated.isEmpty ? (1, 0, 0) : (2, 1, 1),
                                   rowCount: repeated.isEmpty ? defined.count : repeated.filter { $0 == 0 }.count, known: nil)
        }
        let int = Parquet.Meaning.integer(bits: 32, isSigned: true)
        // Columns of other types, missing ones, and a value where there are lists elsewhere
        let table = NewTable(name: "all", columns: try ColumnParts.joined([
            (2, [parts("n", int, integers: [1, 2], defined: [1, 1]), parts("x", int, integers: [5], defined: [1, 0]), parts("t", int, defined: [0, 0]),
                 parts("l", .real, reals: [1, 2, 3], defined: [2, 2, 2], repeated: [0, 1, 0])]),
            (1, [parts("late", .text, texts: ["b"], defined: [1]), parts("x", .float, reals: [1.5], defined: [1]), parts("t", .text, texts: ["a"], defined: [1]),
                 parts("l", .real, reals: [7], defined: [1]), parts("n", .text, texts: ["z"], defined: [1])]),
        ], keepsLists: true))
        XCTAssertEqual(table.columns.map(\.name), ["n", "x", "t", "l", "late"])
        XCTAssertEqual(table.columns.map(\.rowCount), [3, 3, 3, 3, 3])
        XCTAssertEqual(table.columns.map(\.kind), [.text, .real, .text, .real, .text])
        XCTAssertThrowsError(try parts("bad", .real, defined: [1, 1], repeated: [1, 0]))

        let folder = directory.appendingPathComponent("alerts"), inner = folder.appendingPathComponent("more")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        XCTAssertThrowsError(try FITSFile(url: folder))
        /// With a field after the first one or not.
        func alert(_ id: UInt8, _ name: String, isLonger: Bool) -> Data {
            let second = isLonger ? #",{"name":"s","type":"string"}"# : ""
            let schema = #"{"type":"record","name":"a","fields":[{"name":"id","type":"int"}"# + second + "]}"
            let marker = [UInt8](repeating: 9, count: 16)
            func number(_ value: Int) -> [UInt8] { value < 64 ? [UInt8(value * 2)] : [UInt8(value * 2 & 127) | 128, UInt8((value * 2) >> 7)] }
            func text(_ value: String) -> [UInt8] { number(value.utf8.count) + Array(value.utf8) }
            var row: [UInt8] = [id * 2]
            if isLonger { row += text(name) }
            var bytes = Array("Obj\u{1}".utf8)
            for part in [number(1), text("avro.schema"), text(schema), [0], marker, number(1), number(row.count), row, marker] { bytes += part }
            return Data(bytes)
        }
        for i in 1...12 { try alert(UInt8(i), "n\(i)", isLonger: i != 3).write(to: folder.appendingPathComponent("\(i).avro")) }
        try alert(13, "last", isLonger: true).write(to: inner.appendingPathComponent("13.avro"))
        // Ends in the middle of its row
        try alert(5, "n5", isLonger: true).dropLast(17).write(to: folder.appendingPathComponent("5.avro"))
        let file = try FITSFile(url: folder), hdu = try XCTUnwrap(file.hdus.last), columns = hdu.content.columns
        XCTAssertEqual(hdu.name, "alerts")
        XCTAssertEqual(file.problem?.hasPrefix("1 of 13 files could not be read, as 5.avro"), true)
        XCTAssertEqual(try file.readText(hdu, columns: columns, rows: Array(0..<12)), [
            ["1", "2", "3", "4", "6", "7", "8", "9", "10", "11", "12", "13"], ["n1", "n2", "-", "n4", "n6", "n7", "n8", "n9", "n10", "n11", "n12", "last"],
        ])
    }

    func testListsInCells() throws {
        // Written by pyarrow
        let url = directory.appendingPathComponent("lists.parquet")
        try XCTUnwrap(Data(base64Encoded: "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")).write(to: url)
        let file = try FITSFile(url: url), hdu = try XCTUnwrap(file.hdus.last), columns = hdu.content.columns
        XCTAssertEqual(try file.readText(hdu, columns: columns, rows: [0, 1, 2]), [
            ["1", "2", "3"], ["1.5, 2.5, 3.5", "", "4.5"], ["10.0, 20.0, nan", "", "7.0"], ["1.0, 2.0, 3.0", "", "0.5"], ["r, g, r", "", "i"],
            ["a b, , c, … [4]", "", "x"], ["", "5760 bytes", "\(try file.cellLength(columns[6], of: hdu, row: 2)) bytes"].map { $0.isEmpty ? "" : "[\($0)]" },
            ["[2 bytes]", "[1 bytes]", ""],
        ])

        let found = try XCTUnwrap(FITSColumn.lightCurve(in: columns))
        XCTAssertEqual([found.x.name, found.y.name], ["lc.jd", "lc.cflux"])
        let curve = try file.plotLists(of: hdu, row: 0, x: found.x, y: found.y, columns: columns)
        XCTAssertEqual(curve.bands, ["g", "r"])
        XCTAssertEqual(curve.plot.series.map(\.x), [[2.5], [1.5, 3.5]])
        XCTAssertEqual(curve.plot.series[0].y, [20])
        XCTAssertEqual(curve.plot.series.map(\.error), [[2], [1, 3]])
        XCTAssertEqual(try file.plotLists(of: hdu, row: 1, x: found.x, y: found.y, columns: columns).plot.pointCount, 0)

        XCTAssertEqual(file.imageColumns(of: hdu).map(\.name), ["cutout"])
        XCTAssertNil(try file.readImage(columns[6], of: hdu, row: 0))
        XCTAssertEqual(try file.readImage(columns[6], of: hdu, row: 1)?.pixels, [0, 1, 2, 3, 4, 5])
        // Compressed
        XCTAssertEqual(try file.readImage(columns[6], of: hdu, row: 2)?.pixels, [10, 11, 12, 13, 14, 15])
        XCTAssertThrowsError(try file.readImage(columns[7], of: hdu, row: 0))
        // The other columns are still to be filtered by
        XCTAssertEqual(try file.rows(of: hdu, matching: "id > 1"), [false, true, true])
    }

    func testPhotometricBands() throws {
        for (name, band) in [("r", "r"), ("R", "R"), ("Rc", "R"), ("Ic", "I"), ("SDSS-g'", "g"), ("Sloan-i", "i"), ("sG", "g"), ("ZTF_r", "r"), (" K ", "Ks"), ("BP", "BP")] {
            XCTAssertEqual(PhotometricBand(filter: name)?.rawValue, band, name)
        }
        XCTAssertNil(PhotometricBand(filter: "Clear"))
        XCTAssertEqual(PhotometricBand.filter(in: FITSHeader(cards: []), primary: FITSHeader(cards: [FITSCard("CAMFILT = 'V       '")])), "V")
        XCTAssertEqual(PhotometricCatalogue.choices(for: .r, dec: -40), [.skymapper])
        XCTAssertEqual(PhotometricCatalogue.choices(for: .V, dec: 0), [.synthetic])
        for band in PhotometricBand.allCases {
            for catalogue in PhotometricCatalogue.choices(for: band, dec: 0) { XCTAssert(catalogue.bands.contains(band)) }
        }

        func same(_ values: Double...) -> ReferenceStars.Magnitudes { .init(values: values, errors: values.map { _ in 0.01 }) }
        // As `_augment_ps1` of STDPipe has it
        let converted = PhotometricCatalogue.panstarrs.converted(["g": same(16), "r": same(15.5), "i": same(15.3)])
        XCTAssertEqual(try XCTUnwrap(converted[.V]?.values[0]), 15.73623, accuracy: 1e-5)
        XCTAssertEqual(converted[.g]?.values, [16])
        XCTAssertNil(converted[.z])
    }

    func testCalibration() throws {
        // Every tenth star is another one, with no order in how
        let count = 200, colours = (0..<count).map { 0.3 + Double($0 * 37 % 100) / 100 }, magnitudes = (0..<count).map { 14 + Double($0 * 53 % count) / 40 }
        let ra = (0..<count).map { 180 + Double($0 % 20) * 0.01 }, dec = (0..<count).map { 10 + Double($0 / 20) * 0.01 }
        func object(_ i: Int, x: Double, y: Double) -> DetectedObjects.Object {
            let zero = 25 + 0.1 * (x - 1000) / 1000, noise = 0.004 * sin(Double(i) * 12.9898), wrong = i % 10 == 3 ? 0.7 : 0
            let flux = pow(10, -0.4 * (magnitudes[i] - zero - 0.15 * colours[i] + noise + wrong)), measured = DetectedObjects.Flux(flux: flux, error: (100 + flux / 2).squareRoot())
            return .init(x: x, y: y, sky: (ra[i], dec[i]), circle: measured, whole: measured, flux: flux, peak: flux, fwhm: 3, a: 1, b: 1, theta: 0, kron: 1, count: 9, flags: i == 7 ? 2 : 0)
        }
        let found = DetectedObjects(objects: (0..<count).map { object($0, x: Double($0 % 20) * 100 + 50, y: Double($0 / 20) * 200 + 100) }, width: 3, radius: 4.5)
        let reference = CalibrationReference(ra: ra, dec: dec, magnitudes: magnitudes, first: colours, second: colours.map { _ in 0 })
        var options = CalibrationOptions()
        options.order = 1
        let result = try Calibration(found, by: reference, scale: 1 / 3600, options: options)
        XCTAssertEqual(result.count(.clipped), 20)
        XCTAssertEqual(result.count(.masked), 1)
        XCTAssertEqual(result.zeroPoint(x: 1000, y: 1000).value, 25, accuracy: 0.003)
        XCTAssertEqual(result.zeroPoint(x: 2000, y: 1000).value, 25.1, accuracy: 0.003)
        XCTAssertEqual(try XCTUnwrap(result.colourTerm), 0.15, accuracy: 0.005)
        XCTAssertLessThan(result.scatter, 0.005)
        // The flux with the signal of five times the noise: F² = 25 (100 + F / 2)
        let limit = (12.5 + (12.5 * 12.5 + 4 * 2500).squareRoot()) / 2
        XCTAssertEqual(try XCTUnwrap(result.depth), result.zeroPoint - 2.5 * log10(limit), accuracy: 0.01)
        XCTAssertEqual(result.notes, [])

        options.fixedColour = 0.15
        XCTAssertNil(try Calibration(found, by: reference, scale: 1 / 3600, options: options).colourError)
        // The same colour for all says nothing of the colour term
        options = CalibrationOptions()
        let grey = try Calibration(found, by: .init(ra: ra, dec: dec, magnitudes: magnitudes, first: magnitudes, second: magnitudes.map { $0 - 1 }), scale: 1 / 3600, options: options)
        XCTAssertNil(grey.colourTerm)
        XCTAssertEqual(grey.notes.count, 1)
        // A flux to be added to all, small next to those of the stars as the fit takes it to be, and a slope along the magnitudes
        func changed(_ change: (Double) -> Double) -> DetectedObjects {
            DetectedObjects(objects: found.objects.map { object in
                let flux = DetectedObjects.Flux(flux: change(object.circle.flux), error: object.circle.error)
                return .init(x: object.x, y: object.y, sky: object.sky, circle: flux, whole: flux, flux: flux.flux, peak: 1, fwhm: 3, a: 1, b: 1, theta: 0, kron: 1, count: 9, flags: object.flags)
            }, width: 3, radius: 4.5)
        }
        options.order = 1
        options.addsFlux = true
        let lacking = try Calibration(changed { $0 - 10 }, by: reference, scale: 1 / 3600, options: options)
        XCTAssertEqual(try XCTUnwrap(lacking.addedFlux).value, 10, accuracy: 1)
        XCTAssertNil(lacking.nonlinearity)
        XCTAssertEqual(lacking.zeroPoint(x: 1000, y: 1000).value, 25, accuracy: 0.004)
        (options.addsFlux, options.isNonlinear) = (false, true)
        let sloped = try Calibration(changed { pow($0 / 1000, 1.02) * 1000 }, by: reference, scale: 1 / 3600, options: options), whole = lacking.stars.count
        XCTAssertEqual(try XCTUnwrap(sloped.nonlinearity).value, 1 / 1.02 - 1, accuracy: 0.001)
        XCTAssertLessThan(sloped.scatter, 0.005)
        XCTAssertEqual(sloped.stars.count, whole)
        // What is measured comes to the magnitude without the colour term, wherever it is
        for i in [0, 100, 199] {
            let measured = -2.5 * log10(pow(found.objects[i].circle.flux / 1000, 1.02) * 1000), at = found.objects[i]
            XCTAssertEqual(measured + sloped.zeroPoint(x: at.x, y: at.y, magnitude: measured).value, magnitudes[i] - 0.15 * colours[i], accuracy: 0.01)
        }
        // Elsewhere, and with the magnitudes of other stars
        XCTAssertThrowsError(try Calibration(found, by: .init(ra: ra, dec: dec.map { $0 + 1 }, magnitudes: magnitudes), scale: 1 / 3600))
        let wrong = try Calibration(found, by: .init(ra: ra, dec: dec, magnitudes: (0..<count).map { magnitudes[($0 * 71 + 13) % count] }), scale: 1 / 3600)
        XCTAssert(wrong.notes.contains { $0.contains("do not follow") })

        // The zero point grows to the right, and the stars of the catalogue are where the objects are
        let map = result.map(of: .zeroPoint, width: 2000, height: 2000), fitted = result.map(of: .model, width: 2000, height: 2000)
        XCTAssertEqual(map.values.count, map.columns * map.rows)
        XCTAssertEqual(map.values[map.columns - 1] - map.values[0], 0.1 * 2 * (1 - 1 / Double(map.columns)), accuracy: 0.02)
        XCTAssertEqual(try XCTUnwrap(fitted.values.first), 24.9, accuracy: 0.005)
        XCTAssertEqual(try XCTUnwrap(result.map(of: .separation, width: 2000, height: 2000).values.filter(\.isFinite).max()), 0, accuracy: 1e-6)

        // All of them, with the zero point of the place
        let objects = try found.table(name: "calibrated", calibration: result), its = try XCTUnwrap(objects.hdus.last)
        guard case .table(_, let names) = its.content, let calibrated = names.first(where: { $0.name == "MAG_CAL" }) else { return XCTFail() }
        XCTAssertEqual(try objects.readValues(calibrated, of: its)[0], magnitudes[0] - 0.15 * colours[0], accuracy: 0.02)

        let table = try result.table(name: "calibration"), hdu = try XCTUnwrap(table.hdus.last)
        guard case .table(let rows, let columns) = hdu.content else { return XCTFail() }
        XCTAssertEqual(rows, count)
        let state = try XCTUnwrap(columns.first { $0.name == "STATE" })
        XCTAssertEqual(try table.readValues(state, of: hdu).filter { $0 == 1 }.count, 20)
        // The usual names are known, and not those of other bands
        XCTAssertNil(PhotometricCatalogue.columns(for: .r, in: columns).magnitude)
    }

    func testAperturePhotometry() throws {
        let sigma = 1.5, peak = 10000 / (2 * Double.pi * sigma * sigma)
        var seed: UInt64 = 1
        let url = try write("aperture") { fptr, status in
            var pixels = [Double](repeating: 0, count: 100 * 100)
            for i in pixels.indices {
                // The noise has the deviation of 1, and is the same each time; the star has the flux of 10000, and there is another one in the ring
                let x = Double(i % 100) + 0.5, y = Double(i / 100) + 0.5
                pixels[i] = 100
                for _ in 0..<12 {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    pixels[i] += Double(seed >> 40) / Double(1 << 24) - 0.5
                }
                for (sx, sy) in [(50.3, 49.8), (68.0, 50.0)] {
                    let square = pow(x - sx, 2) + pow(y - sy, 2)
                    pixels[i] += peak * exp(-square / (2 * sigma * sigma))
                }
            }
            image(fptr, [100, 100], pixels, [], &status)
        }
        let file = try FITSFile(url: url)
        func measure(_ x: Double, _ y: Double, gain: Double? = nil) throws -> AperturePhotometry? {
            try file.readAperture(file.hdus[0], plane: 0, around: CGPoint(x: x, y: y), radius: 5, gain: gain)
        }
        let found = try XCTUnwrap(try measure(50.3, 49.8))
        XCTAssertEqual(found.flux, 10000 * (1 - exp(-25 / (2 * sigma * sigma))), accuracy: 30)
        XCTAssertEqual(found.error, (25 * Double.pi).squareRoot(), accuracy: 1.5)
        XCTAssertEqual(try XCTUnwrap(try measure(50.3, 49.8, gain: 2)).error, (pow(found.error, 2) + found.flux / 2).squareRoot(), accuracy: 0.01)
        // As the objects are measured
        var detection = Detection()
        (detection.radius, detection.isRadiusInWidths) = (5, false)
        let objects = try file.detectionArea(of: file.hdus[0], plane: 0, corrected: nil, cell: 64).detect(detection)
        XCTAssertEqual(try XCTUnwrap(objects.objects.first { abs($0.x - 50.8) < 0.1 }).circle.flux, found.flux, accuracy: 60)
        XCTAssertNil(try measure(3, 50))
    }

    func testCrowdedStars() throws {
        // Two that are one in the image, a bright one next to a faint one, one with an unknown neighbour, and one alone
        let second = 1 / 3600.0, dec = [0, 0.5, 60, 62.5, 120, 122, 180].map { $0 * second }, magnitudes = [15, 15, 14, 18, 15, .nan, 16.0]
        let stars = CalibrationReference(ra: dec.map { _ in 180 }, dec: dec, magnitudes: magnitudes, errors: dec.map { _ in 0.02 }, first: magnitudes, second: magnitudes)
        let merged = stars.merged(within: 1 * second, widest: 4 * second)
        XCTAssertEqual(merged.count, 6)
        XCTAssertEqual(merged.magnitudes[0], 15 - 2.5 * log10(2), accuracy: 1e-9)
        XCTAssertEqual(merged.errors[0], 0.02 / 2.0.squareRoot(), accuracy: 1e-9)
        XCTAssertEqual(merged.dec[0], 0.25 * second, accuracy: 1e-9)
        let alone = merged.isolated(within: 4 * second, contamination: 0.1)
        XCTAssertEqual(alone.magnitudes.map { ($0 * 100).rounded() / 100 }, [14.25, 14, 16])
        // A chain wider than an aperture stays as it is, besides its closest parts
        let chain = SkyPoints(ra: [0, 0, 0, 0], dec: [0, 1, 2.05, 3.05].map { $0 * second }).groups(within: 1.1 * second, widest: 1.5 * second)
        XCTAssertEqual(chain.map(\.count).sorted(), [2, 2])
        // One to one, over the meridian too
        let pairs = SkyPoints(ra: [359.9999, 10], dec: [0, 0]).matches(SkyPoints(ra: [0.0001, 359.9998, 10.1], dec: [0, 0, 0]), within: 1 * second)
        XCTAssertEqual(pairs.map { [$0.0, $0.1] }, [[0, 1]])
    }

    func testDetectionOfAlert() throws {
        func field(_ name: String, _ type: String, _ isList: Bool) -> String { "<FIELD name='\(name)' datatype='\(type)'\(isList ? " arraysize='*'" : "")/>" }
        let names = [("jd", "double"), ("magpsf", "float"), ("sigmapsf", "float"), ("fid", "int")]
        func row(_ cells: String...) -> String { "<TR>" + cells.map { "<TD>\($0)</TD>" }.joined() + "</TR>" }
        let table = try other("alerts.vot", "<VOTABLE><RESOURCE><TABLE>" + names.map { field("candidate." + $0.0, $0.1, false) }.joined()
            + names.map { field("prv_candidates." + $0.0, $0.1, true) }.joined() + names.map { field("prv_forced." + $0.0, $0.1, true) }.joined() + "<DATA><TABLEDATA>"
            + row("9", "15", "0.5", "2", "1 2 3", "18 17 NaN", "0.1 0.2 NaN", "1 2 1", "1 2", "20 21", "1 1", "1 1")
            // Without any before, and with itself in the list
            + row("9", "15", "0.5", "2", "", "", "", "", "", "", "", "")
            + row("9", "15", "0.5", "2", "8 9", "16 15", "0.1 0.5", "1 2", "", "", "", "") + "</TABLEDATA></DATA></TABLE></RESOURCE></VOTABLE>")
        let hdu = try XCTUnwrap(table.file.hdus.last), columns = hdu.content.columns
        func plot(_ row: Int, _ i: Int = 4) throws -> FITSFile.ListPlot {
            try table.file.plotLists(of: hdu, row: row, x: columns[i], y: columns[i + 1], columns: columns)
        }
        let first = try plot(0)
        XCTAssertEqual(first.bands, ["1", "2"])
        XCTAssertEqual(first.plot.series.map(\.x), [[1, 3], [2, 9]])
        XCTAssertEqual(first.plot.series[1].y, [17, 15])
        XCTAssertEqual(first.plot.series[1].error?.last, 0.5)
        XCTAssertEqual([first.current?.series, first.current?.index], [1, 1])
        let alone = try plot(1)
        XCTAssertEqual(alone.bands, ["2"])
        XCTAssertEqual(alone.plot.series.map(\.x), [[9]])
        let known = try plot(2)
        XCTAssertEqual(known.plot.pointCount, 2)
        XCTAssertNil(known.current)
        // These are not of the same kind
        XCTAssertEqual(try plot(0, 8).plot.pointCount, 2)
    }

    func testForcedAndLimits() throws {
        func fields(_ group: String, _ names: String...) -> String { names.map { "<FIELD name='\(group).\($0)' datatype='\($0 == "band" ? "int" : "double")' arraysize='*'/>" }.joined() }
        func row(_ cells: String...) -> String { "<TR>" + cells.map { "<TD>\($0)</TD>" }.joined() + "</TR>" }
        let table = try other("both.vot", "<VOTABLE><RESOURCE><TABLE>" + fields("prvSources", "mjd", "psfFlux", "band") + fields("prvForcedSources", "mjd", "psfFlux", "psfFluxErr", "band")
            + fields("ztf", "jd", "magpsf", "diffmaglim", "band") + "<DATA><TABLEDATA>"
            + row("1 2", "10 20", "1 2", "1 2 3", "11 21 31", "1 2 3", "1 2 3", "4 5 6", "18 NaN NaN", "20 21 NaN", "1 2 2")
            + row("", "", "", "3", "31", "1", "3", "", "", "", "") + "</TABLEDATA></DATA></TABLE></RESOURCE></VOTABLE>")
        let hdu = try XCTUnwrap(table.file.hdus.last), columns = hdu.content.columns
        func plot(_ row: Int, _ x: Int, _ isWith: Bool = true) throws -> FITSFile.ListPlot {
            try table.file.plotLists(of: hdu, row: row, x: columns[x], y: columns[x + 1], columns: columns, withForced: isWith, withLimits: isWith)
        }
        let both = try plot(0, 0)
        XCTAssertEqual(both.parts, [.init(kind: .detection, band: "1"), .init(kind: .detection, band: "2"), .init(kind: .forced, band: "1"),
                                    .init(kind: .forced, band: "2"), .init(kind: .forced, band: "3")])
        XCTAssertEqual(both.bands, ["1", "2", "3"])
        XCTAssertEqual(both.plot.series.map(\.y), [[10], [20], [11], [21], [31]])
        XCTAssertEqual(both.plot.series.map(\.error), [nil, nil, [1], [2], [3]])
        XCTAssertEqual(try plot(0, 0, false).parts.count, 2)
        // With no detections at all, and by themselves
        XCTAssertEqual(try plot(1, 0).parts, [.init(kind: .forced, band: "3")])
        XCTAssertEqual(Set(try plot(0, 3).parts.map(\.kind)), [.detection])

        let limits = try plot(0, 7)
        XCTAssertEqual(limits.parts, [.init(kind: .detection, band: "1"), .init(kind: .detection, band: "2"), .init(kind: .limit, band: "2")])
        XCTAssertEqual(limits.plot.series[2].x, [5])
        XCTAssertEqual(limits.plot.series[2].y, [21])
        XCTAssertNil(columns[1].limits(in: columns))
    }

    func testForcedCounts() throws {
        func fields(_ group: String, _ names: String...) -> String { names.map { "<FIELD name='\(group).\($0)' datatype='\($0 == "fid" ? "int" : "double")' arraysize='*'/>" }.joined() }
        let cells = ["1 2 3 4 5 6", "1 1 2 2 1 1", "100 1000 20 -500 -99999 100", "10 10 10 10 -99999 10", "25 26 26.5 26 26 NaN",
                     "1 3", "1 2", "20 NaN", "20.5 20.1"]
        let table = try other("counts.vot", "<VOTABLE><RESOURCE><TABLE>" + fields("fp_hists", "jd", "fid", "forcediffimflux", "forcediffimfluxunc", "magzpsci")
            + fields("prv_candidates", "jd", "fid", "magpsf", "diffmaglim") + "<DATA><TABLEDATA><TR>" + cells.map { "<TD>\($0)</TD>" }.joined()
            + "</TR></TABLEDATA></DATA></TABLE></RESOURCE></VOTABLE>")
        let hdu = try XCTUnwrap(table.file.hdus.last), columns = hdu.content.columns
        let found = try XCTUnwrap(FITSColumn.lightCurve(in: columns))
        XCTAssertEqual([found.x.name, found.y.name], ["prv_candidates.jd", "prv_candidates.magpsf"])
        XCTAssertTrue(FITSColumn.hasForced(x: found.x, y: found.y, in: columns))
        XCTAssertFalse(FITSColumn.hasForced(x: columns[0], y: columns[2], in: columns))
        let all = try table.file.plotLists(of: hdu, row: 0, x: found.x, y: found.y, columns: columns, withForced: true, withLimits: true)
        XCTAssertEqual(all.parts, [.init(kind: .detection, band: "1"), .init(kind: .forced, band: "1"), .init(kind: .limit, band: "2")])
        // By the zero points of their own
        XCTAssertEqual(all.plot.series[1].x, [1, 2])
        XCTAssertEqual(all.plot.series[1].y, [20, 18.5])
        XCTAssertEqual(try XCTUnwrap(all.plot.series[1].error?[0]), 0.10857, accuracy: 1e-5)
        // The limit of the alert stays, and is not there twice
        XCTAssertEqual(all.plot.series[2].x, [3, 4])
        XCTAssertEqual(all.plot.series[2].y[0], 20.1)
        XCTAssertEqual(all.plot.series[2].y[1], 26 - 2.5 * log10(50), accuracy: 1e-9)
        XCTAssertEqual(try table.file.plotLists(of: hdu, row: 0, x: found.x, y: found.y, columns: columns, withForced: true).parts.map(\.kind), [.detection, .detection, .forced])
    }

    func testZoomingOfAxes() {
        let axis = PlotAxis(0...10)
        XCTAssertEqual(axis.zoomed(by: 2, around: 0.2, within: 0...10), 1...6)
        XCTAssertEqual(axis.zoomed(by: 0.5, around: 0.2, within: 0...10), 0...10)
        XCTAssertEqual(axis.zoomed(by: 1e7, around: 0.5, within: 0...10), 0...10)
        // Out by the side of the data
        XCTAssertEqual(PlotAxis(1...6).zoomed(by: 0.625, around: 1, within: 0...10), 0...8)
        XCTAssertEqual(PlotAxis(1...6).zoomed(by: 0.4, around: 1, within: 0...10), 0...10)
        XCTAssertEqual(PlotAxis(2...4).moved(by: 0.5, within: 0...10), 1...3)
        XCTAssertEqual(PlotAxis(2...4).moved(by: 5, within: 0...10), 0...2)
        XCTAssertEqual(PlotAxis(2...4).moved(by: -5, within: 0...10), 8...10)
        // It was past them before
        XCTAssertEqual(PlotAxis(-1...1).moved(by: 0.5, within: 0...10), -1...1)
        XCTAssertEqual(axis.moved(by: 0.5, within: 0...10), 0...10)
        let zoomed = PlotAxis(1...10_000, isLogarithmic: true).zoomed(by: 2, around: 0.5, within: 1...10_000)
        XCTAssertEqual(zoomed.lowerBound, 10, accuracy: 1e-9)
        XCTAssertEqual(zoomed.upperBound, 1000, accuracy: 1e-7)
    }

    func testNamesOfObjects() throws {
        for text in ["M31", "47 Tuc", "PSR J0437-4715"] { XCTAssertTrue(NameService.isName(text), text) }
        for text in ["", "150.15", "400 10", "10h00m36s -0d12m00s"] { XCTAssertFalse(NameService.isName(text), text) }
        XCTAssertTrue(NameService.ned.url(" PSR  J1+2&x ").absoluteString.hasSuffix("?name=PSR%20J1%2B2%26x"))

        func read(_ service: NameService, _ text: String) throws -> NameService.Object? { try service.read(Data(text.utf8)) }
        let sesame = """
        # M31\t#Q22523722
        #=N=NED: 0 0ms
        #! *** Nothing found
        #=S=Simbad (CDS, via client/server):    1     0ms
        %@ 1575544
        %C.0 AGN
        %J 10.68470800 +41.26875000 = 00:42:44.32 +41:16:07.5
        %I.0 M  31
        #====Done
        """
        var found = try XCTUnwrap(read(.sesame, sesame))
        XCTAssertEqual([found.name, found.type], ["M 31", "AGN"])
        XCTAssertEqual([found.ra, found.dec], [10.684708, 41.26875])
        XCTAssertNil(try read(.sesame, "# xyz\n#!E Nothing found\n#====Done"))
        XCTAssertThrowsError(try read(.sesame, "<html>Page unavailable</html>"))
        found = try XCTUnwrap(read(.mast, #"{"resolvedCoordinate":[{"canonicalName":"NAME Centaurus A","ra":201.365,"decl":-43.019,"objectType":"BLLac"}],"status":""}"#))
        XCTAssertEqual([found.name, found.type], ["Centaurus A", "BLLac"])
        XCTAssertEqual(found.dec, -43.019)
        XCTAssertNil(try read(.mast, #"{"resolvedCoordinate":[],"status":""}"#))
        found = try XCTUnwrap(read(.ned, #"{"Preferred": {"Name": "NGC 0104", "Position": {"RA": 6.022329, "Dec": -72.081444}, "ObjType": {"Value": "*Cl"}}, "ResultCode": 3}"#))
        XCTAssertEqual(found.name, "NGC 0104")
        XCTAssertNil(try read(.ned, #"{"Interpreted": {"Name": "Zwicky 0002"}, "ResultCode": 2}"#))
        XCTAssertThrowsError(try read(.ned, "nothing"))
    }

    func testFilters() {
        XCTAssertEqual(Filters.wavelength(filter: "SDSS r"), Filters.wavelength(filter: "r"))
        XCTAssertEqual(Filters.wavelength(filter: "r DECam SDSS c0002 6415.0 1480.0"), 617)
        XCTAssertEqual(Filters.wavelength(filter: "F814W"), 814)
        XCTAssertEqual(Filters.wavelength(filter: "F160W"), 1600)
        XCTAssertEqual(Filters.wavelength(filter: "F444W", isWebb: true), 4440)
        XCTAssertEqual(Filters.wavelength(filter: "Halpha"), 656)
        XCTAssertNil(Filters.wavelength(filter: "Clear"))
        // The longest one is red; of two images, the second colour is taken twice
        XCTAssertEqual(Filters.channels([481, 617, 752, 866, 962]), [4, 2, 0])
        XCTAssertEqual(Filters.channels([445, 658, 551]), [1, 2, 0])
        XCTAssertEqual(Filters.channels([481, 752]), [1, 0, 0])
        XCTAssertEqual(Filters.channels([481, nil, 752]), [0, 1, 2])
        XCTAssertEqual(Filters.channels([617, 617]), [0, 1, 1])
        XCTAssertEqual(Filters.channels([617]), [])
    }

    func testNamesOfLists() throws {
        func columns(_ names: String...) -> [FITSColumn] {
            names.enumerated().map { FITSColumn(index: $0.offset + 1, name: $0.element, format: "1QD", unit: nil, typeCode: -82, repeatCount: 0) }
        }
        let ztf = columns("p.jd", "p.fid", "p.diffmaglim", "p.magpsf", "p.sigmapsf", "p.magap", "p.sigmagap", "p.aimage")
        XCTAssertEqual(FITSColumn.lightCurve(in: ztf)?.y.name, "p.magpsf")
        XCTAssertEqual(ztf[3].errors(in: ztf)?.name, "p.sigmapsf")
        XCTAssertEqual(ztf[5].errors(in: ztf)?.name, "p.sigmagap")
        XCTAssertNil(ztf[2].errors(in: ztf))
        XCTAssertTrue(ztf[3].isMagnitude)
        XCTAssertFalse(ztf[7].isMagnitude)
        let rubin = columns("a.time", "s.timeProcessedMjdTai", "s.midpointMjdTai", "s.apFlux", "s.apFluxErr", "s.psfFlux", "s.psfFluxErr", "f.psfFluxErr")
        let found = try XCTUnwrap(FITSColumn.lightCurve(in: rubin))
        XCTAssertEqual([found.x.name, found.y.name, found.y.errors(in: rubin)?.name], ["s.midpointMjdTai", "s.psfFlux", "s.psfFluxErr"])
        let fink = columns("cjd", "cmagpsf", "csigmapsf")
        XCTAssertEqual(fink[1].errors(in: fink)?.name, "csigmapsf")
    }
}

private extension FITSHDU.Content {
    var columns: [FITSColumn] { if case .table(_, let columns) = self { return columns } else { return [] } }
}
