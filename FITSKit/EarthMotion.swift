import Foundation

/// The motion of the observer towards an object, around the barycentre of the Solar System, by what the header tells.
public struct EarthMotion: Sendable, Equatable {
    public enum State: Sendable {
        /// The wavelengths are corrected for it already, or are not, or nothing is said.
        case applied, absent, unknown
    }

    /// To be added to velocities measured, in km/s. Nil if the time or the position is not known.
    public let velocity: Double?
    public let state: State
    /// The same as the header has it, which may be of the other sign or for the Sun.
    public let given: String?
    /// Whether the time is of the middle of the exposure.
    public let isMiddle: Bool
    /// Without it the velocity is for the centre of the Earth, to half a km/s.
    public let hasPlace: Bool

    /// - Parameter headers: Of the HDU, and of the primary one.
    public init?(_ headers: [FITSHeader]) {
        let source = Source(headers: headers)
        (state, given) = source.correction()
        let time = source.time(), place = source.place()
        (isMiddle, hasPlace) = (time?.isMiddle ?? false, place != nil)
        if let time, let position = source.position(), !source.isInSpace {
            velocity = Self.velocity(mjd: time.mjd, ra: position.ra, dec: position.dec, equinox: position.equinox, place: place)
        } else {
            velocity = nil
        }
        if velocity == nil, given == nil, state == .unknown { return nil }
    }

    // MARK: Header

    private struct Source {
        let headers: [FITSHeader]

        private func text(_ keys: [String]) -> String? { keys.lazy.compactMap { key in headers.lazy.compactMap { $0.string(key) }.first }.first }
        private func number(_ keys: [String]) -> Double? { keys.lazy.compactMap { key in headers.lazy.compactMap { $0.double(key) }.first }.first { $0.isFinite } }
        private func comment(_ key: String) -> String { headers.lazy.compactMap { $0.cards.first { $0.key.uppercased() == key } }.first?.comment.lowercased() ?? "" }

        var isInSpace: Bool {
            guard let name = text(["TELESCOP"])?.uppercased() else { return false }
            return ["HST", "IUE", "FUSE", "JWST", "GALEX", "EUVE", "GAIA"].contains { name.hasPrefix($0) }
        }

        func correction() -> (State, String?) {
            var given: String?
            let keys = ["HELIO_RV", "VHELIO", "BARYDV", "VBARY", "HEL_COR", "HELCORR", "HELIOCOR", "BARYCORR", "BARY_COR", "BERV", "ESO DRS BERV", "ESO QC VRAD BARYCOR", "ESO QC VRAD HELICOR"]
            if let key = keys.first(where: { number([$0]) != nil }), let value = number([key]) { given = "\(key) = " + String(format: "%.6g", value) }
            if let system = text(["SPECSYS"])?.uppercased() {
                if ["BARY", "HELIO", "SSB", "LSR"].contains(where: system.hasPrefix) { return (.applied, given ?? "SPECSYS = \(system)") }
                if system.hasPrefix("TOPO") { return (.absent, given) }
            }
            if let flag = text(["HELIO"]), ["T", "F"].contains(flag) { return (flag == "T" ? .applied : .absent, given) }
            // SDSS; HARPS; and dopcor of IRAF
            if number(["HELIO_RV", "ESO DRS BERV"]) != nil { return (.applied, given) }
            if let card = headers.lazy.flatMap(\.cards).first(where: { $0.key.uppercased().hasPrefix("DOPCOR") && $0.value != nil }) { return (.applied, given ?? "\(card.key) = \(card.value!)") }
            return (.unknown, given)
        }

        // MARK: Time

