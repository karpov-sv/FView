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
}
