import CFITSIO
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

    func testCubeShowsMiddlePlane() throws {
        let url = try write { self.image($0, [4, 4, 3], (0..<48).map { Double($0 / 16) }, [], &$1) }
        let file = try FITSFile(url: url)
        let plane = try file.readPlane(file.hdus[0], maxSize: 10)
        XCTAssertEqual(plane.planeIndex, 1)
        XCTAssertEqual(Set(plane.pixels), [1])
        XCTAssertEqual(Set(try file.readPlane(file.hdus[0], maxSize: 10, plane: 2).pixels), [2])
    }

    func testLongStrings() throws {
        let url = try write {
            self.image($0, [4, 4], (0..<16).map(Double.init), ["LONGKEY = 'It''s a &' / first", "CONTINUE  'don''t / stop &' / second", "CONTINUE  'end'", "AFTER   = 'R&'", "OTHER   = 1"], &$1)
        }
        let header = try FITSFile(url: url).hdus[0].header
        XCTAssertEqual(header.string("LONGKEY"), "It's a don't / stop end")
        XCTAssertEqual(header.cards.first { $0.key == "LONGKEY" }?.comment, "first second")
        XCTAssertFalse(header.cards.contains { $0.key == "CONTINUE" })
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
}
