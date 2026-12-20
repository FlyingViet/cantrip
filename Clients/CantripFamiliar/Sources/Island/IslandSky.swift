import CoreLocation
import Foundation
import simd

/// Where the sun is. Location is used only in memory at runtime; it is never saved or logged.
struct IslandPlace: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var isFallback: Bool

    /// Santa Clara, CA — used whenever device location is unavailable or not authorized.
    static let fallback = IslandPlace(latitude: 37.354, longitude: -121.955, isFallback: true)
}

enum IslandPhase: String, Sendable {
    case night, dusk, golden, day

    /// Lamps, windows and the lighthouse are on.
    var lightsOn: Bool { self == .night || self == .dusk }
}

struct IslandSkyPalette: Equatable, Sendable {
    var top: SIMD3<Float>, mid: SIMD3<Float>, bottom: SIMD3<Float>
    var fog: SIMD3<Float>
    var sunColor: SIMD3<Float>
    var sunIntensity: Float
    var ambient: Float
    var phase: IslandPhase
}

struct IslandSunState: Equatable, Sendable {
    var elevation: Double      // degrees above horizon
    var azimuth: Double        // degrees from north, clockwise
    var sunrise: Date?
    var sunset: Date?
    var palette: IslandSkyPalette

    /// Direction the light travels *from* in island space (north = -z), clamped so shadows stay readable.
    var lightDirection: SIMD3<Float> {
        // After dark the key light is a high moon opposite the sun, so shadows stay short and soft.
        let night = elevation < -6
        let e = Float(night ? 42 : max(elevation, 9)) * .pi / 180
        let a = Float(night ? azimuth + 180 : azimuth) * .pi / 180
        return simd_normalize(SIMD3(sin(a) * cos(e), sin(e), -cos(a) * cos(e)))
    }
}

