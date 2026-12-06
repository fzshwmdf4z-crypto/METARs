import Foundation

/// Accepts a JSON number or string ("10+", "VRB") so odd API values never break decoding.
struct Flex: Decodable {
    let number: Double?
    let text: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self) {
            number = d; text = nil
        } else if let s = try? c.decode(String.self) {
            number = Double(s.filter { "0123456789.".contains($0) })
            text = s
        } else {
            number = nil; text = nil
        }
    }
}

struct Cloud: Decodable {
    let cover: String?
    let base: Flex?
}

struct Metar: Decodable, Identifiable {
    let icaoId: String
    let name: String?
    let lat: Double?
    let lon: Double?
    let rawOb: String?
    let obsTime: Flex?
    let temp: Flex?
    let dewp: Flex?
    let wdir: Flex?
    let wspd: Flex?
    let wgst: Flex?
    let visib: Flex?
    let altim: Flex?
    let fltCat: String?
    let clouds: [Cloud]?
    /// Station elevation (m) and present weather ("-RA BR", "TSRA", "FZDZ").
    let elev: Flex?
    let wxString: String?

    var id: String { icaoId }

    var observed: Date? {
        obsTime?.number.map { Date(timeIntervalSince1970: $0) }
    }

    /// API reports hPa; convert to inHg (pass through if it already looks like inHg).
    var altimeterInHg: Double? {
        guard let a = altim?.number else { return nil }
        return a > 100 ? a / 33.8639 : a
    }

    var windText: String {
        guard let spd = wspd?.number else { return "—" }
        if spd == 0 { return "Calm" }
        let dir: String
        if let d = wdir?.number { dir = String(format: "%03.0f°", d) }
        else { dir = wdir?.text ?? "—" }
        var s = "\(dir) @ \(Int(spd))"
        if let g = wgst?.number, g > 0 { s += "G\(Int(g))" }
        return s + " kt"
    }

    var visibilityText: String? {
        if let t = visib?.text { return "\(t) SM" }
        if let v = visib?.number { return v == v.rounded() ? "\(Int(v)) SM" : String(format: "%.2g SM", v) }
        return nil
    }

    /// Lowest broken/overcast/vertical-visibility layer, in feet AGL.
    var ceiling: Double? {
        (clouds ?? [])
            .filter { ["BKN", "OVC", "OVX", "VV"].contains($0.cover ?? "") }
            .compactMap { $0.base?.number }
            .min()
    }

    var flightCategory: String? {
        if let f = fltCat, !f.isEmpty { return f }
        let vis = visib?.number
        let ceil = ceiling
        if vis == nil && ceil == nil && clouds == nil { return nil }
        let c = ceil ?? .infinity
        let v = vis ?? .infinity
        if c < 500 || v < 1 { return "LIFR" }
        if c < 1000 || v < 3 { return "IFR" }
        if c <= 3000 || v <= 5 { return "MVFR" }
        return "VFR"
    }
}

enum MetarService {
    static func fetch(_ ids: [String]) async throws -> [Metar] {
        try await fetch(query: [URLQueryItem(name: "ids", value: ids.joined(separator: ","))])
    }

    /// Reports inside a lat/lon box (for "nearest METAR" when a field has none).
    static func fetch(near c: (lat: Double, lon: Double), radiusDeg: Double = 0.8) async throws -> [Metar] {
        let b = String(format: "%.3f,%.3f,%.3f,%.3f", c.lat - radiusDeg, c.lon - radiusDeg * 1.3, c.lat + radiusDeg, c.lon + radiusDeg * 1.3)
        return try await fetch(query: [URLQueryItem(name: "bbox", value: b)])
    }

    static func fetch(query: [URLQueryItem]) async throws -> [Metar] {
        try await fetchResult(query: query).metars
    }

    /// Fetch + the cache freshness (live / cached / expired), so callers can show when it was last pulled.
    /// Online: pulls live and refreshes the offline cache. Offline: serves the cached copy if present
    /// (flagged expired past METAR validity) — see NetCache / CachedFetch.
    static func fetchResult(query: [URLQueryItem]) async throws -> (metars: [Metar], result: CachedResult) {
        var comps = URLComponents(string: "https://aviationweather.gov/api/data/metar")!
        comps.queryItems = query + [URLQueryItem(name: "format", value: "json")]
        var req = URLRequest(url: comps.url!)
        req.setValue("METARs-iOS/1.0", forHTTPHeaderField: "User-Agent")
        // Satellite links are slow; these run in the background, so give them longer.
        req.timeoutInterval = NetGate.slowLink ? 60 : 20

        let result = try await CachedFetch.data(for: req, product: .metar)
        if result.data.isEmpty { return ([], result) }
        let all = (try? JSONDecoder().decode([Metar].self, from: result.data)) ?? []
        // Keep only the newest report per station.
        var latest: [String: Metar] = [:]
        for m in all {
            if let existing = latest[m.icaoId],
               (existing.obsTime?.number ?? 0) >= (m.obsTime?.number ?? 0) { continue }
            latest[m.icaoId] = m
        }
        return (Array(latest.values), result)
    }
}
