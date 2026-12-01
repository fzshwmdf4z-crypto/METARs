import SwiftUI
import CoreLocation
import MapKit

// MARK: - Designated mountainous areas (14 CFR 95.13 Eastern, 95.15 Western)

enum MountainousAreas {
    private static func p(_ d: Double, _ m: Double, _ ld: Double, _ lm: Double) -> CLLocationCoordinate2D {
        .init(latitude: d + m / 60, longitude: -(ld + lm / 60))
    }

    /// § 95.13(a). "Along the Canadian border" from 47°10'N 67°55'W to 45°00'N 74°15'W is approximated
    /// with border points (the St. John / St. Croix rivers and the 45th parallel).
    static let eastern: [CLLocationCoordinate2D] = [
        p(47, 10, 67, 55), p(47, 4, 68, 25), p(47, 22, 68, 54), p(47, 18, 69, 3), p(46, 25, 70, 0), p(45, 47, 70, 25),
        p(45, 18, 70, 50), p(45, 0, 71, 30), p(45, 0, 73, 20), p(45, 0, 74, 15),
        p(44, 20, 75, 30), p(43, 5, 75, 30), p(42, 57, 77, 30), p(42, 52, 78, 42), p(42, 26, 79, 13), p(42, 5, 80, 0),
        p(40, 50, 80, 0), p(40, 26, 79, 54), p(38, 25, 81, 46), p(36, 0, 86, 0), p(33, 37, 86, 45), p(32, 30, 86, 25),
        p(33, 22, 85, 0), p(36, 35, 79, 20), p(40, 11, 76, 24), p(41, 24, 74, 30), p(41, 43, 72, 40), p(42, 13, 72, 44),
        p(43, 12, 71, 30), p(43, 45, 70, 30), p(45, 0, 69, 30)
    ]
    /// § 95.13(b): the Champlain / Hudson / Mohawk valley exception.
    static let easternException: [CLLocationCoordinate2D] = [
        p(45, 0, 73, 26), p(44, 32, 73, 4), p(42, 51, 73, 41), p(41, 38, 73, 46), p(41, 16, 73, 50), p(41, 17, 74, 0),
        p(41, 25, 73, 58), p(41, 26, 74, 1), p(41, 37, 73, 58), p(42, 41, 73, 55), p(43, 2, 76, 15), p(43, 17, 75, 21),
        p(42, 59, 74, 43), p(42, 52, 73, 53), p(44, 30, 73, 18), p(45, 0, 73, 39)
    ]
    /// § 95.15: everything west of the listed line (closed along the borders and offshore).
    static let western: [CLLocationCoordinate2D] = [
        p(49, 0, 130, 0), p(49, 0, 108, 0), p(46, 45, 104, 0), p(44, 6, 103, 15), p(43, 0, 103, 15), p(41, 52, 103, 39),
        p(35, 11, 103, 39), p(33, 17, 104, 27), p(32, 17, 104, 14), p(29, 48, 102, 0), p(29, 0, 103, 0), p(31, 20, 106, 30),
        p(31, 20, 108, 12), p(31, 20, 111, 4), p(32, 30, 114, 49), p(32, 32, 117, 7), p(32, 0, 130, 0)
    ]
    static let westernExceptions: [[CLLocationCoordinate2D]] = [
        [p(35, 25, 119, 9), p(35, 29, 118, 58), p(36, 49, 119, 37), p(38, 30, 121, 24), p(39, 30, 121, 32), p(40, 8, 122, 8),
         p(40, 6, 122, 20), p(39, 5, 122, 12), p(38, 1, 121, 51), p(37, 37, 121, 12), p(37, 0, 120, 58), p(36, 14, 120, 11)],
        [p(49, 0, 122, 21), p(48, 34, 122, 21), p(48, 8, 122, 0), p(47, 12, 122, 0), p(46, 59, 122, 13), p(46, 52, 122, 16),
         p(46, 50, 122, 40), p(46, 35, 122, 48), p(46, 35, 123, 17), p(47, 15, 123, 17), p(47, 41, 122, 54), p(48, 3, 122, 48),
         p(48, 17, 123, 15), p(48, 30, 123, 15), p(49, 0, 123, 3)]
    ]

