import Foundation

// MARK: - Model (FAA NASR 28-day subscription, repackaged by tools/nasr_build.py)

struct NASRMeta: Codable { let effective: String; let count: Int?; var indexVersion: Int? = nil }

struct NASRIndexEntry: Codable, Identifiable, Hashable {
    let id, icao, name, city, state: String
    let lat, lon: Double?
    let site, use, tower: String
    /// True headings (0–179) of up to 4 runways, longest first, for the map symbol.
    var runwayHeadings: [Int]? = nil
    var runwayHeading: Int? { runwayHeadings?.first }
    /// Longest runway and longest hard-surfaced runway, feet (index v4; 0 if unknown).
    var longestRunway = 0
    var longestHardRunway = 0

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        id = try c.decode(String.self)
        icao = try c.decode(String.self)
        name = try c.decode(String.self)
        city = try c.decode(String.self)
        state = try c.decode(String.self)
        lat = try c.decodeIfPresent(Double.self)
        lon = try c.decodeIfPresent(Double.self)
        site = try c.decode(String.self)
        use = try c.decode(String.self)
        tower = try c.decode(String.self)
        if !c.isAtEnd {
            if let list = try? c.decodeIfPresent([Int].self) { runwayHeadings = list }
            else if let one = try? c.decodeIfPresent(Int.self) { runwayHeadings = [one] }   // index v2
        }
        if !c.isAtEnd { longestRunway = (try? c.decode(Int.self)) ?? 0 }
        if !c.isAtEnd { longestHardRunway = (try? c.decode(Int.self)) ?? 0 }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(id); try c.encode(icao); try c.encode(name); try c.encode(city); try c.encode(state)
        try c.encode(lat); try c.encode(lon); try c.encode(site); try c.encode(use); try c.encode(tower)
        try c.encode(runwayHeadings)
        try c.encode(longestRunway)
        try c.encode(longestHardRunway)
    }
}

struct NASRObstacle: Codable, Hashable {
    let type: String?; let hgt: Double?; let dist: Double?; let offset: Double?
    let side: String?; let slope: Double?; let marked: String?
}

struct NASRRunwayEnd: Codable, Hashable, Identifiable {
    let id: String
    let trueHdg, elev, tdze: Double?
    let ils: String?
    let rightTraffic: Bool?
    let marking, vgsi: String?
    let gpa, tch: Double?
    let als: String?
    let reil, cl, tdz: Bool?
    let rvr: String?
    let dthr, tora, toda, asda, lda: Double?
    let obst: NASRObstacle?
    let lahso, arrest: String?
}

struct NASRRunway: Codable, Hashable, Identifiable {
    let id: String
    let len, wid: Double?
    let surf, cond, treat, lights, pcn: String?
    let wt: [String: Double]?
    let ends: [NASRRunwayEnd]?
}

struct NASRFreq: Codable, Hashable {
    let use, freq, fac, facName, type, call, sector, hours, rmk: String?
}

struct NASRATIS: Codable, Hashable { let desc, hours, phone: String? }

struct NASRATC: Codable, Hashable {
    let towerCall, towerHours, operatorCode, approach, departure, controlHours: String?
    let services: [String]?
    let atis: [NASRATIS]?
    let remarks: [String]?

    enum CodingKeys: String, CodingKey {
        case towerCall, towerHours, approach, departure, controlHours, services, atis, remarks
        case operatorCode = "operator"
    }
}

struct NASRWx: Codable, Hashable { let id, type, phone, phone2, rmk: String? }
struct NASRContact: Codable, Hashable { let title, name, phone, addr: String? }
struct NASRRemark: Codable, Hashable { let ref, tab, el, text: String? }

struct NASRAirport: Codable, Hashable {
    let id: String
    let icao, name, city, state, county, site, use, own, status: String?
    let lat, lon: Double?
    let latDMS, lonDMS: String?
    let elev, tpa: Double?
    let magVar, sectional, fromCity, artcc, fss, fssPhone, notam, fuel: String?
    let airframe, powerplant, oxygen, lighting, beacon, beaconColor, tower: String?
    let landingFee, segCircle, windIndicator, far139, customs, activated, lastInspection: String?
    let services, storage: String?
    let attendance: [String]?
    let contacts: [NASRContact]?
    let runways: [NASRRunway]?
    let freqs: [NASRFreq]?
    let atc: NASRATC?
    let wx: [NASRWx]?
    let remarks: [NASRRemark]?
}