enum IslandSky {
    /// NOAA solar position. `date` is an absolute instant; longitude east positive.
    static func sun(at date: Date, place: IslandPlace) -> (elevation: Double, azimuth: Double) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let comps = cal.dateComponents([.year, .hour, .minute, .second], from: date)
        let doy = Double(cal.ordinality(of: .day, in: .year, for: date) ?? 1)
        let hh = Double(comps.hour ?? 0), mm = Double(comps.minute ?? 0) + Double(comps.second ?? 0) / 60
        let g = 2 * Double.pi / 365 * (doy - 1 + (hh - 12) / 24)
        let eq = 229.18 * (0.000075 + 0.001868 * cos(g) - 0.032077 * sin(g) - 0.014615 * cos(2 * g) - 0.040849 * sin(2 * g))
        let de = 0.006918 - 0.399912 * cos(g) + 0.070257 * sin(g) - 0.006758 * cos(2 * g) + 0.000907 * sin(2 * g)
            - 0.002697 * cos(3 * g) + 0.00148 * sin(3 * g)
        let tst = hh * 60 + mm + eq + 4 * place.longitude
        let ha = (tst / 4 - 180) * .pi / 180, la = place.latitude * .pi / 180
        let el = asin(sin(la) * sin(de) + cos(la) * cos(de) * cos(ha))
        let az = atan2(sin(ha), cos(ha) * sin(la) - tan(de) * cos(la)) + .pi
        return (el * 180 / .pi, az * 180 / .pi)
    }

    /// Sunrise/sunset for the local calendar day containing `date` (scan by minute, -0.833° horizon).
    static func times(on date: Date, place: IslandPlace, calendar: Calendar = .current) -> (rise: Date?, set: Date?) {
        let start = calendar.startOfDay(for: date)
        var rise: Date?, set: Date?
        var prev = sun(at: start, place: place).elevation
        var m = 4
        while m <= 1440 {
            let t = start.addingTimeInterval(Double(m) * 60)
            let e = sun(at: t, place: place).elevation
            if prev < -0.833, e >= -0.833, rise == nil { rise = t }
            if prev >= -0.833, e < -0.833 { set = t }
            prev = e
            m += 4
        }
        return (rise, set)
    }

    private struct Key { let e: Double; let top, mid, bot, fog, sc: UInt32; let si, amb: Float }
    // Keyframes by sun elevation (sky.js).
    private static let keys: [Key] = [
        Key(e: -14, top: 0x0B1433, mid: 0x16244F, bot: 0x2C3D6E, fog: 0x1B2850, sc: 0x9FB8FF, si: 0.75, amb: 0.55),
        Key(e: -4, top: 0x2A3A7A, mid: 0x8E6FA6, bot: 0xFF9C7A, fog: 0x8C7AA0, sc: 0xFF9A70, si: 0.6, amb: 0.85),
        Key(e: 3, top: 0x6E9FDA, mid: 0xFFC9A0, bot: 0xFFAA7E, fog: 0xF5C9AE, sc: 0xFFA25E, si: 2.1, amb: 1.15),
        Key(e: 12, top: 0x86C2F5, mid: 0xDDEBF5, bot: 0xFFE2BF, fog: 0xDCE6E8, sc: 0xFFCF9A, si: 2.4, amb: 1.4),
        Key(e: 25, top: 0x8FD0FF, mid: 0xD4EEFF, bot: 0xFFF1DA, fog: 0xCDEBF5, sc: 0xFFE3BD, si: 2.5, amb: 1.55),
    ]

    static func palette(elevation el: Double) -> IslandSkyPalette {
        var i = 0
        while i < keys.count - 2, el > keys[i + 1].e { i += 1 }
        let a = keys[i], b = keys[i + 1]
        let t = Float(min(1, max(0, (el - a.e) / (b.e - a.e))))
        func l(_ x: UInt32, _ y: UInt32) -> SIMD3<Float> { IslandColor.rgb(x) + (IslandColor.rgb(y) - IslandColor.rgb(x)) * t }
        let phase: IslandPhase = el < -6 ? .night : el < 0.5 ? .dusk : el < 10 ? .golden : .day
        return IslandSkyPalette(top: l(a.top, b.top), mid: l(a.mid, b.mid), bottom: l(a.bot, b.bot), fog: l(a.fog, b.fog),
                                sunColor: l(a.sc, b.sc), sunIntensity: a.si + (b.si - a.si) * t, ambient: a.amb + (b.amb - a.amb) * t, phase: phase)
    }

    static func state(at date: Date, place: IslandPlace) -> IslandSunState {
        let s = sun(at: date, place: place)
        let t = times(on: date, place: place)
        return IslandSunState(elevation: s.elevation, azimuth: s.azimuth, sunrise: t.rise, sunset: t.set, palette: palette(elevation: s.elevation))
    }

    /// `HH:mm` override for QA and screenshots (`-FamiliarIslandTime 21:30`). Applies to today.
    static func overrideDate(_ text: String?, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard let text, case let parts = text.split(separator: ":").compactMap({ Int($0) }), parts.count == 2,
              (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
        return calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: now)
    }

    /// Quiet hours 10 PM – 8 AM local.
    static func isQuietHours(_ date: Date, calendar: Calendar = .current) -> Bool {
        let h = calendar.component(.hour, from: date)
        return h >= 22 || h < 8
    }
}

/// One-shot, in-memory device location for the sun. Never prompts (uses an existing grant only),
/// never persists, never logs coordinates. Falls back to Santa Clara.
@MainActor
final class IslandLocationProvider: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var place = IslandPlace.fallback
    var onChange: ((IslandPlace) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyReduced
    }

    func refresh() {
        let status = manager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways else { return }
        manager.requestLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        // Round to ~10 km: the sun doesn't need more and nothing finer is kept even in memory.
        let lat = (loc.coordinate.latitude * 10).rounded() / 10, lon = (loc.coordinate.longitude * 10).rounded() / 10
        Task { @MainActor in
            let next = IslandPlace(latitude: lat, longitude: lon, isFallback: false)
            guard next != self.place else { return }
            self.place = next
            self.onChange?(next)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