    static func contains(_ c: CLLocationCoordinate2D) -> Bool {
        if AeroStore.inside(c, eastern) && !AeroStore.inside(c, easternException) { return true }
        if AeroStore.inside(c, western) && !westernExceptions.contains(where: { AeroStore.inside(c, $0) }) { return true }
        return false
    }
}

// MARK: - Route helpers on the aero data

extension AeroStore {
    /// CIFP approaches for an airport (KBED, or 5B2 for fields without a K identifier).
    func approaches(for e: NASRIndexEntry) -> [Approach] {
        approaches[e.icao] ?? approaches[e.id] ?? approaches["K" + e.id] ?? []
    }

    /// Off-route obstruction clearance altitude (FAA, CIFP grid) for the 1° cell containing a point, in feet.
    func orocaFeet(at c: CLLocationCoordinate2D) -> Int? {
        let la = Int(floor(c.latitude)), lo = Int(floor(c.longitude))
        let key = "\(la >= 0 ? "N" : "S")\(String(format: "%02d", abs(la)))\(lo >= 0 ? "E" : "W")\(String(format: "%03d", abs(lo)))"
        return oroca[key].map { $0 * 100 }
    }

    /// If a and b are on the same airway segment, the airway and its MEA (highest along the part flown).
    func airwayMEA(_ a: NASRIndexEntry, _ b: NASRIndexEntry) -> (airway: String, mea: Int?)? {
        guard let ca = a.coordinate, let cb = b.coordinate else { return nil }
        func near(_ p: AirwayPoint, _ c: CLLocationCoordinate2D) -> Bool { abs(p.lat - c.latitude) < 0.03 && abs(p.lon - c.longitude) < 0.04 }
        for ia in airwayIndex[a.id] ?? [] {
            guard let seg = airways[ia.awy]?[ia.seg], near(seg[ia.pos], ca) else { continue }
            if let jb = seg.indices.first(where: { $0 != ia.pos && seg[$0].fix == b.id && near(seg[$0], cb) }) {
                let lo = min(ia.pos, jb), hi = max(ia.pos, jb)
                let meas = seg[lo..<hi].compactMap(\.mea)           // MEA on a record applies to the leg after that fix
                return (ia.awy, meas.max())
            }
        }
        return nil
    }

    /// Highest MOCA (NASR) between two points on the same airway.
    func airwayMOCA(_ a: NASRIndexEntry, _ b: NASRIndexEntry) -> Int? {
        guard let aw = airwayMEA(a, b)?.airway, let seg = airways[aw]?.first(where: { s in s.contains { $0.fix == a.id } && s.contains { $0.fix == b.id } }),
              let i = seg.firstIndex(where: { $0.fix == a.id }), let j = seg.firstIndex(where: { $0.fix == b.id }) else { return nil }
        let lo = min(i, j), hi = max(i, j)
        let table = moca[aw] ?? [:]
        var best: Int?
        for k in lo..<hi {
            let f = seg[k].fix, t = seg[k + 1].fix
            if let v = table["\(f)>\(t)"] ?? table["\(t)>\(f)"] { best = max(best ?? 0, v) }
        }
        return best
    }

    func msaFor(_ e: NASRIndexEntry) -> MSAInfo? {
        (msa[e.icao] ?? msa[e.id] ?? msa["K" + e.id])?.first
    }

    /// The fixes of an airway between two points (for expanding "GDM T608 REVER").
    func airwayFixes(_ awy: String, from: String, to: String) -> [AirwayPoint]? {
        for seg in airways[awy] ?? [] {
            guard let i = seg.firstIndex(where: { $0.fix == from }), let j = seg.firstIndex(where: { $0.fix == to }), i != j else { continue }
            return i < j ? Array(seg[(i + 1)..<j]) : Array(seg[(j + 1)..<i].reversed())
        }
        return nil
    }

    /// Preferred routes that apply from dep to dest (origin/destination or listed in the Area column).
    func preferredRoutes(from dep: NASRIndexEntry, to dest: NASRIndexEntry) -> [PreferredRoute] {
        let d = dep.id, a = dest.id
        return preferred.filter { r in
            let (fromList, toList) = Self.areaLists(r.area)
            let depOK = r.orig == d || fromList.contains(d)
            let destOK = r.dest == a || toList.contains(a)
            return depOK && destOK
        }
    }

