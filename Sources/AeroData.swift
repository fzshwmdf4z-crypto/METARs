import SwiftUI
import MapKit
import CoreLocation

// MARK: - Models (tools/aero_build.py → release aero-latest)

struct Navaid: Identifiable, Hashable {
    let ident, type, name: String
    let lat, lon: Double
    let freq, chan: String
    let elev: Double?
    let magVar: Int?        // degrees, west positive
    let status, artcc, ndbClass: String
    var id: String { "N|\(ident)|\(type)|\(lat)" }
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var isNDB: Bool { type.hasPrefix("NDB") }
    var freqText: String {
        guard !freq.isEmpty else { return "" }
        if isNDB { return "\(freq) kHz" }
        if let f = Double(freq) { return String(format: "%.2f", f).replacingOccurrences(of: #"0$"#, with: "", options: .regularExpression) }
        return freq
    }
}

struct Fix: Identifiable, Hashable {
    let ident: String
    let lat, lon: Double
    let flags: Int          // 1 enroute low, 2 enroute high, 4 terminal, 8 VFR, 16 compulsory
    let mra: Int?
    var id: String { "F|\(ident)|\(lat)|\(lon)" }
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var isVFR: Bool { flags & 8 != 0 && flags & 7 == 0 }
    var usage: String {
        var u: [String] = []
        if flags & 1 != 0 { u.append("Enroute low") }
        if flags & 2 != 0 { u.append("Enroute high") }
        if flags & 4 != 0 { u.append("Terminal (IAP/SID/STAR)") }
        if flags & 8 != 0 { u.append("VFR") }
        if flags & 16 != 0 { u.append("Compulsory reporting") }
        return u.joined(separator: ", ")
    }
}

struct ArtccBoundary: Identifiable {
    let ident, name, altitude, type: String
    let coords: [CLLocationCoordinate2D]
    let bbox: MKMapRect
    var id: String { "A|\(ident)|\(altitude)|\(type)" }
}

struct ClassAirspace: Identifiable {
    let index: Int
    let cls, localType, name, ident: String
    let lower: String, upper: String
    let hours: String?
    let rings: [[CLLocationCoordinate2D]]
    let bbox: MKMapRect
    var id: Int { index }
    var title: String {
        "Class \(cls)" + (localType.contains("E4") || localType.contains("E3") ? " extension" : localType.contains("E2") ? " surface area"
                         : localType.contains("E5") ? " (transition area)" : "")
    }
    var isE5: Bool { localType.contains("E5") }

    static func limit(_ val: Any?, _ code: String?, _ desc: String?) -> String {
        let v = (val as? Double).map { Int($0) } ?? (val as? Int) ?? Int("\(val ?? "")")
        let c = (code ?? "").uppercased()
        if c == "UNLTD" { return "UNL" }
        if c == "STD", let v { return "FL\(v >= 1000 ? v / 100 : v)" }      // FAA gives flight levels as "180 STD"
        if c == "SFC" || (v == 0 && c != "MSL") { return "SFC" }
        guard let v else { return desc ?? "?" }
        if (desc ?? "").uppercased() == "TNI" || (desc ?? "").uppercased() == "TI" { return "\(v)" }   // to and including
        return c == "MSL" || c.isEmpty ? "\(v)" : "\(v) \(c)"
    }
}

/// Prohibited, restricted, warning, alert areas and MOAs.
struct SpecialAirspace: Identifiable {
    let index: Int
    let type, name: String          // type: P, R, W, A, MOA, D
    let lower, upper: String
    let times, agency, comm, remarks: String?
    let rings: [[CLLocationCoordinate2D]]
    let bbox: MKMapRect
    var id: Int { index }
    var typeName: String {
        switch type {
        case "P": return "Prohibited"
        case "R": return "Restricted"
        case "W": return "Warning"
        case "A": return "Alert"
        case "MOA": return "MOA"
        case "D": return "Danger"
        default: return type
        }
    }
}

/// One leg of an instrument approach from the FAA CIFP. role: A = IAF, B = IF, F = FAF, M = MAP, I = FACF.
struct ApproachLeg: Hashable {
    let fix: String
    let lat, lon: Double
    let role: String
    let altitude: Int?
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var roleName: String {
        switch role { case "A": return "IAF"; case "B": return "IF"; case "F": return "FAF"; case "M": return "MAP"; case "I": return "IF/FACF"; default: return "" }
    }
}

struct Approach: Identifiable, Hashable {
    let id: String              // CIFP id, e.g. I11, R29
    let name: String            // ILS RWY 11
    let transitions: [(name: String, legs: [ApproachLeg])]
    let final: [ApproachLeg]
    static func == (a: Approach, b: Approach) -> Bool { a.id == b.id && a.name == b.name }
    func hash(into h: inout Hasher) { h.combine(id); h.combine(name) }
}

struct AirwayPoint: Hashable { let fix: String; let lat, lon: Double; let mea: Int? }

/// Minimum Sector Altitude from an approach chart (CIFP). Sector bearings are toward the center, magnetic.
struct MSAInfo: Hashable {
    struct Sector: Hashable { let from, to, altitude, radius: Int }
    let center: String
    let lat, lon: Double
    let sectors: [Sector]
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }

    /// Altitude for a point given its magnetic bearing *to* the center.
    func altitude(bearingToCenter b: Double) -> Int? {
        for s in sectors {
            if s.from == s.to { return s.altitude }                     // one sector: whole circle
            let from = Double(s.from), to = Double(s.to)
            let inside = from < to ? (b >= from && b < to) : (b >= from || b < to)
            if inside { return s.altitude }
        }
        return sectors.first?.altitude
    }
}

/// A row of the FAA preferred route database.
struct PreferredRoute: Identifiable, Hashable {
    let orig, route, dest, type, area, altitude, aircraft, direction: String
    var id: String { orig + route + dest + type + altitude }
    var typeName: String {
        switch type {
        case "TEC": return "Tower enroute (TEC)"
        case "L": return "Low altitude"
        case "H": return "High altitude"
        case "LSD": return "Low, single direction"
        case "HSD": return "High, single direction"
        case "SLD": return "Special low"
        case "SHD": return "Special high"
        default: return type
        }
    }
}

/// A center (ARTCC) remote radio site frequency.
struct CenterFreq: Hashable {
    let artcc, site: String
    let lat, lon: Double
    let freq, stratum: String          // LOW, HIGH, LOW/HIGH
}

/// "Boston Center 121.35 (Lake George, 18 NM)".
struct CenterContact: Identifiable, Hashable {
    let center, site, freqs: String
    let nm: Double
    var id: String { site + freqs }
}

/// A point the user created on the map.
struct UserWaypoint: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var lat, lon: Double
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

// MARK: - Route entries for non-airport points

extension NASRIndexEntry {
    init(id: String, icao: String = "", name: String, city: String = "", state: String = "",
         lat: Double?, lon: Double?, site: String, use: String = "", tower: String = "") {
        self.id = id; self.icao = icao; self.name = name; self.city = city; self.state = state
        self.lat = lat; self.lon = lon; self.site = site; self.use = use; self.tower = tower
    }