        /// Modified Julian date of 2026-03-07, 2026/03/07 or 07/03/98, with the time of the day if it is there.
        private func date(_ text: String) -> (day: Double, time: Double?)? {
            let halves = text.split(whereSeparator: { "Tt ".contains($0) }), parts = (halves.first ?? "").split(whereSeparator: { "-/".contains($0) }).compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            // The old form has the day first
            let isOld = halves[0].contains("/") && parts[0] < 100 && parts[2] < 100
            let (year, month, day) = isOld ? (1900 + parts[2], parts[1], parts[0]) : (parts[0], parts[1], parts[2])
            guard (1850...2200).contains(year), (1...12).contains(month), (1...31).contains(day) else { return nil }
            let a = (14 - month) / 12, y = year + 4800 - a, m = month + 12 * a - 3
            let number = day + (153 * m + 2) / 5 + 365 * y + y / 4 - y / 100 + y / 400 - 32045
            return (Double(number) - 2_400_001, halves.count > 1 ? clock(String(halves[1])) : nil)
        }

        private func clock(_ text: String) -> Double? {
            let text = text.hasSuffix("Z") ? String(text.dropLast()) : text
            return AngleText(text).flatMap { $0.isSexagesimal && (0..<24).contains($0.value) ? $0.value / 24 : nil }
        }

        func time() -> (mjd: Double, isMiddle: Bool)? {
            func isSensible(_ mjd: Double) -> Bool { (0..<130_000).contains(mjd) }
            if let mjd = number(["MJD-AVG", "MJD-MID", "MJDMID"]), isSensible(mjd) { return (mjd, true) }
            if let text = text(["DATE-AVG", "DATE-MID"]), let (day, inside) = date(text), let inside { return (day + inside, true) }
            let exposure = number(["EXPTIME", "EXPOSURE"]).flatMap { (0..<1e6).contains($0) ? $0 / 86400 : nil }
            func fromStart(_ mjd: Double) -> (Double, Bool) { (mjd + (exposure ?? 0) / 2, exposure != nil) }
            if let key = ["DATE-OBS", "DATE_OBS"].first(where: { text([$0]) != nil }), let text = text([key]), let (day, inside) = date(text) {
                let note = comment(key)
                if let inside, note.contains("median") || note.contains("middle") || note.contains("mid-") { return (day + inside, true) }
                // UT goes first, others being local at times
                if let time = inside ?? ["UT", "UTC-OBS", "UT-OBS", "UTSTART", "UTC", "TIME-OBS"].lazy.compactMap({ self.text([$0]).flatMap(clock) }).first {
                    if let middle = self.text(["UTMIDDLE", "UTMID", "UT-MID"]).flatMap(clock) {
                        // It may be after midnight, and is wrong at times
                        let delay = middle < time ? middle + 1 - time : middle - time
                        if delay <= (exposure ?? 0) * 1.5 + 0.01 { return (day + time + delay, true) }
                    }
                    return fromStart(day + time)
                }
            }
            // Often only the day
            if let mjd = number(["MJD-OBS", "MJD"]), isSensible(mjd), mjd != mjd.rounded() { return fromStart(mjd) }
            if let jd = number(["JD", "HJD", "BJD", "JDATE"]), isSensible(jd - 2_400_000.5) { return (jd - 2_400_000.5, false) }
            return nil
        }

        // MARK: Place and position

        func position() -> (ra: Double, dec: Double, equinox: Double)? {
            let pairs = [("RA", "DEC"), ("OBJRA", "OBJDEC"), ("OBJCTRA", "OBJCTDEC"), ("RA_OBJ", "DEC_OBJ"), ("RA_TARG", "DEC_TARG"), ("PLUG_RA", "PLUG_DEC"), ("CAT-RA", "CAT-DEC"), ("TELRA", "TELDEC")]
            let known = pairs.compactMap { keys -> (ra: AngleText, dec: AngleText, key: String)? in
                guard let ra = text([keys.0]).flatMap({ AngleText($0) }), let dec = text([keys.1]).flatMap({ AngleText($0) }) else { return nil }
                return (ra, dec, keys.0)
            }
            // A plain number may be of hours without a word about it
            guard let found = known.first(where: \.ra.isSexagesimal) ?? known.first else { return nil }
            let note = comment(found.key), isInHours = found.ra.unit == .hours || found.ra.unit == .none && (found.ra.isSexagesimal || note.contains("hour") || note.contains("[h"))
            let ra = found.ra.value * (isInHours ? 15 : 1), dec = found.dec.value
            guard (0...360).contains(ra), abs(dec) <= 90, ra != 0 || dec != 0 else { return nil }
            let equinox = number(["EQUINOX", "EPOCH"]) ?? 2000
            return (ra, dec, (1800...2200).contains(equinox) ? equinox : 2000)
        }