    /// "FROM ALB. SCH. GFL. 5B2 TO FRG. JFK" → ([ALB, SCH, GFL, 5B2], [FRG, JFK]); "TO ALB.SCH" → ([], [ALB, SCH]).
    static func areaLists(_ area: String) -> ([String], [String]) {
        let u = area.uppercased()
        let tokens = u.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var from: [String] = [], to: [String] = []
        var mode = 0
        for t in tokens {
            if t == "FROM" { mode = 1; continue }
            if t == "TO" { mode = 2; continue }
            if mode == 1 { from.append(t) } else if mode == 2 { to.append(t) }
        }
        return (from, to)
    }

    /// Turn a route string into route points: airways expanded, procedures (SIDs/STARs) skipped and reported.
    func expand(_ route: String, dep: NASRIndexEntry, dest: NASRIndexEntry) -> (entries: [NASRIndexEntry], skipped: [String]) {
        let tokens = route.uppercased().split(separator: " ").map(String.init)
        var out: [NASRIndexEntry] = [dep]
        var skipped: [String] = []
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            defer { i += 1 }
            if t == dep.id || t == dep.icao || t == dest.id || t == dest.icao { continue }
            if airways[t] != nil, let prev = out.last, i + 1 < tokens.count,
               let fixes = airwayFixes(t, from: prev.id, to: tokens[i + 1]) {
                for f in fixes {
                    out.append(navaid(f.fix, near: f.coordinate).map(NASRIndexEntry.navaid)
                               ?? NASRIndexEntry(id: f.fix, name: "Fix on \(t)", lat: f.lat, lon: f.lon, site: "FIX"))
                }
                continue
            }
            if t.last?.isNumber == true, t.count >= 5, t.first?.isLetter == true, airways[t] == nil,
               navaid(t, near: out.last?.coordinate) == nil, fix(t, near: out.last?.coordinate) == nil {
                skipped.append(t)                                   // SID/STAR like JFUND2, PAWLN1
                continue
            }
            if let e = resolveAny(t, near: out.last?.coordinate, enroute: true) { out.append(e) } else { skipped.append(t) }
        }
        out.append(dest)
        return (out, skipped)
    }
}

extension AirwayPoint { var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) } }

// MARK: - 14 CFR 91.177 minimum altitude for a route

struct LegMinimum: Identifiable {
    let id = UUID()
    let from, to: String
    let airway: String?
    let mea: Int?
    let highestFt: Int?             // terrain or obstacle within 4 NM
    let highestWhat: String?
    let mountainous: Bool
    let oroca: Int?
    let minimum: Int?               // what 91.177 requires for this leg
    var basis: String {
        if let airway, let mea { return "\(airway) MEA \(mea.formatted()) ft" }
        guard let h = highestFt else { return "Terrain unknown" }
        return "\(highestWhat ?? "Highest point") \(h.formatted()) ft within 4 NM + \(mountainous ? "2,000 (mountainous)" : "1,000")"
    }
}

@MainActor
final class IFRMinimumStore: ObservableObject {
    static let shared = IFRMinimumStore()
    @Published private(set) var legs: [LegMinimum] = []
    @Published private(set) var computing = false
    @Published private(set) var note: String?
    @Published private(set) var key = ""

    /// The highest leg minimum: nothing lower complies with 91.177 for the whole route.
    var routeMinimum: Int? { legs.compactMap(\.minimum).max() }
    var routeOROCA: Int? { legs.compactMap(\.oroca).max() }

    static func lowestIFRAltitude(atLeast ft: Int, magCourse: Double) -> Int {
        // East (000–179): odd thousands; west (180–359): even thousands.
        let wantOdd = magCourse < 180
        var a = max(2000, Int((Double(ft) / 1000).rounded(.up)) * 1000)
        while ((a / 1000) % 2 == 1) != wantOdd { a += 1000 }
        return a
    }