    /// site: "NAV" navaid, "FIX" fix, "USR" user waypoint, "GPS" present position; anything else is an airport.
    var isAirport: Bool { !["NAV", "FIX", "USR", "GPS"].contains(site) }
    /// NASR TWR_TYPE_CODE: "ATCT", "ATCT-A/C", "ATCT-RAPCON", … are towered; "NON-ATCT" is not.
    var isTowered: Bool { tower.uppercased().hasPrefix("ATCT") || tower == "Y" }
    var coordinate: CLLocationCoordinate2D? {
        guard let lat, let lon else { return nil }
        return .init(latitude: lat, longitude: lon)
    }
    var kindIcon: String {
        switch site {
        case "NAV": return "hexagon"
        case "FIX": return "triangle"
        case "USR": return "flag.fill"
        case "GPS": return "location.fill"
        default: return isTowered ? "airplane.circle.fill" : "airplane.circle"
        }
    }

    static func navaid(_ n: Navaid) -> NASRIndexEntry {
        NASRIndexEntry(id: n.ident, name: "\(n.name) \(n.type)", lat: n.lat, lon: n.lon, site: "NAV", use: n.type)
    }
    static func fix(_ f: Fix) -> NASRIndexEntry {
        NASRIndexEntry(id: f.ident, name: f.isVFR ? "VFR waypoint" : "Fix", lat: f.lat, lon: f.lon, site: "FIX")
    }
    static func user(_ w: UserWaypoint) -> NASRIndexEntry {
        NASRIndexEntry(id: w.name, name: "User waypoint", lat: w.lat, lon: w.lon, site: "USR", use: w.id.uuidString)
    }
    static func gps(_ c: CLLocationCoordinate2D) -> NASRIndexEntry {
        NASRIndexEntry(id: "GPS", name: "Present position", lat: c.latitude, lon: c.longitude, site: "GPS")
    }
}

// MARK: - Simple 1° grid for point lookups

struct PointGrid<T> {
    private var cells: [Int: [T]] = [:]
    private static func key(_ lat: Double, _ lon: Double) -> Int { Int(floor(lat + 90)) * 1000 + Int(floor(lon + 180)) }
    mutating func insert(_ v: T, lat: Double, lon: Double) { cells[Self.key(lat, lon), default: []].append(v) }
    func query(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) -> [T] {
        var out: [T] = []
        let la0 = Int(floor(max(minLat, -89.9) + 90)), la1 = Int(floor(min(maxLat, 89.9) + 90))
        let lo0 = Int(floor(minLon + 180)), lo1 = Int(floor(maxLon + 180))
        guard la1 >= la0, lo1 >= lo0, (la1 - la0 + 1) * (lo1 - lo0 + 1) < 2500 else { return [] }
        for a in la0...la1 { for o in lo0...lo1 { if let c = cells[a * 1000 + o] { out += c } } }
        return out
    }
}

// MARK: - Store

@MainActor
final class AeroStore: ObservableObject {
    static let shared = AeroStore()
    static let base = URL(string: "https://github.com/fzshwmdf4z-crypto/METARs/releases/download/aero-latest/")!
    static let files = ["navaids.zlib", "fixes.zlib", "artcc.zlib", "airspace.zlib", "classe5.zlib", "sua.zlib", "centers.zlib",
                        "approaches.zlib", "airways.zlib", "oroca.zlib", "prefroutes.zlib", "msa.zlib", "moca.zlib", "aero-meta.json"]

