import SwiftUI
import MapKit
import CoreLocation

// MARK: - Shared geometry

enum RouteGeometry {
    struct Leg { let a: CLLocationCoordinate2D; let b: CLLocationCoordinate2D; let start: Double; let length: Double; let course: Double }

    nonisolated static func nm(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) / 1852
    }

    nonisolated static func legs(_ pts: [CLLocationCoordinate2D]) -> [Leg] {
        var out: [Leg] = []
        var d = 0.0
        for i in 1..<max(pts.count, 1) {
            let l = nm(pts[i - 1], pts[i])
            out.append(Leg(a: pts[i - 1], b: pts[i], start: d, length: l, course: RoutePlanner.bearing(pts[i - 1], pts[i])))
            d += l
        }
        return out
    }

    /// Point along a leg at fraction t, moved `offset` NM to the right of course.
    nonisolated static func point(_ leg: Leg, t: Double, offset: Double = 0) -> CLLocationCoordinate2D {
        let lat = leg.a.latitude + (leg.b.latitude - leg.a.latitude) * t
        let lon = leg.a.longitude + (leg.b.longitude - leg.a.longitude) * t
        guard offset != 0 else { return .init(latitude: lat, longitude: lon) }
        let r = (leg.course + 90) * .pi / 180
        return .init(latitude: lat + offset * cos(r) / 60,
                     longitude: lon + offset * sin(r) / 60 / max(cos(lat * .pi / 180), 0.2))
    }

    /// Point `dist` NM from `c` on true bearing `brg`.
    nonisolated static func destination(_ c: CLLocationCoordinate2D, _ brg: Double, _ dist: Double) -> CLLocationCoordinate2D {
        let r = brg * .pi / 180
        return .init(latitude: c.latitude + dist * cos(r) / 60,
                     longitude: c.longitude + dist * sin(r) / 60 / max(cos(c.latitude * .pi / 180), 0.2))
    }

    /// Max terrain (ft) in the ~180 m max-pooled cell at a point, from downloaded SRTM; nil if not on the phone.
    nonisolated static func terrainFt(_ c: CLLocationCoordinate2D) -> Double? {
        let la = Int(floor(c.latitude)), lo = Int(floor(c.longitude))
        let level = 1, n = TerrainCache.sizes[level]
        guard let g = TerrainCache.shared.grid(lat: la, lon: lo, level: level) else { return nil }
        let r = min(n - 1, max(0, Int((Double(la + 1) - c.latitude) * Double(n))))
        let col = min(n - 1, max(0, Int((c.longitude - Double(lo)) * Double(n))))
        return Double(g[r * n + col]) * 3.28084
    }
}

// MARK: - Route line on charts vs. imagery

extension RouteLine {
    /// True on VFR/TAC/Topo/IFR charts: the route switches from off-white to magenta with a dark edge.
    static var onChart = false
}

/// Polyline with a contrasting edge drawn underneath (MapKit strokes in map points, so widths are scaled).
final class CasedPolylineRenderer: MKPolylineRenderer {
    var casingColor: UIColor = .black
    var casingExtra: CGFloat = 3
    private var zoom: MKZoomScale = 1

    override func applyStrokeProperties(to context: CGContext, atZoomScale zoomScale: MKZoomScale) {
        zoom = zoomScale
        super.applyStrokeProperties(to: context, atZoomScale: zoomScale)
    }

    override func strokePath(_ path: CGPath, in context: CGContext) {
        context.saveGState()
        context.addPath(path)
        context.setStrokeColor(casingColor.cgColor)
        context.setLineWidth((lineWidth + casingExtra) / zoom)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
        super.strokePath(path, in: context)
    }
}

// MARK: - Glide ring

final class GlidePolygon: MKPolygon {}

@MainActor
final class GlideRingStore: ObservableObject {
    static let shared = GlideRingStore()
    @Published var enabled = UserDefaults.standard.bool(forKey: "glideRing") {
        didSet { UserDefaults.standard.set(enabled, forKey: "glideRing"); if !enabled { ring = nil; info = nil } }
    }
    @Published private(set) var ring: [CLLocationCoordinate2D]?
    @Published private(set) var info: String?
    @Published private(set) var version = 0
    private var last = Date.distantPast
    private var working = false

