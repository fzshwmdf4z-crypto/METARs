import Foundation
import CoreLocation

/// Winds-aloft forecast (FB product) from aviationweather.gov, interpolated in space and altitude.
@MainActor
final class WindsStore: ObservableObject {
    static let shared = WindsStore()

    struct Station { let id: String; let coord: CLLocationCoordinate2D; let levels: [Double: (u: Double, v: Double)] }

    @Published private(set) var stations: [Station] = []
    @Published private(set) var header: String?
    @Published private(set) var fetched: Date?
    @Published var status: String?
    @Published var forecastHours = 6 { didSet { if oldValue != forecastHours { fetched = nil } } }

    func refreshIfNeeded() async {
        if let f = fetched, Date().timeIntervalSince(f) < 3600, !stations.isEmpty { return }
        await refresh()
    }

    func refresh() async {
        let fc = String(format: "%02d", forecastHours)
        for region in ["us", "all"] {
            guard let url = URL(string: "https://aviationweather.gov/api/data/windtemp?region=\(region)&level=low&fcst=\(fc)") else { continue }
            do {
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
                req.setValue("METARs-iOS (personal app)", forHTTPHeaderField: "User-Agent")
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200, let text = String(data: data, encoding: .utf8) else { continue }
                let parsed = Self.parse(text)
                let nasr = NASRStore.shared
                stations = parsed.rows.compactMap { id, lv in
                    guard let e = nasr.resolve(id) ?? nasr.resolve("K" + id), let la = e.lat, let lo = e.lon else { return nil }
                    return Station(id: id, coord: CLLocationCoordinate2D(latitude: la, longitude: lo), levels: lv)
                }
                header = parsed.header
                fetched = Date()
                status = stations.isEmpty ? "Winds aloft: no stations decoded" : nil
                if !stations.isEmpty { return }
            } catch let err {
                status = "Winds aloft: \(err.localizedDescription)"
            }
        }
        if stations.isEmpty && status == nil { status = "Winds aloft unavailable; planning with no wind" }
    }

    /// Parse the FB text product. Values are right-aligned under the FT header (low stations omit low levels).
    static func parse(_ text: String) -> (header: String, rows: [(String, [Double: (u: Double, v: Double)])]) {
        var levels: [Double] = []
        var rows: [(String, [Double: (u: Double, v: Double)])] = []
        var header: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("VALID") || line.hasPrefix("DATA BASED") { header.append(line) }
            let t = line.split(separator: " ").map(String.init)
            guard let first = t.first else { continue }
            if first == "FT" { levels = t.dropFirst().compactMap(Double.init); continue }
            guard !levels.isEmpty, first.count == 3, first.allSatisfy({ $0.isLetter || $0.isNumber }), t.count >= 2 else { continue }
            let vals = Array(t.dropFirst())
            guard vals.count <= levels.count else { continue }
            let lv = Array(levels.suffix(vals.count))
            var out: [Double: (u: Double, v: Double)] = [:]
            for (alt, v) in zip(lv, vals) where alt <= 18_000 {
                if let w = decode(v) {
                    let r = w.dir * .pi / 180
                    out[alt] = (w.spd * sin(r), w.spd * cos(r))
                }
            }
            if !out.isEmpty { rows.append((first, out)) }
        }
        return (header.joined(separator: " · "), rows)
    }

    static func decode(_ s: String) -> (dir: Double, spd: Double)? {
        let d = Array(s)
        guard d.count >= 4, let dd = Int(String(d[0..<2])), let ss = Int(String(d[2..<4])) else { return nil }
        if dd == 99 && ss == 0 { return (0, 0) }          // light and variable
        var dir = Double(dd * 10), spd = Double(ss)
        if dd >= 51 && dd <= 86 { dir = Double((dd - 50) * 10); spd += 100 }
        return (dir, spd)
    }

    /// Wind (from-direction, kt) at a point and altitude; nil if no data.
    func wind(at c: CLLocationCoordinate2D, altitude: Double) -> (dir: Double, spd: Double)? {
        guard !stations.isEmpty else { return nil }
        let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
        let near = stations
            .map { ($0, max(here.distance(from: CLLocation(latitude: $0.coord.latitude, longitude: $0.coord.longitude)) / 1852, 1)) }
            .sorted { $0.1 < $1.1 }
            .prefix(3)
        var u = 0.0, v = 0.0, wsum = 0.0
        for (st, dist) in near {
            guard let w = Self.atAltitude(st.levels, altitude) else { continue }
            let wt = 1 / (dist * dist)
            u += w.u * wt; v += w.v * wt; wsum += wt
        }
        guard wsum > 0 else { return nil }
        u /= wsum; v /= wsum
        let spd = (u * u + v * v).squareRoot()
        let dir = (atan2(u, v) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        return (dir, spd)
    }

    private static func atAltitude(_ lv: [Double: (u: Double, v: Double)], _ a: Double) -> (u: Double, v: Double)? {
        let keys = lv.keys.sorted()
        guard let lo = keys.first, let hi = keys.last else { return nil }
        if a <= lo { return lv[lo] }
        if a >= hi { return lv[hi] }
        for i in 1..<keys.count where keys[i] >= a {
            let k0 = keys[i - 1], k1 = keys[i]
            let f = (a - k0) / (k1 - k0)
            let w0 = lv[k0]!, w1 = lv[k1]!
            return (w0.u + (w1.u - w0.u) * f, w0.v + (w1.v - w0.v) * f)
        }
        return lv[hi]
    }
}