// MARK: - Store

@MainActor
final class NASRStore: ObservableObject {
    static let shared = NASRStore()
    static let base = URL(string: "https://github.com/fzshwmdf4z-crypto/METARs/releases/download/nasr-latest/")!

    @Published var index: [NASRIndexEntry] = []
    @Published var effective: String?
    @Published var status: String?
    @Published var loading = false
    private var stateCache: [String: [String: NASRAirport]] = [:]

    func loadIndex(force: Bool = false) async {
        loading = true
        defer { loading = false }

        let cachedMeta = Self.readJSON(NASRMeta.self, "nasr-meta.json")
        let cachedIndex = Self.readJSON([NASRIndexEntry].self, "nasr-index.json")
        let remote = try? await Self.fetchJSON(NASRMeta.self, "meta.json")

        if !force, let c = cachedMeta, let idx = cachedIndex,
           remote == nil || (remote?.effective == c.effective && (remote?.indexVersion ?? 1) == (c.indexVersion ?? 1)) {
            apply(idx, c)
            return
        }
        guard let remote else {
            if let c = cachedMeta, let idx = cachedIndex { apply(idx, c) }
            else { status = "Couldn't reach the airport database. Check your connection." }
            return
        }
        do {
            status = "Downloading FAA airport database…"
            let raw = try Self.inflate(try await Self.fetch("index.zlib"))
            let idx = try JSONDecoder().decode([NASRIndexEntry].self, from: raw)
            Self.clearStateFiles()
            stateCache = [:]
            Self.write(raw, "nasr-index.json")
            Self.write(try JSONEncoder().encode(remote), "nasr-meta.json")
            apply(idx, remote)
        } catch let err {
            status = "Airport database error: \(err.localizedDescription)"
        }
    }

    private func apply(_ idx: [NASRIndexEntry], _ meta: NASRMeta) {
        index = idx
        effective = meta.effective
        status = nil
    }

    func airport(_ id: String, state: String) async throws -> NASRAirport? {
        if let s = stateCache[state] { return s[id] }
        let file = "nasr-state-\(state)-\(effective ?? "x").json"
        let raw: Data
        if let cached = Self.read(file) {
            raw = cached
        } else {
            raw = try Self.inflate(try await Self.fetch("state-\(state).zlib"))
            Self.write(raw, file)
        }
        let dict = try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode([String: NASRAirport].self, from: raw)
        }.value
        stateCache[state] = dict
        return dict[id]
    }

    /// Save one state's detail file to disk without decoding it. Returns true if it was downloaded.
    func cacheStateFile(_ state: String) async throws -> Bool {
        let file = "nasr-state-\(state)-\(effective ?? "x").json"
        if Self.read(file) != nil { return false }
        Self.write(try Self.inflate(try await Self.fetch("state-\(state).zlib")), file)
        return true
    }

    func search(_ raw: String) -> [NASRIndexEntry] {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !q.isEmpty else { return [] }
        let stripped = (q.count == 4 && q.hasPrefix("K")) ? String(q.dropFirst()) : nil
        var exact: [NASRIndexEntry] = [], prefix: [NASRIndexEntry] = [], other: [NASRIndexEntry] = []
        for a in index {
            if a.id == q || a.icao == q || a.id == stripped {
                exact.append(a)
            } else if a.id.hasPrefix(q) || (!a.icao.isEmpty && a.icao.hasPrefix(q)) {
                prefix.append(a)
            } else if a.name.contains(q) || a.city.contains(q) {
                other.append(a)
            }
        }
        let rank: (NASRIndexEntry, NASRIndexEntry) -> Bool = { ($0.use == "PU" ? 0 : 1, $0.id) < ($1.use == "PU" ? 0 : 1, $1.id) }
        return Array((exact.sorted(by: rank) + prefix.sorted(by: rank) + other.sorted(by: rank)).prefix(150))
    }

    /// End of the 28-day cycle for the loaded data (0901Z on the next effective date).
    var expires: Date? {
        guard let effective else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: effective)?.addingTimeInterval(28 * 86_400 + 9 * 3600 + 60)
    }

    /// Cached files on the phone: (count, bytes, states with detail cached)
    func cacheInfo() -> (files: Int, bytes: Int, states: [String]) {
        let fm = FileManager.default
        var count = 0, bytes = 0
        var states: [String] = []
        for f in (try? fm.contentsOfDirectory(atPath: Self.dir.path)) ?? [] where f.hasPrefix("nasr-") {
            count += 1
            bytes += ((try? fm.attributesOfItem(atPath: Self.dir.appendingPathComponent(f).path))?[.size] as? Int) ?? 0
            if f.hasPrefix("nasr-state-") { states.append(String(f.dropFirst(11).prefix(2))) }
        }
        return (count, bytes, states.sorted())
    }

    func clearCache() {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(atPath: Self.dir.path)) ?? [] where f.hasPrefix("nasr-") {
            try? fm.removeItem(at: Self.dir.appendingPathComponent(f))
        }
        stateCache = [:]
        index = []
        effective = nil
    }

    // MARK: helpers

    private static func fetch(_ name: String) async throws -> Data {
        try NetGate.check(.nasr)
        try NetGate.requireOnline()      // fail at once offline instead of waiting out the 120 s timeout
        var req = URLRequest(url: base.appendingPathComponent(name))
        req.timeoutInterval = 120
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "NASR", code: (resp as? HTTPURLResponse)?.statusCode ?? 0,
                          userInfo: [NSLocalizedDescriptionKey: "Download of \(name) failed."])
        }
        return data
    }

    private static func fetchJSON<T: Decodable>(_ type: T.Type, _ name: String) async throws -> T {
        try JSONDecoder().decode(type, from: try await fetch(name))
    }

    private static func inflate(_ data: Data) throws -> Data {
        try (data as NSData).decompressed(using: .zlib) as Data
    }

    private static var dir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }
    private static func read(_ name: String) -> Data? { try? Data(contentsOf: dir.appendingPathComponent(name)) }
    private static func write(_ data: Data, _ name: String) { try? data.write(to: dir.appendingPathComponent(name), options: .atomic) }
    private static func readJSON<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        read(name).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
    private static func clearStateFiles() {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("nasr-state-") {
            try? fm.removeItem(at: dir.appendingPathComponent(f))
        }
    }
}