    /// Recompute from position, GPS altitude, winds at that altitude, terrain and the aircraft's best glide.
    func update(_ loc: CLLocation?, force: Bool = false) {
        guard enabled, let loc, loc.verticalAccuracy >= 0 else {
            if enabled && loc != nil { info = "Waiting for a GPS altitude…" }
            return
        }
        guard force || Date().timeIntervalSince(last) > 3, !working else { return }
        last = Date()
        working = true
        let p = AircraftStore.shared.profile
        let altFt = loc.altitude * 3.28084
        let winds = WindsStore.shared
        if winds.wind(at: loc.coordinate, altitude: altFt) == nil, NetGate.allows(.winds) {
            Task { await winds.load(points: [loc.coordinate]) }      // first time near here: fetch winds once
        }
        let wind = winds.wind(at: loc.coordinate, altitude: altFt)
        let c = loc.coordinate
        Task.detached(priority: .userInitiated) {
            let r = Self.compute(center: c, altitudeFt: altFt, glideKIAS: p.bestGlideKIAS, ratio: max(p.glideRatio, 1), wind: wind)
            await MainActor.run {
                let s = GlideRingStore.shared
                s.working = false
                guard s.enabled else { return }
                s.ring = r.ring
                s.version += 1
                var t = String(format: "Glide from %.0f ft MSL · best glide %.0f KIAS, %.0f:1", altFt, p.bestGlideKIAS, p.glideRatio)
                t += wind.map { String(format: " · wind %03.0f°/%.0f kt", $0.dir, $0.spd) } ?? " · no wind data (still air)"
                if r.terrainMissing { t += " · terrain not downloaded here: sea level assumed" }
                s.info = t
            }
        }
    }

    /// Fly outward every 5° until the glide path meets the terrain (or 80 NM).
    nonisolated static func compute(center: CLLocationCoordinate2D, altitudeFt: Double, glideKIAS: Double, ratio: Double,
                                    wind: (dir: Double, spd: Double)?) -> (ring: [CLLocationCoordinate2D], terrainMissing: Bool) {
        var ring: [CLLocationCoordinate2D] = []
        var missing = false
        let step = 0.1
        for b in stride(from: 0.0, to: 360.0, by: 5.0) {
            var alt = altitudeFt, d = 0.0
            var p = center
            while d < 80 {
                let tas = glideKIAS * (1 + 0.02 * alt / 1000)
                let gs = RoutePlanner.windTriangle(course: b, tas: tas, wind: wind)
                let lossPerNM = (tas / max(gs, 5)) * 6076 / ratio        // ft lost per NM over the ground
                let next = RouteGeometry.destination(center, b, d + step)
                let ground = RouteGeometry.terrainFt(next) ?? { missing = true; return 0 }()
                let nextAlt = alt - lossPerNM * step
                if nextAlt <= ground { break }
                alt = nextAlt; d += step; p = next
            }
            ring.append(p)
        }
        return (ring, missing)
    }
}

// MARK: - Nearest suitable airports

struct NearestAirport: Identifiable {
    let entry: NASRIndexEntry
    let nm: Double
    let bearingMag: Double
    let inGlide: Bool
    var id: String { entry.id }
}

@MainActor
enum NearestFinder {
    static func find(from c: CLLocationCoordinate2D, profile p: AircraftProfile, limit: Int = 12) -> [NearestAirport] {
        let store = AeroStore.shared
        let ring = GlideRingStore.shared.ring
        let mv = Double(store.magVar(near: c) ?? 0)
        for r in [0.6, 1.2, 2.5, 5.0] {
            let k = max(cos(c.latitude * .pi / 180), 0.2)
            let list = store.airports(minLat: c.latitude - r, maxLat: c.latitude + r, minLon: c.longitude - r / k, maxLon: c.longitude + r / k)
                .filter { e in
                    guard e.use == "PU", e.site == "A", e.coordinate != nil else { return false }
                    let len = p.needsHardSurface ? e.longestHardRunway : e.longestRunway
                    return len == 0 ? !p.needsHardSurface : Double(len) >= p.minRunwayFt   // 0 = unknown (old index)
                }
                .map { e -> NearestAirport in
                    let ec = e.coordinate!
                    let brg = (RoutePlanner.bearing(c, ec) + mv + 360).truncatingRemainder(dividingBy: 360)
                    return NearestAirport(entry: e, nm: RouteGeometry.nm(c, ec), bearingMag: brg,
                                          inGlide: ring.map { AeroStore.inside(ec, $0) } ?? false)
                }
                .sorted { $0.nm < $1.nm }
            if list.count >= 5 || r == 5.0 { return Array(list.prefix(limit)) }
        }
        return []
    }
}