        /// Latitude and longitude, to the east.
        func place() -> (latitude: Double, longitude: Double)? {
            func angle(_ keys: [String]) -> (value: Double, key: String)? {
                keys.lazy.compactMap { key in text([key]).flatMap { AngleText($0) }.map { ($0.value, key) } }.first
            }
            if let latitude = angle(["LATITUDE", "LATITUD", "SITELAT", "GEOLAT", "OBS-LAT", "OBSLAT", "LAT-OBS", "LAT_OBS", "OBSGEO-B", "ESO TEL GEOLAT"]),
               let longitude = angle(["LONGITUD", "LONGITUDE", "SITELONG", "GEOLON", "GEOLONG", "OBS-LONG", "OBSLONG", "OBSLON", "LONG-OBS", "LONG_OBS", "OBSGEO-L", "ESO TEL GEOLON"]),
               abs(latitude.value) <= 90, abs(longitude.value) <= 360, latitude.value != 0 || longitude.value != 0 {
                return (latitude.value, longitude.value * (comment(longitude.key).contains("west") ? -1 : 1))
            }
            let names = ["OBSERVAT", "TELESCOP", "SITENAME"].compactMap { text([$0])?.uppercased() }
            return Self.places.first { place in names.contains { $0.contains(place.name) } }.map { ($0.latitude, $0.longitude) }
        }

        /// For headers that have only a name.
        private static let places: [(name: String, latitude: Double, longitude: Double)] = [
            ("SAO RAS", 43.647, 41.441), ("BTA", 43.647, 41.441), ("PARANAL", -24.627, -70.405), ("ESO-VLT", -24.627, -70.405), ("LA SILLA", -29.257, -70.738),
            ("LA PALMA", 28.761, -17.882), ("KITT PEAK", 31.958, -111.597), ("KPNO", 31.958, -111.597), ("MAUNA KEA", 19.826, -155.475), ("KECK", 19.826, -155.475),
            ("PALOMAR", 33.356, -116.865), ("LAS CAMPANAS", -29.015, -70.693), ("SDSS", 32.780, -105.820), ("CALAR ALTO", 37.224, -2.546), ("LICK", 37.341, -121.643),
            ("MCDONALD", 30.672, -104.022), ("ONDREJOV", 49.911, 14.784),
        ]
    }

    // MARK: Motion

