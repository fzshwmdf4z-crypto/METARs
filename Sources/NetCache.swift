import Foundation

/// Durable, URL-keyed disk cache for weather/aeronautical GETs, so data pulled while online (including
/// by "Download route") is still viewable with NO service — flagged expired once past its validity window.
///
/// Design: every response is written to Caches/NetCache/<sha of URL>.{bin,json} with a fetch timestamp and
/// a product tag. `CachedFetch.data(for:product:)` fetches live when online and refreshes the cache; when
/// offline or the request fails it serves the stored copy (if any) with its age. Views pull live when
/// connected and otherwise show the cached copy, marking it expired per `WxProduct.validity`.
enum WxProduct: String, Codable {
    case metar, taf, pirep, sigmet, airmet, gairmet, notam, tfr, datis, winds, wxchart, other

    /// How long the data is considered current after it was fetched. Past this, a cached copy is shown
    /// as EXPIRED. (Issuance cadence of the product, with slack.)
    var validity: TimeInterval {
        switch self {
        case .metar:   return 75 * 60          // hourly (+specials)
        case .datis:   return 75 * 60
        case .pirep:   return 90 * 60
        case .gairmet: return 3 * 3600
        case .taf, .sigmet, .airmet, .winds: return 6 * 3600
        case .wxchart: return 6 * 3600
        case .notam:   return 12 * 3600
        case .tfr:     return 12 * 3600
        case .other:   return 6 * 3600
        }
    }

    var label: String {
        switch self {
        case .metar: return "METARs"; case .taf: return "TAFs"; case .pirep: return "PIREPs"
        case .sigmet: return "SIGMETs"; case .airmet: return "AIRMETs"; case .gairmet: return "G-AIRMETs"
        case .notam: return "NOTAMs"; case .tfr: return "TFRs"; case .datis: return "D-ATIS"
        case .winds: return "winds aloft"; case .wxchart: return "weather charts"; case .other: return "data"
        }
    }
}

/// Result of a cached fetch: the bytes, whether they came from the cache (not live), when they were
/// fetched, and whether that is now past the product's validity window.
struct CachedResult {
    let data: Data
    let fromCache: Bool
    let asOf: Date
    let product: WxProduct
    var age: TimeInterval { Date().timeIntervalSince(asOf) }
    var isExpired: Bool { age > product.validity }
    /// "live", "cached 14:32Z", or "EXPIRED · 14:32Z".
    var freshness: String {
        if !fromCache { return "live" }
        let f = DateFormatter(); f.dateFormat = "HH:mm"; f.timeZone = TimeZone(identifier: "UTC")
        return "\(isExpired ? "EXPIRED" : "cached") · \(f.string(from: asOf))Z"
    }
}

enum NetCache {
    private static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NetCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private struct Meta: Codable { let date: Date; let product: String; let url: String }

    /// Stable filename from the full request URL (incl. query), avoiding filesystem-hostile characters.
    private static func key(_ url: URL) -> String {
        let s = url.absoluteString
        var h: UInt64 = 1469598103934665603      // FNV-1a 64
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(format: "%016llx", h)
    }

    private static func paths(_ url: URL) -> (bin: URL, meta: URL) {
        let k = key(url)
        return (dir.appendingPathComponent(k + ".bin"), dir.appendingPathComponent(k + ".json"))
    }

    static func store(_ url: URL, _ data: Data, product: WxProduct, date: Date = Date()) {
        let p = paths(url)
        try? data.write(to: p.bin, options: .atomic)
        if let m = try? JSONEncoder().encode(Meta(date: date, product: product.rawValue, url: url.absoluteString)) {
            try? m.write(to: p.meta, options: .atomic)
        }
    }

    static func load(_ url: URL) -> (data: Data, date: Date, product: WxProduct)? {
        let p = paths(url)
        guard let data = try? Data(contentsOf: p.bin),
              let md = try? Data(contentsOf: p.meta),
              let m = try? JSONDecoder().decode(Meta.self, from: md) else { return nil }
        return (data, m.date, WxProduct(rawValue: m.product) ?? .other)
    }

    /// Total bytes and file count, for the storage UI.
    static func info() -> (files: Int, bytes: Int) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let bins = files.filter { $0.pathExtension == "bin" }
        let bytes = bins.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        return (bins.count, bytes)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}

/// Fetch that transparently caches on success and falls back to the cached copy when offline/failing.
enum CachedFetch {
    /// Fetch `req`, caching the response under `product`. When online, pulls live and refreshes the cache.
    /// When offline (or the request fails) returns the stored copy if present — flagged `fromCache` with
    /// its `asOf` date so the caller can mark it expired. Throws only if there is no live data AND no cache.
    static func data(for req: URLRequest, product: WxProduct) async throws -> CachedResult {
        guard let url = req.url else { throw URLError(.badURL) }
        let online = NetGate.online      // lock-protected, nonisolated snapshot of the network path
        if online {
            do {
                let (data, resp) = try await URLSession.shared.data(for: req.allowingSatellite())
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(code) {
                    if !data.isEmpty { NetCache.store(url, data, product: product) }   // don't overwrite good cache with an empty 2xx
                    return CachedResult(data: data, fromCache: false, asOf: Date(), product: product)
                }
                // Non-2xx (e.g. 5xx): prefer a cached copy over surfacing an error.
                if let c = NetCache.load(url) { return CachedResult(data: c.data, fromCache: true, asOf: c.date, product: c.product) }
                throw NSError(domain: "NetCache", code: code,
                              userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
            } catch {
                if let c = NetCache.load(url) { return CachedResult(data: c.data, fromCache: true, asOf: c.date, product: c.product) }
                throw error
            }
        }
        // Offline: serve the cached copy (possibly expired) or report there is none.
        if let c = NetCache.load(url) { return CachedResult(data: c.data, fromCache: true, asOf: c.date, product: c.product) }
        throw NetGate.Offline()
    }
}