struct NearestAirportsView: View {
    let from: CLLocationCoordinate2D
    let usingGPS: Bool
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let p = aircraft.profile
        let list = NearestFinder.find(from: from, profile: p)
        List {
            Section {
                ForEach(list) { n in
                    HStack(spacing: 10) {
                        Image(uiImage: AeroSymbol.airport(n.entry)).resizable().scaledToFit().frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(n.entry.icao.isEmpty ? n.entry.id : n.entry.icao).font(.headline.monospaced())
                                if n.inGlide { Text("IN GLIDE").font(.caption2.bold()).padding(.horizontal, 5).background(Color.orange.opacity(0.25), in: Capsule()).foregroundStyle(.orange) }
                            }
                            Text(n.entry.name.capitalized).font(.caption).lineLimit(1)
                            Text(runwayText(n.entry)).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(String(format: "%.1f NM", n.nm)).font(.subheadline.monospacedDigit().bold())
                            Text(String(format: "%03.0f°", n.bearingMag)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Button {
                            app.directTo(n.entry, from: from)
                            dismiss()
                        } label: { Text("D→").font(.headline) }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }
                }
            } header: {
                Text("Public airports · runway ≥ \(Int(p.minRunwayFt)) ft\(p.needsHardSurface ? " paved" : "")")
            } footer: {
                Text("\(usingGPS ? "From your GPS position" : "From the map center (no GPS)"). Bearings magnetic. Set the runway minimum and glide numbers in About → My aircraft. Check NOTAMs and runway condition before using any airport.")
            }
        }
        .navigationTitle("Nearest airports")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
    }

    private func runwayText(_ e: NASRIndexEntry) -> String {
        guard e.longestRunway > 0 else { return e.isTowered ? "Towered" : "Non-towered" }
        var s = "Longest runway \(e.longestRunway.formatted()) ft"
        if e.longestHardRunway > 0 && e.longestHardRunway != e.longestRunway { s += " (paved \(e.longestHardRunway.formatted()))" }
        else if e.longestHardRunway == 0 { s += " (unpaved)" }
        return s + (e.isTowered ? " · towered" : "")
    }
}

// MARK: - Terrain profile (Terrain tab)

struct ProfileCloud: Identifiable {
    let id = UUID()
    let station: String
    let distance: Double          // along route, NM
    let offTrack: Double          // NM
    let layers: [(cover: String, baseMSL: Double)]
    let rain, snow, convective, freezing: Bool
    let freezingLevelMSL: Double?
}

struct ProfileObstacle: Identifiable {
    let id = UUID()
    let distance: Double, amsl: Double, agl: Double
    let kind: String
}

@MainActor
final class TerrainProfileStore: ObservableObject {
    static let shared = TerrainProfileStore()
    @Published private(set) var distances: [Double] = []
    @Published private(set) var track: [Double?] = []          // ft, cell max under the track
    @Published private(set) var corridor: [Double?] = []       // ft, max within 4 NM
    @Published private(set) var obstacles: [ProfileObstacle] = []
    @Published private(set) var clouds: [ProfileCloud] = []
    @Published private(set) var waypoints: [(name: String, distance: Double)] = []
    @Published private(set) var total = 0.0
    @Published private(set) var loading = false
    @Published private(set) var note: String?
    @Published var depElev = 0.0
    @Published var destElev = 0.0
    private var key = ""