    func compute(_ route: [NASRIndexEntry]) async {
        let k = route.map { "\($0.id)\($0.lat ?? 0)" }.joined(separator: "|")
        guard k != key, route.count >= 2 else { return }
        key = k
        computing = true
        defer { computing = false }
        let aero = AeroStore.shared
        let obstacleStore = ObstacleStore.shared
        if obstacleStore.meta != nil { await obstacleStore.loadIfNeeded() }
        let obstacles = obstacleStore.data
        var out: [LegMinimum] = []
        var usedNet = false, missingTerrain = false
        for i in 1..<route.count {
            let a = route[i - 1], b = route[i]
            guard let ca = a.coordinate, let cb = b.coordinate else { continue }
            let mountainous = Self.samples(ca, cb, step: 2).contains { MountainousAreas.contains($0) }
            let oroca = Self.samples(ca, cb, step: 5).compactMap { aero.orocaFeet(at: $0) }.max()
            if let aw = aero.airwayMEA(a, b), let mea = aw.mea {
                out.append(LegMinimum(from: a.id, to: b.id, airway: aw.airway, mea: mea, highestFt: nil, highestWhat: nil,
                                      mountainous: mountainous, oroca: oroca, minimum: mea))
                continue
            }
            // Off airway: highest terrain/obstacle within 4 NM of the course line.
            var terrain = await Self.corridorTerrainFeet(ca, cb)
            if terrain == nil {
                terrain = await Self.corridorTerrainOnline(ca, cb)
                if terrain != nil { usedNet = true } else { missingTerrain = true }
            }
            var highest = terrain.map { (Int($0), "Terrain") }
            if let obs = obstacles {
                let (lo, la) = (min(ca.longitude, cb.longitude) - 0.1, min(ca.latitude, cb.latitude) - 0.07)
                let (hi2, la2) = (max(ca.longitude, cb.longitude) + 0.1, max(ca.latitude, cb.latitude) + 0.07)
                for idx in obs.indices(minLat: la, maxLat: la2, minLon: lo, maxLon: hi2) {
                    let j = Int(idx)
                    let p = CLLocationCoordinate2D(latitude: Double(obs.lat[j]), longitude: Double(obs.lon[j]))
                    guard Self.distanceToLegNM(p, ca, cb) <= 4 else { continue }
                    let h = Int(obs.amsl[j])
                    if h > (highest?.0 ?? -1) { highest = (h, "Obstacle (\(obs.typeName(j).lowercased()))") }
                }
            }
            let minimum = highest.map { $0.0 + (mountainous ? 2000 : 1000) }
            out.append(LegMinimum(from: a.id, to: b.id, airway: nil, mea: nil, highestFt: highest?.0, highestWhat: highest?.1,
                                  mountainous: mountainous, oroca: oroca, minimum: minimum))
        }
        legs = out
        var notes: [String] = []
        if obstacles == nil { notes.append("FAA obstacles aren't downloaded (About → Terrain & obstacles), so towers are not included; the FAA OROCA is shown as a cross-check.") }
        if usedNet { notes.append("Terrain outside the downloaded Northeast tiles comes from the Open-Meteo elevation service (Copernicus 90 m DEM, sampled every 0.5 NM).") }
        if missingTerrain { notes.append("Terrain wasn't available for some legs (offline and not downloaded).") }
        note = notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    // Geometry in a local flat frame (NM), fine for 4 NM corridors.
    nonisolated static func distanceToLegNM(_ p: CLLocationCoordinate2D, _ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let k = cos((a.latitude + b.latitude) / 2 * .pi / 180)
        let ax = a.longitude * 60 * k, ay = a.latitude * 60, bx = b.longitude * 60 * k, by = b.latitude * 60
        let px = p.longitude * 60 * k, py = p.latitude * 60
        let dx = bx - ax, dy = by - ay
        let l2 = dx * dx + dy * dy
        let t = l2 > 0 ? max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / l2)) : 0
        return hypot(px - (ax + t * dx), py - (ay + t * dy))
    }

    nonisolated static func samples(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, step nm: Double) -> [CLLocationCoordinate2D] {
        let d = CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) / 1852
        let n = max(1, Int(d / nm))
        return (0...n).map { i in
            let t = Double(i) / Double(n)
            return .init(latitude: a.latitude + (b.latitude - a.latitude) * t, longitude: a.longitude + (b.longitude - a.longitude) * t)
        }
    }

    /// Max terrain (ft) within 4 NM using the downloaded SRTM tiles (max-pooled level, so peaks aren't missed).
    static func corridorTerrainFeet(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) async -> Double? {
        await Task.detached(priority: .userInitiated) { () -> Double? in
            let cache = TerrainCache.shared
            let level = 1, n = TerrainCache.sizes[level]
            let pad = 4.0 / 60
            let minLat = min(a.latitude, b.latitude) - pad, maxLat = max(a.latitude, b.latitude) + pad
            let k = max(cos((minLat + maxLat) / 2 * .pi / 180), 0.2)
            let minLon = min(a.longitude, b.longitude) - pad / k, maxLon = max(a.longitude, b.longitude) + pad / k
            var best: Int16 = -1000
            for la in Int(floor(minLat))...Int(floor(maxLat)) {
                for lo in Int(floor(minLon))...Int(floor(maxLon)) {
                    guard let g = cache.grid(lat: la, lon: lo, level: level) else { return nil }   // any gap → can't vouch
                    let r0 = max(0, Int((Double(la + 1) - maxLat) * Double(n))), r1 = min(n - 1, Int((Double(la + 1) - minLat) * Double(n)))
                    let c0 = max(0, Int((minLon - Double(lo)) * Double(n))), c1 = min(n - 1, Int((maxLon - Double(lo)) * Double(n)))
                    guard r0 <= r1, c0 <= c1 else { continue }
                    for r in r0...r1 {
                        let plat = Double(la + 1) - (Double(r) + 0.5) / Double(n)
                        for c in c0...c1 where g[r * n + c] > best {
                            let p = CLLocationCoordinate2D(latitude: plat, longitude: Double(lo) + (Double(c) + 0.5) / Double(n))
                            if distanceToLegNM(p, a, b) <= 4.05 { best = g[r * n + c] }
                        }
                    }
                }
            }
            return best > -1000 ? Double(best) * 3.28084 : nil
        }.value
    }

    /// Fallback: Open-Meteo elevation API on a 0.5 NM grid across the corridor (up to 100 points per call).
    static func corridorTerrainOnline(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) async -> Double? {
        guard NetGate.allows(.winds) else { return nil }
        let along = samples(a, b, step: 0.5)
        let course = RoutePlanner.bearing(a, b) * .pi / 180
        var pts: [CLLocationCoordinate2D] = []
        for c in along {
            for off in stride(from: -4.0, through: 4.0, by: 0.5) {
                let dLat = off * -sin(course) / 60, dLon = off * cos(course) / 60 / max(cos(c.latitude * .pi / 180), 0.2)
                pts.append(.init(latitude: c.latitude + dLat, longitude: c.longitude + dLon))
            }
        }
        guard pts.count <= 6000 else { return nil }
        var best: Double?
        for chunk in stride(from: 0, to: pts.count, by: 100).map({ Array(pts[$0..<min($0 + 100, pts.count)]) }) {
            var comps = URLComponents(string: "https://api.open-meteo.com/v1/elevation")!
            comps.queryItems = [URLQueryItem(name: "latitude", value: chunk.map { String(format: "%.4f", $0.latitude) }.joined(separator: ",")),
                                URLQueryItem(name: "longitude", value: chunk.map { String(format: "%.4f", $0.longitude) }.joined(separator: ","))]
            guard let url = comps.url, let (d, r) = try? await URLSession.shared.data(from: url),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let e = o["elevation"] as? [Double] else { return nil }
            if let m = e.max() { best = max(best ?? -1000, m * 3.28084) }
        }
        return best
    }
}