    struct Meta: Codable { let effective: String; let built: String?; let navaids: Int?; let fixes: Int?; let artcc: Int?; let airspace: Int?; var airspaceSource: String? = nil; var sua: Int? = nil; var classE5: Int? = nil }

    @Published private(set) var meta: Meta?
    @Published private(set) var navaids: [Navaid] = []
    @Published private(set) var fixes: [Fix] = []
    @Published private(set) var artcc: [ArtccBoundary] = []
    @Published private(set) var airspace: [ClassAirspace] = []
    @Published private(set) var special: [SpecialAirspace] = []
    private(set) var centerFreqs: [CenterFreq] = []
    private(set) var approaches: [String: [Approach]] = [:]       // CIFP airport id (KBED, 5B2)
    private(set) var airways: [String: [[AirwayPoint]]] = [:]
    private(set) var oroca: [String: Int] = [:]                    // "N42W074" → hundreds of feet
    private(set) var preferred: [PreferredRoute] = []
    private(set) var msa: [String: [MSAInfo]] = [:]
    private(set) var moca: [String: [String: Int]] = [:]          // airway → "FROM>TO" → ft
    private(set) var airwayIndex: [String: [(awy: String, seg: Int, pos: Int)]] = [:]
    private(set) var centerNames: [String: String] = [:]      // ZBW → BOSTON
    @Published private(set) var loading = false
    @Published var status: String?
    @Published private(set) var version = 0

    private(set) var navGrid = PointGrid<Navaid>()
    private(set) var fixGrid = PointGrid<Fix>()
    private(set) var airportGrid = PointGrid<NASRIndexEntry>()
    private var airportGridCount = -1
    private var navByID: [String: [Navaid]] = [:]
    private var fixByID: [String: [Fix]] = [:]