    func load(_ route: [NASRIndexEntry], force: Bool = false) async {
        let pts = route.compactMap(\.coordinate)
        let k = route.map { "\($0.id)\($0.lat ?? 0)" }.joined(separator: "|")
        guard pts.count >= 2, force || k != key else { return }
        key = k
        loading = true
        defer { loading = false }
        let legs = RouteGeometry.legs(pts)
        total = legs.reduce(0) { $0 + $1.length }
        var wps: [(String, Double)] = [(route[0].id, 0)]
        for (i, l) in legs.enumerated() { wps.append((route[i + 1].id, l.start + l.length)) }
        waypoints = wps.map { (name: $0.0, distance: $0.1) }
        if let a = try? await NASRStore.shared.airport(route[0].id, state: route[0].state) { depElev = a.elev ?? 0 }
        if let b = try? await NASRStore.shared.airport(route.last!.id, state: route.last!.state) { destElev = b.elev ?? 0 }

        // Terrain: every 0.5 NM along the route (finer on short routes), track cell and ±4 NM corridor.
        let step = max(0.25, min(0.5, total / 400))
        var samples: [(Double, RouteGeometry.Leg, Double)] = []
        for l in legs {
            let n = max(1, Int(l.length / step))
            for i in 0...n {
                let t: Double = Double(i) / Double(n)
                let d: Double = l.start + l.length * t
                samples.append((d, l, t))
            }
        }
        let local = await Task.detached(priority: .userInitiated) { () -> ([Double], [Double?], [Double?]) in
            var d: [Double] = [], tr: [Double?] = [], co: [Double?] = []
            for (dist, leg, t) in samples {
                d.append(dist)
                tr.append(RouteGeometry.terrainFt(RouteGeometry.point(leg, t: t)))
                var m: Double? = nil
                for off in stride(from: -4.0, through: 4.0, by: 0.5) {
                    if let e = RouteGeometry.terrainFt(RouteGeometry.point(leg, t: t, offset: off)) { m = max(m ?? -1000, e) }
                }
                co.append(m)
            }
            return (d, tr, co)
        }.value
        distances = local.0; track = local.1; corridor = local.2
        var notes: [String] = []
        let missing = track.indices.filter { track[$0] == nil }
        if !missing.isEmpty, NetGate.allows(.winds) {
            // Outside the downloaded Northeast terrain: Open-Meteo elevation (Copernicus 90 m) for those points.
            let pts2 = missing.map { i -> CLLocationCoordinate2D in
                let s = samples[i]; return RouteGeometry.point(s.1, t: s.2)
            }
            if let e = await Self.onlineElevations(pts2) {
                for (j, i) in missing.enumerated() where j < e.count { track[i] = e[j]; corridor[i] = max(corridor[i] ?? -1000, e[j]) }
                notes.append("Terrain outside the downloaded Northeast tiles is from the Open-Meteo elevation service (track only; the 4 NM corridor uses downloaded terrain).")
            }
        } else if !missing.isEmpty {
            notes.append("Some terrain isn't downloaded and there's no connection for it.")
        }

        // Obstacles within 1 NM of the track.
        let obsStore = ObstacleStore.shared
        if obsStore.meta != nil { await obsStore.loadIfNeeded() }
        var obs: [ProfileObstacle] = []
        if let o = obsStore.data {
            for l in legs {
                let la0 = min(l.a.latitude, l.b.latitude) - 0.02, la1 = max(l.a.latitude, l.b.latitude) + 0.02
                let lo0 = min(l.a.longitude, l.b.longitude) - 0.03, lo1 = max(l.a.longitude, l.b.longitude) + 0.03
                for idx in o.indices(minLat: la0, maxLat: la1, minLon: lo0, maxLon: lo1) {
                    let j = Int(idx)
                    guard o.agl[j] >= 200 else { continue }
                    let p = CLLocationCoordinate2D(latitude: Double(o.lat[j]), longitude: Double(o.lon[j]))
                    guard IFRMinimumStore.distanceToLegNM(p, l.a, l.b) <= 1 else { continue }
                    let along = min(l.length, max(0, RouteGeometry.nm(l.a, p) * cos((RoutePlanner.bearing(l.a, p) - l.course) * .pi / 180)))
                    obs.append(ProfileObstacle(distance: l.start + along, amsl: Double(o.amsl[j]), agl: Double(o.agl[j]), kind: o.typeName(j).lowercased()))
                }
            }
        } else {
            notes.append("FAA obstacles aren't downloaded (About → Terrain & obstacles).")
        }
        obstacles = obs

        // Clouds from METARs within 25 NM of the route.
        clouds = []
        if NetGate.allows(.metar) {
            let la0 = pts.map(\.latitude).min()! - 0.45, la1 = pts.map(\.latitude).max()! + 0.45
            let lo0 = pts.map(\.longitude).min()! - 0.6, lo1 = pts.map(\.longitude).max()! + 0.6
            let box = String(format: "%.3f,%.3f,%.3f,%.3f", la0, lo0, la1, lo1)
            if let ms = try? await MetarService.fetch(query: [URLQueryItem(name: "bbox", value: box)]) {
                var out: [ProfileCloud] = []
                for m in ms {
                    guard let la = m.lat, let lo = m.lon else { continue }
                    let c = CLLocationCoordinate2D(latitude: la, longitude: lo)
                    var best: (Double, Double)? = nil            // (off-track, along)
                    for l in legs {
                        let off = IFRMinimumStore.distanceToLegNM(c, l.a, l.b)
                        let along = min(l.length, max(0, RouteGeometry.nm(l.a, c) * cos((RoutePlanner.bearing(l.a, c) - l.course) * .pi / 180)))
                        if off < (best?.0 ?? .infinity) { best = (off, l.start + along) }
                    }
                    guard let b = best, b.0 <= 25 else { continue }
                    let elevFt = (m.elev?.number ?? 0) * 3.28084
                    let layers = (m.clouds ?? []).compactMap { cl -> (String, Double)? in
                        guard let cov = cl.cover, ["FEW", "SCT", "BKN", "OVC", "OVX", "VV"].contains(cov), let base = cl.base?.number else { return nil }
                        return (cov == "VV" || cov == "OVX" ? "OVC" : cov, elevFt + base)
                    }
                    let wx = (m.wxString ?? "").uppercased()
                    let raw = (m.rawOb ?? "").uppercased()
                    let temp = m.temp?.number
                    out.append(ProfileCloud(station: m.icaoId, distance: b.1, offTrack: b.0, layers: layers.map { (cover: $0.0, baseMSL: $0.1) },
                                            rain: wx.contains("RA") || wx.contains("DZ") || wx.contains("SH"),
                                            snow: wx.contains("SN") || wx.contains("PL") || wx.contains("GS"),
                                            convective: wx.contains("TS") || raw.contains("CB") || raw.contains("TCU"),
                                            freezing: wx.contains("FZ"),
                                            freezingLevelMSL: temp.map { elevFt + max($0, 0) / 2 * 1000 }))
                }
                clouds = out.sorted { $0.distance < $1.distance }
            }
        }
        note = notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    static func onlineElevations(_ pts: [CLLocationCoordinate2D]) async -> [Double]? {
        var out: [Double] = []
        for chunk in stride(from: 0, to: pts.count, by: 100).map({ Array(pts[$0..<min($0 + 100, pts.count)]) }) {
            var comps = URLComponents(string: "https://api.open-meteo.com/v1/elevation")!
            comps.queryItems = [URLQueryItem(name: "latitude", value: chunk.map { String(format: "%.4f", $0.latitude) }.joined(separator: ",")),
                                URLQueryItem(name: "longitude", value: chunk.map { String(format: "%.4f", $0.longitude) }.joined(separator: ","))]
            guard let url = comps.url, let (d, r) = try? await URLSession.shared.data(from: url),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let e = o["elevation"] as? [Double] else { return nil }
            out += e.map { $0 * 3.28084 }
        }
        return out
    }
}

struct TerrainProfileView: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var store = TerrainProfileStore.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @ObservedObject private var winds = WindsStore.shared
    @AppStorage("routeAltitude") private var selectedAlt = 0.0