// MARK: - Views

struct IFRMinimumView: View {
    @ObservedObject private var store = IFRMinimumStore.shared
    let magCourse: Double
    var body: some View {
        List {
            Section {
                if let m = store.routeMinimum {
                    row("Route minimum (91.177)", "\(m.formatted()) ft")
                    row("Lowest IFR altitude", "\(IFRMinimumStore.lowestIFRAltitude(atLeast: m, magCourse: magCourse).formatted()) ft (\(magCourse < 180 ? "odd, eastbound" : "even, westbound"))")
                } else if store.computing {
                    ProgressView()
                } else {
                    Text("Not enough data to compute a minimum.").foregroundStyle(.secondary)
                }
                if let o = store.routeOROCA { row("FAA OROCA along route", "\(o.formatted()) ft") }
            } footer: {
                Text("14 CFR 91.177: on airways, the MEA (Part 95). Off airways, 2,000 ft above the highest obstacle within 4 NM of course in designated mountainous areas (Part 95 Subpart B), 1,000 ft elsewhere. Approach minimums and published procedure altitudes still apply.")
            }
            Section("By leg") {
                ForEach(store.legs) { l in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("\(l.from) → \(l.to)").font(.subheadline.monospaced().bold())
                            Spacer()
                            Text(l.minimum.map { "\($0.formatted()) ft" } ?? "?").font(.headline.monospacedDigit())
                        }
                        Text(l.basis).font(.caption)
                        if let o = l.oroca { Text("OROCA \(o.formatted()) ft").font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
            if let n = store.note { Section { Text(n).font(.caption).foregroundStyle(.secondary) } }
        }
        .navigationTitle("IFR minimum altitude")
        .navigationBarTitleDisplayMode(.inline)
    }
    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).bold().multilineTextAlignment(.trailing) }
    }
}