    static var dir: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Aero", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    var expires: Date? {
        guard let e = meta?.effective else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: e)?.addingTimeInterval(28 * 86_400 + 9 * 3600 + 60)
    }
    var isExpired: Bool { expires.map { Date() >= $0 } ?? false }
    var bytesOnPhone: Int {
        Self.files.reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: Self.dir.appendingPathComponent($1).path))?[.size] as? Int) ?? 0) }
    }

    /// Load from disk; download when missing or a new cycle is out.
    func loadIfNeeded() async {
        if navaids.isEmpty, let m = Self.readMeta() {
            meta = m
            await decode()
        }
        if meta == nil || isExpired { await download(); return }
        // Same cycle but republished (e.g. better source): a 300-byte check.
        guard NetGate.allows(.aero), let local = meta?.built,
              let (d, r) = try? await URLSession.shared.data(from: Self.base.appendingPathComponent("aero-meta.json")),
              (r as? HTTPURLResponse)?.statusCode == 200,
              let remote = try? JSONDecoder().decode(Meta.self, from: d), remote.built != local else { return }
        await download()
    }

    func download() async {
        guard !loading else { return }
        guard NetGate.allows(.aero) else { status = NetGate.message(.aero); return }
        loading = true
        defer { loading = false }
        status = "Downloading navaids, fixes and airspace…"
        do {
            var got: [String: Data] = [:]
            for f in Self.files {
                var req = URLRequest(url: Self.base.appendingPathComponent(f), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
                req.setValue("METARs-iOS", forHTTPHeaderField: "User-Agent")
                let (d, r) = try await URLSession.shared.data(for: req)
                guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                got[f] = d
            }
            for (f, d) in got { try d.write(to: Self.dir.appendingPathComponent(f), options: .atomic) }
            meta = Self.readMeta()
            await decode()
            status = nil
        } catch {
            status = "Aero data download failed: \(error.localizedDescription)"
        }
    }

    func delete() {
        for f in Self.files { try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(f)) }
        meta = nil; navaids = []; fixes = []; artcc = []; airspace = []; special = []
        navGrid = .init(); fixGrid = .init(); navByID = [:]; fixByID = [:]
        version += 1
    }

    private static func readMeta() -> Meta? {
        (try? Data(contentsOf: dir.appendingPathComponent("aero-meta.json"))).flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }
    }

    private struct Decoded: @unchecked Sendable {
        var nav: [Navaid] = []; var fix: [Fix] = []; var art: [ArtccBoundary] = []; var cls: [ClassAirspace] = []; var sua: [SpecialAirspace] = []
        var rc: [CenterFreq] = []; var names: [String: String] = [:]
        var appr: [String: [Approach]] = [:]; var awy: [String: [[AirwayPoint]]] = [:]; var oro: [String: Int] = [:]; var pref: [PreferredRoute] = []
        var msa: [String: [MSAInfo]] = [:]; var moca: [String: [String: Int]] = [:]
    }

    private func decode() async {
        let dir = Self.dir
        let d = await Task.detached(priority: .userInitiated) { () -> Decoded in
            func json(_ name: String) -> Any? {
                guard let z = try? Data(contentsOf: dir.appendingPathComponent(name)),
                      let raw = try? (z as NSData).decompressed(using: .zlib) as Data else { return nil }
                return try? JSONSerialization.jsonObject(with: raw)
            }
            func str(_ a: [Any], _ i: Int) -> String { i < a.count ? (a[i] as? String ?? "") : "" }
            func dbl(_ a: [Any], _ i: Int) -> Double? { i < a.count ? (a[i] as? NSNumber)?.doubleValue : nil }
            func coords(_ flat: [Any]) -> [CLLocationCoordinate2D] {
                var out: [CLLocationCoordinate2D] = []
                out.reserveCapacity(flat.count / 2)
                var k = 0
                while k + 1 < flat.count {
                    if let la = (flat[k] as? NSNumber)?.doubleValue, let lo = (flat[k + 1] as? NSNumber)?.doubleValue {
                        out.append(.init(latitude: la, longitude: lo))
                    }
                    k += 2
                }
                return out
            }
            func rect(_ cs: [CLLocationCoordinate2D]) -> MKMapRect {
                cs.reduce(MKMapRect.null) { $0.union(MKMapRect(origin: MKMapPoint($1), size: MKMapSize(width: 0.1, height: 0.1))) }
            }
            var r = Decoded()
            for case let a as [Any] in (json("navaids.zlib") as? [Any]) ?? [] {
                guard let la = dbl(a, 3), let lo = dbl(a, 4) else { continue }
                r.nav.append(Navaid(ident: str(a, 0), type: str(a, 1), name: str(a, 2), lat: la, lon: lo,
                                    freq: str(a, 5), chan: str(a, 6), elev: dbl(a, 7), magVar: dbl(a, 8).map { Int($0) },
                                    status: str(a, 9), artcc: str(a, 10), ndbClass: str(a, 11)))
            }
            for case let a as [Any] in (json("fixes.zlib") as? [Any]) ?? [] {
                guard let la = dbl(a, 1), let lo = dbl(a, 2) else { continue }
                r.fix.append(Fix(ident: str(a, 0), lat: la, lon: lo, flags: Int(dbl(a, 3) ?? 0), mra: dbl(a, 4).map { Int($0) }))
            }
            for case let o as [String: Any] in (json("artcc.zlib") as? [Any]) ?? [] {
                let cs = coords(o["pts"] as? [Any] ?? [])
                guard cs.count > 2 else { continue }
                r.art.append(ArtccBoundary(ident: o["id"] as? String ?? "", name: o["name"] as? String ?? "",
                                           altitude: o["alt"] as? String ?? "", type: o["type"] as? String ?? "",
                                           coords: cs, bbox: rect(cs)))
            }
            let classList = ((json("airspace.zlib") as? [Any]) ?? []) + ((json("classe5.zlib") as? [Any]) ?? [])
            for (i, any) in classList.enumerated() {
                guard let o = any as? [String: Any] else { continue }
                let rings = (o["rings"] as? [[Any]] ?? []).map(coords).filter { $0.count > 2 }
                guard !rings.isEmpty else { continue }
                r.cls.append(ClassAirspace(index: i, cls: o["c"] as? String ?? "", localType: o["t"] as? String ?? "",
                                           name: o["n"] as? String ?? "", ident: o["id"] as? String ?? "",
                                           lower: ClassAirspace.limit(o["lo"], o["loc"] as? String, o["lod"] as? String),
                                           upper: ClassAirspace.limit(o["hi"], o["hic"] as? String, o["hid"] as? String),
                                           hours: o["hrs"] as? String, rings: rings, bbox: rect(rings.flatMap { $0 })))
            }
            for (i, any) in ((json("sua.zlib") as? [Any]) ?? []).enumerated() {
                guard let o = any as? [String: Any] else { continue }
                let rings = (o["rings"] as? [[Any]] ?? []).map(coords).filter { $0.count > 2 }
                guard !rings.isEmpty else { continue }
                r.sua.append(SpecialAirspace(index: i, type: o["c"] as? String ?? "", name: o["n"] as? String ?? "",
                                             lower: ClassAirspace.limit(o["lo"], o["loc"] as? String, o["lod"] as? String),
                                             upper: ClassAirspace.limit(o["hi"], o["hic"] as? String, o["hid"] as? String),
                                             times: o["hrs"] as? String, agency: o["agency"] as? String,
                                             comm: o["comm"] as? String, remarks: o["rmk"] as? String,
                                             rings: rings, bbox: rect(rings.flatMap { $0 })))
            }
            var appr: [String: [Approach]] = [:], awy: [String: [[AirwayPoint]]] = [:], oro: [String: Int] = [:], pref: [PreferredRoute] = []
            func legs(_ a: Any?) -> [ApproachLeg] {
                ((a as? [Any]) ?? []).compactMap { any -> ApproachLeg? in
                    guard let l = any as? [Any], let la = dbl(l, 1), let lo = dbl(l, 2) else { return nil }
                    return ApproachLeg(fix: str(l, 0), lat: la, lon: lo, role: str(l, 3), altitude: dbl(l, 4).map { Int($0) })
                }
            }
            for (apt, list) in (json("approaches.zlib") as? [String: Any]) ?? [:] {
                appr[apt] = ((list as? [Any]) ?? []).compactMap { any -> Approach? in
                    guard let o = any as? [String: Any] else { return nil }
                    // JSON objects lose order; CIFP transitions are named, so sort by name for a stable list.
                    let trans = ((o["trans"] as? [String: Any]) ?? [:]).map { (name: $0.key, legs: legs($0.value)) }
                        .filter { !$0.legs.isEmpty }.sorted { $0.name < $1.name }
                    return Approach(id: o["id"] as? String ?? "", name: o["name"] as? String ?? "", transitions: trans, final: legs(o["final"]))
                }.sorted { $0.name < $1.name }
            }
            for (id, segs) in (json("airways.zlib") as? [String: Any]) ?? [:] {
                awy[id] = ((segs as? [Any]) ?? []).map { seg in
                    ((seg as? [Any]) ?? []).compactMap { any -> AirwayPoint? in
                        guard let p = any as? [Any], let la = dbl(p, 1), let lo = dbl(p, 2) else { return nil }
                        return AirwayPoint(fix: str(p, 0), lat: la, lon: lo, mea: dbl(p, 3).map { Int($0) })
                    }
                }
            }
            for (k, v) in (json("oroca.zlib") as? [String: Any]) ?? [:] { if let n = v as? NSNumber { oro[k] = n.intValue } }
            for case let a as [Any] in (json("prefroutes.zlib") as? [Any]) ?? [] {
                pref.append(PreferredRoute(orig: str(a, 0), route: str(a, 1), dest: str(a, 2), type: str(a, 3), area: str(a, 4),
                                           altitude: str(a, 5), aircraft: str(a, 6), direction: str(a, 7)))
            }
            r.appr = appr; r.awy = awy; r.oro = oro; r.pref = pref
            for (apt, list) in (json("msa.zlib") as? [String: Any]) ?? [:] {
                var seen = Set<MSAInfo>()
                for case let o as [String: Any] in (list as? [Any]) ?? [] {
                    guard let la = (o["lat"] as? NSNumber)?.doubleValue, let lo = (o["lon"] as? NSNumber)?.doubleValue else { continue }
                    let secs = ((o["sectors"] as? [[Any]]) ?? []).compactMap { s -> MSAInfo.Sector? in
                        guard s.count >= 4 else { return nil }
                        let n = s.compactMap { ($0 as? NSNumber)?.intValue }
                        return n.count == 4 ? MSAInfo.Sector(from: n[0], to: n[1], altitude: n[2], radius: n[3]) : nil
                    }
                    guard !secs.isEmpty else { continue }
                    seen.insert(MSAInfo(center: o["center"] as? String ?? "", lat: la, lon: lo, sectors: secs))
                }
                // Prefer a navaid/fix center over runway-centered (RNAV) MSAs, then the highest altitude.
                r.msa[apt] = seen.sorted { a, b in
                    let ar = a.center.hasPrefix("RW"), br = b.center.hasPrefix("RW")
                    if ar != br { return !ar }
                    return (a.sectors.map(\.altitude).max() ?? 0) > (b.sectors.map(\.altitude).max() ?? 0)
                }
            }
            for (awy, m) in (json("moca.zlib") as? [String: Any]) ?? [:] {
                var d: [String: Int] = [:]
                for (k, v) in (m as? [String: Any]) ?? [:] { if let n = v as? NSNumber { d[k] = n.intValue } }
                r.moca[awy] = d
            }
            if let o = json("centers.zlib") as? [String: Any] {
                r.names = o["names"] as? [String: String] ?? [:]
                for case let a as [Any] in (o["sites"] as? [Any]) ?? [] {
                    guard let la = dbl(a, 2), let lo = dbl(a, 3) else { continue }
                    r.rc.append(CenterFreq(artcc: str(a, 0), site: str(a, 1), lat: la, lon: lo, freq: str(a, 4), stratum: str(a, 5)))
                }
            }
            return r
        }.value
        navaids = d.nav; fixes = d.fix; artcc = d.art; airspace = d.cls; special = d.sua
        centerFreqs = d.rc; centerNames = d.names
        approaches = d.appr; airways = d.awy; oroca = d.oro; preferred = d.pref
        msa = d.msa; moca = d.moca
        var idx: [String: [(awy: String, seg: Int, pos: Int)]] = [:]
        for (id, segs) in d.awy {
            for (si, seg) in segs.enumerated() { for (pi, p) in seg.enumerated() { idx[p.fix, default: []].append((id, si, pi)) } }
        }
        airwayIndex = idx
        labelCache = [:]
        var ng = PointGrid<Navaid>(), fg = PointGrid<Fix>()
        var nb: [String: [Navaid]] = [:], fb: [String: [Fix]] = [:]
        for n in d.nav { ng.insert(n, lat: n.lat, lon: n.lon); nb[n.ident, default: []].append(n) }
        for f in d.fix { fg.insert(f, lat: f.lat, lon: f.lon); fb[f.ident, default: []].append(f) }
        navGrid = ng; fixGrid = fg; navByID = nb; fixByID = fb
        version += 1
    }

    /// Airports from the NASR index, gridded on first use.
    func airports(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) -> [NASRIndexEntry] {
        let idx = NASRStore.shared.index
        if airportGridCount != idx.count {
            var g = PointGrid<NASRIndexEntry>()
            for e in idx { if let la = e.lat, let lo = e.lon { g.insert(e, lat: la, lon: lo) } }
            airportGrid = g
            airportGridCount = idx.count
        }
        return airportGrid.query(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
    }

    // MARK: lookups

    private func nearest<T>(_ items: [T], to ref: CLLocationCoordinate2D?, _ c: (T) -> CLLocationCoordinate2D) -> T? {
        guard let ref else { return items.first }
        let r = CLLocation(latitude: ref.latitude, longitude: ref.longitude)
        return items.min { r.distance(from: CLLocation(latitude: c($0).latitude, longitude: c($0).longitude))
                         < r.distance(from: CLLocation(latitude: c($1).latitude, longitude: c($1).longitude)) }
    }

    func navaid(_ id: String, near: CLLocationCoordinate2D? = nil) -> Navaid? { nearest(navByID[id.uppercased()] ?? [], to: near) { $0.coordinate } }
    func fix(_ id: String, near: CLLocationCoordinate2D? = nil) -> Fix? { nearest(fixByID[id.uppercased()] ?? [], to: near) { $0.coordinate } }

    /// Airport, then user waypoint, then navaid, then fix (nearest to `near` when an ident repeats).
    /// `enroute`: a 3-letter token that is both an airport and a navaid means the navaid (ForeFlight-style),
    /// unless it is written with the K prefix.
    func resolveAny(_ token: String, near: CLLocationCoordinate2D? = nil, enroute: Bool = false) -> NASRIndexEntry? {
        let q = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !q.isEmpty else { return nil }
        if q == "GPS", let c = LocationTracker.shared.location?.coordinate { return .gps(c) }
        if enroute, q.count == 3, let n = navaid(q, near: near) { return .navaid(n) }
        if let a = NASRStore.shared.resolve(q) { return a }
        if let w = UserWaypointStore.shared.waypoints.first(where: { $0.name.uppercased() == q }) { return .user(w) }
        if let n = navaid(q, near: near) { return .navaid(n) }
        if let f = fix(q, near: near) { return .fix(f) }
        return nil
    }

    /// A whole typed route ("5B2 CAM KBED", "K5B2 CAM BED"): ends prefer airports, middle prefers
    /// navaids/fixes; each point is resolved near the previous one so repeated idents pick the right one.
    func resolveRoute(_ tokens: [String], near: CLLocationCoordinate2D? = nil) -> [NASRIndexEntry] {
        var out: [NASRIndexEntry] = []
        for (i, t) in tokens.enumerated() {
            let middle = i > 0 && i < tokens.count - 1
            if let e = resolveAny(t, near: out.last?.coordinate ?? near, enroute: middle) { out.append(e) }
        }
        return out
    }

    /// Search across airports, navaids, fixes and user waypoints (for the route editor).
    func search(_ raw: String, near: CLLocationCoordinate2D?) -> [NASRIndexEntry] {
        let q = raw.trimmingCharacters(in: .whitespaces).uppercased()
        guard q.count >= 2 else { return [] }
        var out: [NASRIndexEntry] = []
        out += UserWaypointStore.shared.waypoints.filter { $0.name.uppercased().hasPrefix(q) }.map(NASRIndexEntry.user)
        out += Array(NASRStore.shared.search(q).prefix(15))
        out += navByID.filter { $0.key.hasPrefix(q) }.sorted { $0.key < $1.key }.prefix(10).compactMap { nearest($0.value, to: near) { $0.coordinate } }.map(NASRIndexEntry.navaid)
        if q.count >= 3 {
            out += fixByID.filter { $0.key.hasPrefix(q) }.sorted { $0.key < $1.key }.prefix(10).compactMap { nearest($0.value, to: near) { $0.coordinate } }.map(NASRIndexEntry.fix)
        }
        return out
    }

    /// Nearest navaid's magnetic variation (west positive), for °M readouts.
    func magVar(near c: CLLocationCoordinate2D) -> Int? {
        let list = navGrid.query(minLat: c.latitude - 2, maxLat: c.latitude + 2, minLon: c.longitude - 2, maxLon: c.longitude + 2)
            .filter { $0.magVar != nil }
        return nearest(list, to: c) { $0.coordinate }?.magVar
    }

    // MARK: airspace label placement

    private var labelCache: [String: [CLLocationCoordinate2D]] = [:]

    func labelPoints(_ a: ClassAirspace) -> [CLLocationCoordinate2D] { labelPoints(key: "c\(a.index)", rings: a.rings) }
    func labelPoints(_ a: SpecialAirspace) -> [CLLocationCoordinate2D] { labelPoints(key: "s\(a.index)", rings: a.rings) }

    /// One label spot per outer ring (rings not inside another ring of the same area), each a point
    /// well inside the area: best of a 20×20 grid by distance to the nearest edge, holes excluded.
    func labelPoints(key: String, rings: [[CLLocationCoordinate2D]]) -> [CLLocationCoordinate2D] {
        if let c = labelCache[key] { return c }
        var out: [CLLocationCoordinate2D] = []
        for (ri, ring) in rings.enumerated() where ring.count > 2 {
            let isHole = rings.enumerated().contains { $0.offset != ri && Self.inside(ring[0], $0.element) }
            if isHole { continue }
            if let p = Self.pole(ring, rings: rings, avoid: symbols(near: ring)) { out.append(p) }
        }
        labelCache[key] = out
        return out
    }

    /// Airports, navaids and charted fixes inside a ring's box: label spots keep clear of them.
    private func symbols(near ring: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        let minLat = ring.map(\.latitude).min()!, maxLat = ring.map(\.latitude).max()!
        let minLon = ring.map(\.longitude).min()!, maxLon = ring.map(\.longitude).max()!
        var out = airports(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
            .filter { $0.use == "PU" }.compactMap(\.coordinate)
        out += navGrid.query(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon).map(\.coordinate)
        out += fixGrid.query(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
            .filter { $0.flags & (1 | 8 | 16) != 0 }.map(\.coordinate)
        return out.filter { $0.latitude >= minLat && $0.latitude <= maxLat && $0.longitude >= minLon && $0.longitude <= maxLon }
    }

    /// Best spot inside the area: as far as possible from both the edges and nearby symbols, so a
    /// surface-area label sits beside the airport instead of on top of it.
    private static func pole(_ ring: [CLLocationCoordinate2D], rings: [[CLLocationCoordinate2D]],
                             avoid: [CLLocationCoordinate2D] = []) -> CLLocationCoordinate2D? {
        let minLat = ring.map(\.latitude).min()!, maxLat = ring.map(\.latitude).max()!
        let minLon = ring.map(\.longitude).min()!, maxLon = ring.map(\.longitude).max()!
        let k = cos((minLat + maxLat) / 2 * .pi / 180)
        let all = rings.filter { r in r.count > 2 }
        func edgeDist(_ p: CLLocationCoordinate2D) -> Double {
            var best = Double.infinity
            for r in all {
                var j = r.count - 1
                for i in 0..<r.count {
                    let ax = r[j].longitude * k, ay = r[j].latitude, bx = r[i].longitude * k, by = r[i].latitude
                    let px = p.longitude * k, py = p.latitude
                    let dx = bx - ax, dy = by - ay
                    let l2 = dx * dx + dy * dy
                    let t = l2 > 0 ? max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / l2)) : 0
                    best = min(best, hypot(px - (ax + t * dx), py - (ay + t * dy)))
                    j = i
                }
            }
            return best
        }
        var best: (CLLocationCoordinate2D, Double)?
        let n = 20
        for i in 1..<n {
            for j in 1..<n {
                let p = CLLocationCoordinate2D(latitude: minLat + (maxLat - minLat) * Double(i) / Double(n),
                                               longitude: minLon + (maxLon - minLon) * Double(j) / Double(n))
                guard inside(p, ring), inside(p, rings: rings) else { continue }
                let edge = edgeDist(p)
                // Symbols count a bit more than edges: the label is ~3 symbol-widths across.
                let sym = avoid.reduce(Double.infinity) { m, s in
                    min(m, hypot((s.longitude - p.longitude) * k, s.latitude - p.latitude) * 0.75)
                }
                let d = min(edge, sym)
                if d > (best?.1 ?? -1) { best = (p, d) }
            }
        }
        if best == nil {
            // Thin sliver: try midpoints between vertices on opposite sides.
            let m = ring.count
            for i in stride(from: 0, to: m, by: max(1, m / 24)) {
                let a = ring[i], b = ring[(i + m / 2) % m]
                let p = CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)
                if inside(p, rings: rings) { return p }
            }
        }
        return best?.0
    }

    // MARK: center frequencies

    /// "FAA, BOSTON ARTCC" / "BOSTON" / "ZBW" → ZBW.
    func artccID(forAgency agency: String?) -> String? {
        guard let a = agency?.uppercased(), a.contains("ARTCC") || a.contains("CENTER") || centerNames[a] != nil else { return nil }
        if centerNames[a] != nil { return a }
        var name = a.replacingOccurrences(of: "FAA,", with: "").replacingOccurrences(of: "ARTCC", with: "")
            .replacingOccurrences(of: "CENTER", with: "").trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("FAA ") { name = String(name.dropFirst(4)) }          // "FAA JACKSONVILLE ARTCC"
        return centerNames.first { $0.value.uppercased() == name }?.key
            ?? centerNames.first { $0.value.uppercased().hasPrefix(name) || name.hasPrefix($0.value.uppercased()) }?.key
    }

    /// Nearest radio sites of a center with their frequencies for the stratum (low below FL180, high above).
    func centerContacts(_ id: String, near c: CLLocationCoordinate2D, high: Bool = false, limit: Int = 3) -> [CenterContact] {
        let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
        let fits = { (f: CenterFreq) in f.stratum.contains(high ? "HIGH" : "LOW") || f.stratum.isEmpty }
        var bySite: [String: [CenterFreq]] = [:]
        for f in centerFreqs where f.artcc == id && fits(f) { bySite[f.site, default: []].append(f) }
        let name = (centerNames[id] ?? id).capitalized + " Center"
        return bySite.map { site, fs -> CenterContact in
            let nm = here.distance(from: CLLocation(latitude: fs[0].lat, longitude: fs[0].lon)) / 1852
            return CenterContact(center: name, site: site.capitalized, freqs: fs.map(\.freq).joined(separator: ", "), nm: nm)
        }
        .sorted { $0.nm < $1.nm }
        .prefix(limit).map { $0 }
    }

    // MARK: airspace at a point

    func airspaces(at c: CLLocationCoordinate2D) -> [ClassAirspace] {
        let p = MKMapPoint(c)
        return airspace.filter { $0.bbox.contains(p) && Self.inside(c, rings: $0.rings) }
            .sorted { ($0.cls, $0.lower) < ($1.cls, $1.lower) }
    }

    func specials(at c: CLLocationCoordinate2D) -> [SpecialAirspace] {
        let p = MKMapPoint(c)
        return special.filter { $0.bbox.contains(p) && Self.inside(c, rings: $0.rings) }

    }

    /// Even-odd rule across all rings (outer rings and holes, e.g. a Class B shelf around its core).
    nonisolated static func inside(_ c: CLLocationCoordinate2D, rings: [[CLLocationCoordinate2D]]) -> Bool {
        rings.reduce(false) { $0 != inside(c, $1) }
    }

    func centers(at c: CLLocationCoordinate2D) -> [ArtccBoundary] {
        let p = MKMapPoint(c)
        return artcc.filter { $0.bbox.contains(p) && Self.inside(c, $0.coords) }
    }

    nonisolated static func inside(_ c: CLLocationCoordinate2D, _ ring: [CLLocationCoordinate2D]) -> Bool {
        var result = false
        var j = ring.count - 1
        for i in 0..<ring.count {
            let a = ring[i], b = ring[j]
            if (a.latitude > c.latitude) != (b.latitude > c.latitude),
               c.longitude < (b.longitude - a.longitude) * (c.latitude - a.latitude) / (b.latitude - a.latitude) + a.longitude {
                result.toggle()
            }
            j = i
        }
        return result
    }
}

