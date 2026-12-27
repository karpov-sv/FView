import Foundation

/// The wavelengths of filters, for images taken in them to be put in order.
public enum Filters {
    /// In nanometres, by the names other than those of the photometric bands.
    private static let known: [String: Double] = [
        "blue": 450, "green": 540, "red": 650, "nir": 850, "ha": 656, "halpha": 656, "hα": 656, "hb": 486, "hbeta": 486, "hβ": 486,
        "oiii": 501, "o3": 501, "nii": 658, "n2": 658, "sii": 672, "s2": 672, "fuv": 153, "nuv": 231,
        "w1": 3400, "w2": 4600, "w3": 12_000, "w4": 22_000,
    ]

    private static func wavelength(of band: PhotometricBand) -> Double {
        switch band {
        case .U: 365
        case .B: 445
        case .V: 551
        case .R: 658
        case .I: 806
        case .u: 355
        case .g: 481
        case .r: 617
        case .i: 752
        case .z: 866
        case .y: 962
        case .G: 622
        case .BP: 511
        case .RP: 777
        case .J: 1235
        case .H: 1662
        case .Ks: 2159
        }
    }

    /// Of a single name, as `r`, `Halpha` or `F814W`.
    private static func wavelength(word: String, isWebb: Bool) -> Double? {
        if let band = PhotometricBand(filter: word) { return wavelength(of: band) }
        if word == "Y" { return 1020 }
        if let known = known[word.lowercased()] { return known }
        // Of the space telescopes: in nanometres, or in tens of them in the infrared
        guard let match = word.uppercased().wholeMatch(of: /F(\d{3,4})(W2?|M|N|LP|X)/), let number = Double(match.1) else { return nil }
        return isWebb || number < 200 ? number * 10 : number
    }

    /// In nanometres, by the name of a filter, which may have more than that in it. Nil if it is not a known one.
    public static func wavelength(filter name: String, isWebb: Bool = false) -> Double? {
        wavelength(word: name.trimmingCharacters(in: .whitespaces), isWebb: isWebb) ?? words(name).lazy.compactMap { wavelength(word: $0, isWebb: isWebb) }.first
    }

    /// By the header, or by the name of the image if there is nothing there.
    public static func wavelength(header: FITSHeader, primary: FITSHeader?, name: String) -> Double? {
        let headers = [header, primary].compactMap { $0 }, isWebb = headers.contains { $0.string("TELESCOP")?.uppercased() == "JWST" }
        for header in headers {
            for key in ["FILTER", "FILTERS", "CAMFILT", "FILTER1", "FILTER2"] {
                if let filter = header.string(key), let found = wavelength(filter: filter, isWebb: isWebb) { return found }
            }
        }
        // The filter goes after the name of what is there
        return words(name).reversed().lazy.compactMap { wavelength(word: $0, isWebb: isWebb) }.first
    }

    private static func words(_ name: String) -> [String] { name.split { !$0.isLetter && !$0.isNumber }.map(String.init) }

    /// Which of the images are to be the red, the green and the blue, by their wavelengths: the longest one, that in the middle, and the shortest one.
    /// The order is that of the images if some are not known, or are the same. The second of two images is both the green and the blue.
    public static func channels(_ wavelengths: [Double?]) -> [Int] {
        let count = wavelengths.count, known = wavelengths.compactMap { $0 }
        guard count > 1 else { return [] }
        guard known.count == count, Set(known).count == count else { return [0, 1, min(2, count - 1)] }
        let order = (0..<count).sorted { known[$0] > known[$1] }
        return [order[0], order[count / 2], order[count - 1]]
    }
}
