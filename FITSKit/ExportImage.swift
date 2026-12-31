import CFITSIO
import Foundation

extension FITSFile {
    /// Pixels to take at a time.
    private static let pixelsTaken = 4_000_000

    /// Saves a plane of an image as it is after the corrections, without what is cropped, with its header.
    public func save(_ hdu: FITSHDU, plane: Int, corrected correction: ImageCorrection, to url: URL) throws {
        guard case .image(let axes, let bitpix) = hdu.content, axes.count >= 2 else { throw FITSError("Not an image") }
        try replace(url) { new in
            var out: UnsafeMutablePointer<fitsfile>?
            try check { ffdkinit(&out, new.path, &$0) }
            var isClosed = false
            defer {
                var status: Int32 = 0
                if !isClosed { ffclos(out, &status) }
                ffcmsg()
            }
            // Keywords there may be of the whole file
            if let first = hdus.first, first.index != hdu.index, !first.hasData {
                try select(first)
                try check { ffcphd(fptr, out, &$0) }
            }
            // Integers of 32 bits have more digits than there are in a number of these
            let isDouble = [32, 64, -64].contains(bitpix)
            var size = [correction.x.count, correction.y.count] + [Int](repeating: 1, count: axes.count - 2)
            try check { ffcrim(out, isDouble ? DOUBLE_IMG : FLOAT_IMG, Int32(size.count), &size, &$0) }
            try select(hdu)
            if hdu.cells == nil { try copyRecords(to: out) } else {
                for card in hdu.header.cards {
                    var status: Int32 = 0
                    if ffprec(out, card.raw, &status) != 0 { ffcmsg() }
                }
            }
            try move(out, hdu, axes, plane: plane, x: correction.x, y: correction.y)
            let of = "HDU \(hdu.index)" + (axes.dropFirst(2).reduce(1, *) > 1 ? ", plane \(plane + 1)" : "")
            for note in ["made from \(self.url.lastPathComponent), \(of)"] + correction.notes {
                let plain = String(String.UnicodeScalarView(note.unicodeScalars.map { (32..<127).contains($0.value) ? $0 : "?" }))
                try check { ffphis(out, "FView: " + plain, &$0) }
            }
            if isDouble { try copy(Double.self, TDOUBLE, axes, plane, correction, to: out) } else { try copy(Float.self, TFLOAT, axes, plane, correction, to: out) }
            isClosed = true
            try check { ffclos(out, &$0) }
        }
    }

    /// Records of the selected HDU, but for those of how its pixels are stored, and of what they were.
    private func copyRecords(to out: UnsafeMutablePointer<fitsfile>?) throws {
        var count: Int32 = 0, more: Int32 = 0
        try check { ffghsp(fptr, &count, &more, &$0) }
        let left = [TYP_STRUC_KEY, TYP_CMPRS_KEY, TYP_SCAL_KEY, TYP_NULL_KEY, TYP_DIM_KEY, TYP_RANG_KEY, TYP_CKSUM_KEY]
        var isLeft = false
        for i in stride(from: Int32(1), through: count, by: 1) {
            var card = [CChar](repeating: 0, count: Int(FLEN_CARD))
            try check { ffgrec(fptr, i, &card, &$0) }
            let type = ffgkcl(&card)
            // The rest of a long value goes with it
            if type != TYP_CONT_KEY { isLeft = left.contains(type) || String(cString: card).hasPrefix("THEAP ") }
            guard !isLeft else { continue }
            for j in 0..<card.count where card[j] != 0 && !(32..<127).contains(card[j]) { card[j] = 32 }
            var status: Int32 = 0
            // One that is not legal is not worth failing for
            if ffprec(out, card, &status) != 0 { ffcmsg() }
        }
    }

    /// Makes what the header tells of the pixels be of those left.
    private func move(_ out: UnsafeMutablePointer<fitsfile>?, _ hdu: FITSHDU, _ axes: [Int], plane: Int, x: Range<Int>, y: Range<Int>) throws {
        var offsets = [x.lowerBound, y.lowerBound], rest = plane
        for length in axes.dropFirst(2) {
            offsets.append(rest % length)
            rest /= length
        }
        func value(_ key: String) -> Double? {
            var value = 0.0, status: Int32 = 0
            if ffgkyd(out, key, &value, nil, &status) == 0 { return value }
            ffcmsg()
            return nil
        }
        func has(_ key: String) -> Bool {
            var status: Int32 = 0, card = [CChar](repeating: 0, count: Int(FLEN_CARD))
            if ffgcrd(out, key, &card, &status) == 0 { return true }
            ffcmsg()
            return false
        }
        for (i, offset) in offsets.enumerated() where offset != 0 {
            // There may be several systems of coordinates, with letters
            for system in [""] + (0..<26).map({ String(UnicodeScalar(UInt8(65 + $0))) }) {
                let key = "CRPIX\(i + 1)\(system)"
                // It is 0 if there is none
                guard let pixel = value(key) ?? (["CRVAL", "CTYPE", "CDELT"].contains { has("\($0)\(i + 1)\(system)") } ? 0 : nil) else { continue }
                try check { ffukyd(out, key, pixel - Double(offset), -15, nil, &$0) }
            }
            // Physical coordinates of IRAF, and those of the plates of the Digitized Sky Survey
            if let shift = value("LTV\(i + 1)") { try check { ffukyd(out, "LTV\(i + 1)", shift - Double(offset), -15, nil, &$0) } }
            if let corner = value("CNPIX\(i + 1)") { try check { ffukyd(out, "CNPIX\(i + 1)", corner + Double(offset), -15, nil, &$0) } }
        }

        guard x != 0..<axes[0] || y != 0..<axes[1] else { return }
        let section = DataSection(hdu.header, axes: axes).map { (x: $0.x.clamped(to: x), y: $0.y.clamped(to: y)) }
        for key in ["DATASEC", "TRIMSEC", "BIASSEC"] where has(key) {
            if key == "DATASEC", let section, !section.x.isEmpty, !section.y.isEmpty {
                let text = "[\(section.x.lowerBound - x.lowerBound + 1):\(section.x.upperBound - x.lowerBound),\(section.y.lowerBound - y.lowerBound + 1):\(section.y.upperBound - y.lowerBound)]"
                try check { ffukys(out, key, text, nil, &$0) }
            } else {
                try check { ffdkey(out, key, &$0) }
            }
        }
    }

    private func copy<T: BinaryFloatingPoint & BitwiseCopyable>(_: T.Type, _ type: Int32, _ axes: [Int], _ plane: Int, _ correction: ImageCorrection,
                                                               to out: UnsafeMutablePointer<fitsfile>?) throws {
        let width = correction.x.count, height = correction.y.count, taken = max(1, Self.pixelsTaken / width)
        for first in stride(from: 0, to: height, by: taken) {
            let rows = min(taken, height - first)
            var pixels = [T](repeating: .nan, count: width * rows)
            try readRectangle(axes, plane: plane, x: correction.x.lowerBound, y: correction.y.lowerBound + first, width: width, height: rows, into: &pixels, corrected: correction)
            try check { ffppr(out, type, Int64(first * width + 1), Int64(pixels.count), &pixels, &$0) }
        }
    }
}