    var body: some View {
        NavigationStack {
            Group {
                if app.route.count < 2 {
                    ContentUnavailableCompat(title: "No route", message: "Build a route on the Route tab or the map to see terrain, obstacles and clouds along it.")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(app.route.map(\.id).joined(separator: " → ")).font(.subheadline.monospaced().bold())
                            ProfileChart(store: store, flight: flightProfile(), cruise: cruise)
                                .frame(height: 340)
                                .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 10))
                            legend
                            summary
                            if let n = store.note { Text(n).font(.caption).foregroundStyle(.secondary) }
                            Text("Terrain is the highest ~180 m cell under the track (dark) and within 4 NM of it (light). Obstacles within 1 NM. Clouds are METAR bases within 25 NM of the route; tops aren't reported. Freezing level estimated from surface temperature at 2 °C per 1,000 ft. Not for navigation.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding()
                    }
                    .refreshable { await store.load(app.route, force: true) }
                }
            }
            .navigationTitle("Terrain")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { AboutButton() }
                ToolbarItem(placement: .topBarTrailing) {
                    if store.loading { ProgressView() } else {
                        Button { Task { await store.load(app.route, force: true) } } label: { Image(systemName: "arrow.clockwise") }
                    }
                }
            }
            .task(id: app.route.map(\.id).joined()) { await store.load(app.route) }
        }
    }

    private var plan: RoutePlan? {
        RoutePlanner.plan(route: app.route, depElev: store.depElev, destElev: store.destElev, magVarText: nil,
                          profile: aircraft.profile, winds: winds, ifr: app.flightRules == "IFR",
                          ifrMinimum: IFRMinimumStore.shared.routeMinimum)
    }

    private var chosen: AltitudeOption? {
        guard let p = plan else { return nil }
        return p.options.first { $0.altitude == selectedAlt && $0.feasible } ?? p.best ?? p.options.first
    }

    private var cruise: Double { chosen?.altitude ?? max(store.depElev + 2500, 3500) }

    /// Climb, cruise and descent as (distance, altitude) points.
    private func flightProfile() -> [(Double, Double)] {
        let total = store.total
        guard total > 0 else { return [] }
        let climbD = min(chosen?.climb.distance ?? total * 0.15, total / 2)
        let descD = min(chosen?.descent.distance ?? total * 0.15, total - climbD)
        return [(0, store.depElev), (climbD, cruise), (total - descD, cruise), (total, store.destElev + 1000), (total, store.destElev)]
    }

    private var legend: some View {
        HStack(spacing: 14) {
            key(Color(red: 0.55, green: 0.40, blue: 0.25), "Terrain")
            key(Color(red: 0.55, green: 0.40, blue: 0.25).opacity(0.4), "±4 NM")
            key(.red, "Obstacle")
            key(Color(uiColor: AeroColor.magenta), "Flight")
            key(.cyan, "0 °C")
        }
        .font(.caption2)
    }

    private func key(_ c: Color, _ t: String) -> some View {
        HStack(spacing: 4) { RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 14, height: 8); Text(t) }
    }

    private var summary: some View {
        let highestTrack = store.track.compactMap { $0 }.max()
        let highestCorr = store.corridor.compactMap { $0 }.max()
        let tallest = store.obstacles.max { $0.amsl < $1.amsl }
        let lowestCloud = store.clouds.flatMap { c in c.layers.filter { ["BKN", "OVC"].contains($0.cover) }.map(\.baseMSL) }.min()
        let freezing = store.clouds.compactMap(\.freezingLevelMSL).min()
        let clearance = highestTrack.map { cruise - $0 }
        return VStack(alignment: .leading, spacing: 6) {
            row("Planned cruise", "\(Int(cruise).formatted()) ft MSL")
            if let h = highestTrack { row("Highest terrain under track", "\(Int(h).formatted()) ft") }
            if let h = highestCorr { row("Highest terrain within 4 NM", "\(Int(h).formatted()) ft") }
            if let t = tallest { row("Tallest obstacle within 1 NM", "\(Int(t.amsl).formatted()) ft MSL (\(Int(t.agl)) AGL \(t.kind))") }
            if let c = clearance {
                row("Cruise clearance over terrain", "\(Int(c).formatted()) ft", warn: c < 1000)
            }
            if let b = lowestCloud { row("Lowest ceiling (BKN/OVC) near route", "\(Int(b).formatted()) ft MSL", warn: b < cruise + 500 && app.flightRules == "VFR") }
            if let f = freezing { row("Est. freezing level (lowest)", "\(Int(f).formatted()) ft MSL", warn: f < cruise) }
        }
        .font(.subheadline)
    }

    private func row(_ k: String, _ v: String, warn: Bool = false) -> some View {
        HStack { Text(k); Spacer(); Text(v).bold().foregroundStyle(warn ? .orange : .primary) }
    }
}