// MARK: - User waypoints

@MainActor
final class UserWaypointStore: ObservableObject {
    static let shared = UserWaypointStore()
    @Published var waypoints: [UserWaypoint] = [] {
        didSet { if let d = try? JSONEncoder().encode(waypoints) { UserDefaults.standard.set(d, forKey: "userWaypoints") } }
    }
    init() {
        if let d = UserDefaults.standard.data(forKey: "userWaypoints"),
           let w = try? JSONDecoder().decode([UserWaypoint].self, from: d) { waypoints = w }
    }
    func nextName() -> String {
        var n = 1
        while waypoints.contains(where: { $0.name == String(format: "WP%02d", n) }) { n += 1 }
        return String(format: "WP%02d", n)
    }
    @discardableResult
    func add(_ c: CLLocationCoordinate2D, name: String? = nil) -> UserWaypoint {
        let raw = (name ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        let w = UserWaypoint(name: raw.isEmpty ? nextName() : String(raw.prefix(10)), lat: c.latitude, lon: c.longitude)
        waypoints.append(w)
        return w
    }
    func remove(_ w: UserWaypoint) { waypoints.removeAll { $0.id == w.id } }
}

// MARK: - Route editing helpers

extension AppState {
    /// Insert where it adds the least distance (or append / start a route).
    func addToRoute(_ e: NASRIndexEntry) {
        guard e.lat != nil else { return }
        if route.isEmpty {
            if let c = LocationTracker.shared.location?.coordinate { route = [.gps(c), e] } else { route = [e] }
            return
        }
        if route.count == 1 { route.append(e); return }
        var best = route.count - 1, bestCost = Double.infinity
        for i in 0..<(route.count - 1) {
            let cost = (RouteMath.distanceNM(route[i], e) ?? 0) + (RouteMath.distanceNM(e, route[i + 1]) ?? 0)
                - (RouteMath.distanceNM(route[i], route[i + 1]) ?? 0)
            if cost < bestCost { bestCost = cost; best = i }
        }
        route.insert(e, at: best + 1)
    }

    /// Direct-To from present position (or from the map's reference point when there's no GPS fix).
    func directTo(_ e: NASRIndexEntry, from origin: CLLocationCoordinate2D?) {
        if let c = LocationTracker.shared.location?.coordinate ?? origin { route = [.gps(c), e] } else { route = [e] }
        showRouteOnMap()
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