    /// In km/s towards a position in degrees, to some 10 m/s: by the mean orbits of the Earth, the Moon and the large planets.
    /// - Parameter place: Latitude and longitude to the east. Nil for the centre of the Earth.
    static func velocity(mjd: Double, ra: Double, dec: Double, equinox: Double = 2000, place: (latitude: Double, longitude: Double)?) -> Double {
        let degree = Double.pi / 180
        /// Of the Earth in the ecliptic of J2000, in astronomical units.
        func position(_ mjd: Double) -> SIMD3<Double> {
            let t = (mjd - 51544.5) / 36525
            func onOrbit(_ a: Double, _ e: Double, _ mean: Double, _ perihelion: Double) -> SIMD3<Double> {
                let m = (mean - perihelion) * degree
                var anomaly = m
                for _ in 0..<6 { anomaly -= (anomaly - e * sin(anomaly) - m) / (1 - e * cos(anomaly)) }
                let x = a * (cos(anomaly) - e), y = a * (1 - e * e).squareRoot() * sin(anomaly), p = perihelion * degree
                return SIMD3(x * cos(p) - y * sin(p), x * sin(p) + y * cos(p), 0)
            }
            // The centre of masses with the Moon
            var earth = onOrbit(1.00000261, 0.01671123 - 0.00004392 * t, 100.46457166 + 35999.37244981 * t, 102.93768193 + 0.32327364 * t)
            // The Moon in the ecliptic of the date, which is the same to what is needed here
            let days = mjd - 51544.5, anomaly = (134.963 + 13.064993 * days) * degree, elongation = (297.850 + 12.190749 * days) * degree
            let longitude = (218.316 + 13.176396 * days - 1.397 * t + 6.289 * sin(anomaly) + 1.274 * sin(2 * elongation - anomaly) + 0.658 * sin(2 * elongation)) * degree
            let latitude = 5.128 * sin((93.272 + 13.229350 * days) * degree) * degree
            let distance = (385001 - 20905 * cos(anomaly) - 3699 * cos(2 * elongation - anomaly) - 2956 * cos(2 * elongation)) / 149_597_870.7
            earth -= SIMD3(cos(latitude) * cos(longitude), cos(latitude) * sin(longitude), sin(latitude)) * distance / 82.3006
            // The Sun around the barycentre
            for (mass, a, e, mean, rate, perihelion) in [(1047.349, 5.202887, 0.048386, 34.396441, 3034.746128, 14.728480), (3497.898, 9.536676, 0.053862, 49.954244, 1222.493622, 92.598878),
                                                         (22902.98, 19.189165, 0.047257, 313.238105, 428.482028, 170.954276), (19412.24, 30.069923, 0.008590, -55.120030, 218.459453, 44.964762)] {
                earth -= onOrbit(a, e, mean + rate * t, perihelion) / mass
            }
            return earth
        }
        let step = 0.25, inEcliptic = (position(mjd + step) - position(mjd - step)) * (149_597_870.7 / (2 * step * 86400))
        let tilt = 23.439291 * degree
        var velocity = SIMD3(inEcliptic.x, inEcliptic.y * cos(tilt) - inEcliptic.z * sin(tilt), inEcliptic.y * sin(tilt) + inEcliptic.z * cos(tilt))

        /// Between the equinoxes of a date and of J2000.
        func precession(from years: Double) -> (SIMD3<Double>) -> SIMD3<Double> {
            let t = years / 100, zeta = 0.640616 * t * degree, z = 0.640616 * t * degree, theta = 0.556753 * t * degree
            return { v in
                // Back by z around the pole, by theta, and by zeta
                let a = SIMD3(v.x * cos(z) + v.y * sin(z), -v.x * sin(z) + v.y * cos(z), v.z)
                let b = SIMD3(a.x * cos(theta) + a.z * sin(theta), a.y, -a.x * sin(theta) + a.z * cos(theta))
                return SIMD3(b.x * cos(zeta) + b.y * sin(zeta), -b.x * sin(zeta) + b.y * cos(zeta), b.z)
            }
        }
        if let place {
            let days = mjd - 51544.5, sidereal = (280.46061837 + 360.98564736629 * days + place.longitude) * degree, latitude = place.latitude * degree
            // Of the ellipsoid
            let radius = 6378.137 * cos(latitude) / (1 - 0.00669438 * sin(latitude) * sin(latitude)).squareRoot(), speed = radius * 7.292115e-5
            velocity += precession(from: days / 365.25)(SIMD3(-sin(sidereal), cos(sidereal), 0) * speed)
        }
        let direction = precession(from: equinox - 2000)(SIMD3(cos(dec * degree) * cos(ra * degree), cos(dec * degree) * sin(ra * degree), sin(dec * degree)))
        return (velocity * direction).sum()
    }
}
