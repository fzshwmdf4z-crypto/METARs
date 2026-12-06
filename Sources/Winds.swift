import Foundation
import CoreLocation

/// Winds aloft from the GFS (with HRRR over North America) via the free Open-Meteo API.
/// The NWS FB winds-aloft tables were discontinued on Nov 3 2026 with the NAM retirement.
/// Pressure-level winds are converted to MSL altitudes using each level's geopotential height.
@MainActor
final class WindsStore: ObservableObject {
    static let shared = WindsStore()

    struct Level { let altFt: Double; let u: Double; let v: Double }    // u/v of the FROM-direction vector, kt
    struct Profile { let coord: CLLocationCoordinate2D; let levels: [Level] }

    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var validTime: Date?
    @Published private(set) var fetched: Date?
    @Published private(set) var loading = false
    @Published var status: String?
    private var lastKey = ""

    static let pressureLevels = [1000, 975, 950, 925, 900, 850, 800, 750, 700, 650, 600]

    var header: String? {
        guard let v = validTime else { return nil }
        let z = DateFormatter(); z.dateFormat = "HH'Z' MMM d"; z.timeZone = TimeZone(identifier: "UTC")
        return "GFS/HRRR via Open-Meteo, valid \(z.string(from: v))"
    }

    /// Fetch profiles for the given sample points (deduplicated to ~0.1°).
    func load(points: [CLLocationCoordinate2D], force: Bool = false) async {
        var seen = Set<String>()
        let pts = points.filter { seen.insert(String(format: "%.1f,%.1f", $0.latitude, $0.longitude)).inserted }.prefix(20)
        guard !pts.isEmpty else { return }
        let key = pts.map { String(format: "%.1f,%.1f", $0.latitude, $0.longitude) }.joined(separator: ";") + "|\(Int(AppState.shared.plannedDeparture.timeIntervalSince1970 / 3600))"
        if !force, key == lastKey, let f = fetched, Date().timeIntervalSince(f) < 1800 { return }
        guard NetGate.online else {
            status = "Winds aloft: no connection. Planning without winds; tap Winds when online."
            return
        }
        loading = true
        defer { loading = false }
        var vars: [String] = []
        for p in Self.pressureLevels {
            vars += ["wind_speed_\(p)hPa", "wind_direction_\(p)hPa", "geopotential_height_\(p)hPa"]
        }
        var comps = URLComponents(string: "https://api.open-meteo.com/v1/gfs")!
        comps.queryItems = [
            URLQueryItem(name: "latitude", value: pts.map { String(format: "%.3f", $0.latitude) }.joined(separator: ",")),
            URLQueryItem(name: "longitude", value: pts.map { String(format: "%.3f", $0.longitude) }.joined(separator: ",")),
            URLQueryItem(name: "hourly", value: vars.joined(separator: ",")),
            URLQueryItem(name: "wind_speed_unit", value: "kn"),
            URLQueryItem(name: "timezone", value: "GMT"),
            URLQueryItem(name: "forecast_days", value: String(min(16, max(2, Int(AppState.shared.plannedDeparture.timeIntervalSinceNow / 86400) + 2))))
        ]
        do {
            var req = URLRequest(url: comps.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            req.setValue("METARs-iOS (personal, non-commercial)", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req.allowingSatellite())
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                status = "Winds aloft: HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"
                return
            }
            let json = try JSONSerialization.jsonObject(with: data)
            let blocks: [[String: Any]] = (json as? [[String: Any]]) ?? [(json as? [String: Any]) ?? [:]]
            let target = AppState.shared.plannedDeparture
            var out: [Profile] = []
            var valid: Date?
            for (i, b) in blocks.enumerated() where i < pts.count {
                guard let hourly = b["hourly"] as? [String: Any], let times = hourly["time"] as? [String] else { continue }
                let idx = Self.nearestIndex(times, to: target)
                if valid == nil { valid = Self.parseTime(times[idx]) }
                var levels: [Level] = []
                for p in Self.pressureLevels {
                    guard let spd = Self.value(hourly["wind_speed_\(p)hPa"], idx),
                          let dir = Self.value(hourly["wind_direction_\(p)hPa"], idx),
                          let gh = Self.value(hourly["geopotential_height_\(p)hPa"], idx) else { continue }
                    let r = dir * .pi / 180
                    levels.append(Level(altFt: gh * 3.28084, u: spd * sin(r), v: spd * cos(r)))
                }
                levels.sort { $0.altFt < $1.altFt }
                if !levels.isEmpty { out.append(Profile(coord: pts[i], levels: levels)) }
            }
            guard !out.isEmpty else { status = "Winds aloft: no data returned"; return }
            profiles = out
            validTime = valid
            fetched = Date()
            lastKey = key
            status = nil
        } catch let err {
            status = "Winds aloft: \(err.localizedDescription)"
        }
    }

    private static func value(_ any: Any?, _ i: Int) -> Double? {
        guard let a = any as? [Any], i < a.count else { return nil }
        return (a[i] as? NSNumber)?.doubleValue
    }

    private static func parseTime(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return f.date(from: s)
    }

    private static func nearestIndex(_ times: [String], to target: Date) -> Int {
        var best = 0, bestDiff = Double.infinity
        for (i, t) in times.enumerated() {
            guard let d = parseTime(t) else { continue }
            let diff = abs(d.timeIntervalSince(target))
            if diff < bestDiff { bestDiff = diff; best = i }
        }
        return best
    }

    /// Wind (from-direction °true, kt) at a point and MSL altitude; nil if no data.
    func wind(at c: CLLocationCoordinate2D, altitude: Double) -> (dir: Double, spd: Double)? {
        guard !profiles.isEmpty else { return nil }
        let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
        let near = profiles
            .map { ($0, max(here.distance(from: CLLocation(latitude: $0.coord.latitude, longitude: $0.coord.longitude)) / 1852, 1)) }
            .sorted { $0.1 < $1.1 }
            .prefix(3)
        var u = 0.0, v = 0.0, ws = 0.0
        for (p, d) in near {
            guard let w = Self.interpolate(p.levels, altitude) else { continue }
            let wt = 1 / (d * d)
            u += w.u * wt; v += w.v * wt; ws += wt
        }
        guard ws > 0 else { return nil }
        u /= ws; v /= ws
        return ((atan2(u, v) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360), (u * u + v * v).squareRoot())
    }

    private static func interpolate(_ lv: [Level], _ a: Double) -> (u: Double, v: Double)? {
        guard let lo = lv.first, let hi = lv.last else { return nil }
        if a <= lo.altFt { return (lo.u, lo.v) }
        if a >= hi.altFt { return (hi.u, hi.v) }
        for i in 1..<lv.count where lv[i].altFt >= a {
            let p0 = lv[i - 1], p1 = lv[i]
            let f = (a - p0.altFt) / max(p1.altFt - p0.altFt, 1)
            return (p0.u + (p1.u - p0.u) * f, p0.v + (p1.v - p0.v) * f)
        }
        return (hi.u, hi.v)
    }
}