/// Pick an approach (and transition) for the destination; the route gets the IAF and approach fixes.
struct ApproachPickerView: View {
    let airport: NASRIndexEntry
    @ObservedObject private var app = AppState.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let list = AeroStore.shared.approaches(for: airport)
        List {
            if let cur = app.approach, cur.airport == airport.id {
                Section {
                    Text("\(cur.name)\(cur.transition.map { " via \($0)" } ?? "")").bold()
                    Button("Remove approach from route", role: .destructive) { app.setApproach(nil, airport: airport); dismiss() }
                } header: { Text("Selected") }
            }
            if list.isEmpty {
                Text("No instrument approaches for \(airport.id) in the FAA CIFP.").foregroundStyle(.secondary)
            }
            ForEach(list) { a in
                Section {
                    ForEach(a.transitions, id: \.name) { t in
                        Button {
                            app.setApproach(.init(airport: airport.id, id: a.id, name: a.name, transition: t.name, legs: t.legs + a.final), airport: airport)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("IAF \(t.legs.first?.fix ?? t.name)").bold()
                                Text(legText(t.legs + a.final)).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button {
                        app.setApproach(.init(airport: airport.id, id: a.id, name: a.name, transition: nil, legs: a.final), airport: airport)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.transitions.isEmpty ? "From \(a.final.first?.fix ?? "IF") (vectors / feeder)" : "Vectors to final").bold()
                            Text(legText(a.final)).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                } header: { Text(a.name) }
            }
        }
        .navigationTitle("Approaches · \(airport.icao.isEmpty ? airport.id : airport.icao)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func legText(_ legs: [ApproachLeg]) -> String {
        legs.filter { !$0.fix.hasPrefix("RW") }.map { l in
            var s = l.fix
            if !l.roleName.isEmpty { s += "(\(l.roleName))" }
            if let a = l.altitude, a > 0 { s += " \(a)" }
            return s
        }.joined(separator: " → ")
    }
}

struct PreferredRoutesView: View {
    let dep: NASRIndexEntry
    let dest: NASRIndexEntry
    @ObservedObject private var app = AppState.shared
    @AppStorage("routeAltitude") private var selectedAlt = 0.0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let list = AeroStore.shared.preferredRoutes(from: dep, to: dest)
        List {
            if list.isEmpty {
                Text("No FAA preferred routes from \(dep.id) to \(dest.id).").foregroundStyle(.secondary)
            }
            ForEach(list) { r in
                Section {
                    Text(r.route).font(.subheadline.monospaced())
                    HStack { Text("Altitude"); Spacer(); Text(r.altitude.isEmpty ? "—" : r.altitude).bold() }
                    if !r.aircraft.isEmpty { Text(r.aircraft).font(.caption).foregroundStyle(.orange) }
                    if !r.area.isEmpty { Text("Applies: \(r.area)").font(.caption).foregroundStyle(.secondary) }
                    Button {
                        let x = AeroStore.shared.expand(r.route, dep: dep, dest: dest)
                        app.route = x.entries
                        app.flightRules = "IFR"
                        if let n = Int(r.altitude.filter(\.isNumber)), r.altitude.allSatisfy({ $0.isNumber }), n >= 1000 { selectedAlt = Double(n) }
                        dismiss()
                    } label: { Label("Use this route", systemImage: "arrow.triangle.turn.up.right.diamond") }
                } header: { Text("\(r.typeName)\(r.direction.isEmpty ? "" : " · \(r.direction)")") }
            }
            Section {} footer: {
                Text("FAA preferred routes (fly.faa.gov). Airways are expanded to their fixes; SIDs and STARs stay by name in the route string and are not drawn. TEC altitudes are the filed altitude; ranges like 60-170 are hundreds of feet.")
            }
        }
        .navigationTitle("Preferred · \(dep.id) → \(dest.id)")
        .navigationBarTitleDisplayMode(.inline)
    }
}