// MARK: - Friendly decoding of NASR codes

enum NASRText {
    static func surface(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "" }
        let map = ["ASPH": "asphalt", "CONC": "concrete", "TURF": "turf", "GRVL": "gravel", "DIRT": "dirt",
                   "WATER": "water", "SNOW": "snow", "ICE": "ice", "MATS": "mats", "TREATED": "treated",
                   "PEM": "partially concrete/asphalt", "ROOF-TOP": "rooftop", "SAND": "sand", "WOOD": "wood"]
        return s.split(separator: "-").map { map[String($0)] ?? String($0).lowercased() }.joined(separator: "/")
    }

    static func lights(_ s: String?) -> String? {
        switch s {
        case "HIGH": return "high-intensity edge lights"
        case "MED": return "medium-intensity edge lights"
        case "LOW": return "low-intensity edge lights"
        case "NSTD": return "non-standard lights"
        case "PERI": return "perimeter lights"
        case "STRB": return "strobe lights"
        case "FLD": return "flood lights"
        case "NONE", nil, "": return nil
        default: return s?.lowercased()
        }
    }

    static func vgsi(_ s: String?, gpa: Double?, tch: Double?) -> String? {
        guard let s, !s.isEmpty, s != "N" else { return nil }
        var kind = s
        if let first = s.first {
            switch first {
            case "P": kind = "PAPI"
            case "V": kind = "VASI"
            case "S": kind = "SAVASI"
            case "T": kind = "tri-color VASI"
            default: break
            }
        }
        var detail = ""
        let digits = s.filter(\.isNumber)
        if !digits.isEmpty { detail += "\(digits)-light" }
        if s.hasSuffix("L") { detail += detail.isEmpty ? "left" : ", left" }
        if s.hasSuffix("R") { detail += detail.isEmpty ? "right" : ", right" }
        var out = detail.isEmpty ? kind : "\(kind) (\(detail))"
        if let gpa { out += String(format: " %.2f°", gpa) }
        if let tch { out += " TCH \(Int(tch)) ft" }
        return out
    }

    static func use(_ s: String?) -> String {
        switch s { case "PU": return "Public use"; case "PR": return "Private use"; default: return s ?? "" }
    }

    static func ownership(_ s: String?) -> String {
        switch s {
        case "PU": return "Publicly owned"; case "PR": return "Privately owned"
        case "MA": return "Air Force"; case "MN": return "Navy"; case "MR": return "Army"
        case "CG": return "Coast Guard"
        default: return s ?? ""
        }
    }

    static func siteType(_ s: String?) -> String {
        switch s {
        case "A": return "Airport"; case "H": return "Heliport"; case "S": return "Seaplane base"
        case "G": return "Gliderport"; case "U": return "Ultralight"; case "B": return "Balloonport"
        default: return s ?? ""
        }
    }

    static func beacon(_ s: String?) -> String? {
        switch s {
        case "WG": return "white-green (land airport)"
        case "WY": return "white-yellow (seaplane base)"
        case "WGY": return "white-green-yellow (heliport)"
        case "SWG": return "split white-green (military)"
        case "W": return "white (unlighted land airport)"
        case "Y": return "yellow (unlighted seaplane base)"
        case "G": return "green (lighted land airport)"
        case nil, "", "N": return nil
        default: return s
        }
    }

    static func services(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        let map = ["AFRT": "air freight", "AGRI": "crop dusting", "AMB": "air ambulance", "AVNCS": "avionics",
                   "BCHGR": "beaching gear", "CARGO": "cargo", "CHTR": "charter", "GLD": "glider service",
                   "INSTR": "flight instruction", "PAJA": "parachute jumping", "RNTL": "aircraft rental",
                   "SALES": "aircraft sales", "SURV": "survey", "TOW": "glider towing"]
        return s.split(separator: ",").map { map[String($0)] ?? String($0).lowercased() }.joined(separator: ", ")
    }

    /// "APCH/P DEP/P" -> "Approach / Departure"; "LCL/P" -> "Tower"
    static func freqUse(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "Frequency" }
        let map = ["LCL": "Tower", "GND": "Ground", "CD": "Clearance", "APCH": "Approach", "DEP": "Departure",
                   "D-ATIS": "ATIS", "ATIS": "ATIS", "EMERG": "Emergency", "CTAF": "CTAF", "UNICOM": "UNICOM"]
        let parts = s.split(separator: " ").map { tok -> String in
            let pieces = tok.split(separator: "/")
            guard let head = pieces.first.map(String.init) else { return String(tok) }
            var label = map[head] ?? String(tok).capitalized
            if pieces.count > 1 && pieces[1] == "S" { label += " (secondary)" }
            return label
        }
        return parts.joined(separator: " / ")
    }

    static func freqRank(_ f: NASRFreq) -> Int {
        let u = f.use ?? ""
        if f.type == "ASOS_AWOS" { return 6 }
        if u.contains("ATIS") { return 0 }
        if u.hasPrefix("CTAF") { return 1 }
        if u.hasPrefix("UNICOM") { return 2 }
        if u.hasPrefix("LCL") { return 3 }
        if u.hasPrefix("GND") { return 4 }
        if u.hasPrefix("CD") { return 5 }
        if u.hasPrefix("APCH") || u.hasPrefix("DEP") { return 7 }
        if u.hasPrefix("EMERG") { return 9 }
        return 8
    }

    static func remarkLabel(_ r: NASRRemark) -> String {
        let ref = r.ref ?? ""
        let base: String
        switch ref {
        case "GENERAL_REMARK": base = "General"
        case "LGT_SKED": base = "Lighting"
        case "BCN_LGT_SKED": base = "Beacon"
        case "FUEL_TYPES": base = "Fuel"
        case "TWR_TYPE_CODE": base = "Tower"
        default: base = ref.replacingOccurrences(of: "_", with: " ").capitalized
        }
        if let el = r.el, !el.isEmpty {
            if r.tab == "RUNWAY" || r.tab == "RUNWAY_END" { return "Rwy \(el) · \(base)" }
            return "\(el.capitalized) · \(base)"
        }
        return base
    }

    static func telURL(_ phone: String?) -> URL? {
        guard let phone, !phone.isEmpty else { return nil }
        if phone.uppercased().contains("WX-BRIEF") { return URL(string: "tel:18009927433") }
        let digits = phone.filter(\.isNumber)
        return digits.count >= 10 ? URL(string: "tel:\(digits)") : nil
    }
}