/// iOS 16-safe "nothing here" view.
struct ContentUnavailableCompat: View {
    let title: String, message: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "mountain.2").font(.system(size: 44)).foregroundStyle(.secondary)
            Text(title).font(.title3.bold())
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(40)
    }
}

struct ProfileChart: View {
    @ObservedObject var store: TerrainProfileStore
    let flight: [(Double, Double)]
    let cruise: Double

    var body: some View {
        Canvas { ctx, size in render(&ctx, size) }
            .foregroundStyle(.white)
    }

    private func topOfChart() -> Double {
        let terrainTop: Double = store.corridor.compactMap { $0 }.max() ?? 0
        let obstacleTop: Double = store.obstacles.map(\.amsl).max() ?? 0
        let bases: [Double] = store.clouds.flatMap { c in c.layers.map(\.baseMSL) }
        let cloudTop: Double = bases.filter { $0 < cruise + 6000 }.max() ?? 0
        let top: Double = max(max(cruise, terrainTop), max(obstacleTop, cloudTop))
        return ((top + 1500) / 1000).rounded(.up) * 1000
    }

    private func render(_ ctx: inout GraphicsContext, _ size: CGSize) {
            let total: Double = max(store.total, 1)
            let yMax: Double = topOfChart()
            let left: CGFloat = 44, bottom: CGFloat = 22, top: CGFloat = 8, right: CGFloat = 8
            let w = size.width - left - right, h = size.height - top - bottom
            func x(_ d: Double) -> CGFloat { left + CGFloat(d / total) * w }
            func y(_ a: Double) -> CGFloat { top + h - CGFloat(max(a, 0) / yMax) * h }

            // Grid
            let stepFt: Double = yMax > 12000 ? 2000 : 1000
            for a in stride(from: 0.0, through: yMax, by: stepFt) {
                var p = Path(); p.move(to: CGPoint(x: left, y: y(a))); p.addLine(to: CGPoint(x: left + w, y: y(a)))
                ctx.stroke(p, with: .color(.white.opacity(0.08)), lineWidth: 1)
                ctx.draw(Text("\(Int(a / 1000))k").font(.system(size: 9)).foregroundColor(.gray), at: CGPoint(x: left - 16, y: y(a)))
            }
            // Waypoints
            for wp in store.waypoints {
                var p = Path(); p.move(to: CGPoint(x: x(wp.distance), y: top)); p.addLine(to: CGPoint(x: x(wp.distance), y: top + h))
                ctx.stroke(p, with: .color(.white.opacity(0.25)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                ctx.draw(Text(wp.name).font(.system(size: 9, weight: .bold)).foregroundColor(.white),
                         at: CGPoint(x: min(max(x(wp.distance), left + 14), left + w - 14), y: top + h + 11))
            }
            // Terrain: corridor (light) then track (dark)
            func area(_ vals: [Double?], _ color: Color) {
                guard !store.distances.isEmpty else { return }
                var p = Path()
                p.move(to: CGPoint(x: x(store.distances[0]), y: y(0)))
                for (i, d) in store.distances.enumerated() { p.addLine(to: CGPoint(x: x(d), y: y(vals[safe: i].flatMap { $0 } ?? 0))) }
                p.addLine(to: CGPoint(x: x(store.distances.last!), y: y(0)))
                p.closeSubpath()
                ctx.fill(p, with: .color(color))
            }
            let brown = Color(red: 0.55, green: 0.40, blue: 0.25)
            area(store.corridor, brown.opacity(0.4))
            area(store.track, brown)
            // Freezing level per station (dashed cyan ticks)
            for c in store.clouds where c.freezingLevelMSL != nil && c.freezingLevelMSL! < yMax {
                var p = Path(); let fy = y(c.freezingLevelMSL!)
                p.move(to: CGPoint(x: x(c.distance) - 14, y: fy)); p.addLine(to: CGPoint(x: x(c.distance) + 14, y: fy))
                ctx.stroke(p, with: .color(.cyan), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
            // Clouds
            for c in store.clouds {
                for l in c.layers where l.baseMSL < yMax {
                    let cover: Double = ["FEW": 0.25, "SCT": 0.45, "BKN": 0.7, "OVC": 0.9][l.cover] ?? 0.5
                    let rect = CGRect(x: x(c.distance) - 18, y: y(l.baseMSL + 700), width: 36, height: max(y(l.baseMSL) - y(l.baseMSL + 700), 6))
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(.white.opacity(cover)))
                    ctx.draw(Text("\(l.cover) \(Int(l.baseMSL / 100))").font(.system(size: 8, weight: .bold)).foregroundColor(.black),
                             at: CGPoint(x: rect.midX, y: rect.midY))
                    let above = c.freezingLevelMSL.map { l.baseMSL + 700 > $0 } ?? false
                    var sym: [(String, Color)] = []
                    if c.convective { sym.append(("cloud.bolt.fill", .yellow)) }
                    if c.rain { sym.append(("cloud.rain.fill", .cyan)) }
                    if c.snow { sym.append(("snowflake", .white)) }
                    if c.freezing || (above && l.cover != "FEW") { sym.append(("thermometer.snowflake", Color(red: 0.6, green: 0.8, blue: 1))) }   // icing risk
                    for (k, s) in sym.enumerated() {
                        var img = ctx.resolve(Image(systemName: s.0))
                        img.shading = .color(s.1)
                        ctx.draw(img, in: CGRect(x: rect.maxX + 1 + CGFloat(k) * 12, y: rect.minY - 2, width: 11, height: 11))
                    }
                }
                ctx.draw(Text(c.station).font(.system(size: 7)).foregroundColor(.gray), at: CGPoint(x: x(c.distance), y: top + 6))
            }
            // Obstacles
            for o in store.obstacles {
                var p = Path(); p.move(to: CGPoint(x: x(o.distance), y: y(o.amsl - o.agl))); p.addLine(to: CGPoint(x: x(o.distance), y: y(o.amsl)))
                ctx.stroke(p, with: .color(.red), lineWidth: 1.5)
                ctx.fill(Path(ellipseIn: CGRect(x: x(o.distance) - 2, y: y(o.amsl) - 2, width: 4, height: 4)), with: .color(.red))
            }
            // Flight path
            if flight.count >= 2 {
                var p = Path(); p.move(to: CGPoint(x: x(flight[0].0), y: y(flight[0].1)))
                for f in flight.dropFirst() { p.addLine(to: CGPoint(x: x(f.0), y: y(f.1))) }
                ctx.stroke(p, with: .color(Color(uiColor: AeroColor.magenta)), lineWidth: 2.5)
                ctx.draw(Text("\(Int(cruise).formatted()) ft").font(.system(size: 10, weight: .heavy)).foregroundColor(Color(uiColor: AeroColor.magenta)),
                         at: CGPoint(x: x(store.total / 2), y: y(cruise) - 9))
            }
            ctx.draw(Text(String(format: "%.0f NM", store.total)).font(.system(size: 9)).foregroundColor(.gray), at: CGPoint(x: left + w - 18, y: top + 6))
    }
}

/// Gear that opens About as a sheet (About is no longer a tab).
struct AboutButton: View {
    @ObservedObject private var app = AppState.shared
    var body: some View {
        Button { app.showAbout = true } label: { Image(systemName: "gearshape") }
            .accessibilityLabel("About and settings")
    }
}
