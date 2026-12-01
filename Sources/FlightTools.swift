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
    /// The base map the route is drawn on; its color comes from About → Route line colors.
    static var layer: ChartLayer = .vfr
    static var onChart: Bool { ![ChartLayer.satellite, .street].contains(layer) }
    /// Changes when the map or its route color changes (forces a redraw).
    static var styleKey: String { "\(layer.rawValue)-\(RouteColors.hex(for: layer))" }
}

/// Route line color per base map, set in About. Defaults: off-white on imagery, cyan on charts.
enum RouteColors {
    static let layers: [ChartLayer] = [.satellite, .street, .vfr, .tac, .topo, .ifrLow, .ifrHigh]
    static func defaultHex(_ l: ChartLayer) -> String { [.satellite, .street].contains(l) ? "F2F0E0" : "00E5FF" }
    static func hex(for l: ChartLayer) -> String { UserDefaults.standard.string(forKey: "routeColor.\(l.rawValue)") ?? defaultHex(l) }
    static func set(_ hex: String?, for l: ChartLayer) { UserDefaults.standard.set(hex, forKey: "routeColor.\(l.rawValue)") }
    static func color(for l: ChartLayer) -> UIColor { UIColor(hex: hex(for: l)) }

    /// Dark edge under light colors, light edge under dark ones, so the line stands out on any chart.
    static func edge(for c: UIColor) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return 0.299 * r + 0.587 * g + 0.114 * b > 0.5 ? UIColor(white: 0.05, alpha: 1) : .white
    }
}

extension UIColor {
    convenience init(hex: String) {
        let v = UInt64(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0xFFFFFF
        self.init(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
    var hex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "%02X%02X%02X", Int(max(0, min(1, r)) * 255), Int(max(0, min(1, g)) * 255), Int(max(0, min(1, b)) * 255))
    }
}

struct RouteColorsView: View {
    @State private var version = 0
    var body: some View {
        List {
            Section {
                ForEach(RouteColors.layers) { l in
                    ColorPicker(selection: Binding(get: { Color(uiColor: RouteColors.color(for: l)) },
                                                   set: { RouteColors.set(UIColor($0).hex, for: l); version += 1; AppState.shared.mapFocusToken += 0 }),
                                supportsOpacity: false) {
                        HStack {
                            Label(l.title, systemImage: l.icon)
                            Spacer()
                            RoundedRectangle(cornerRadius: 2).fill(Color(uiColor: RouteColors.color(for: l)))
                                .frame(width: 34, height: 6)
                                .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color(uiColor: RouteColors.edge(for: RouteColors.color(for: l))), lineWidth: 1.5))
                        }
                    }
                }
            } footer: {
                Text("The route line uses the color for the map underneath, with a dark or light edge added automatically for contrast. Defaults: off-white on satellite and street, cyan on charts.")
            }
            Section {
                Button("Reset to defaults") { for l in RouteColors.layers { RouteColors.set(nil, for: l) }; version += 1 }
            }
        }
        .id(version)
        .navigationTitle("Route line colors")
        .navigationBarTitleDisplayMode(.inline)
    }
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
    /// One altitude setting for the whole map: the Terrain section's "Use GPS altitude" and its
    /// reference altitude (−/+ 500 ft). Off = a "pretend" altitude; position stays GPS, or the map center.
    var useGPSAltitude: Bool {
        get { UserDefaults.standard.bool(forKey: "terrainUseGPS") }
        set { UserDefaults.standard.set(newValue, forKey: "terrainUseGPS"); objectWillChange.send(); recompute() }
    }
    var manualAltitudeFt: Double {
        get { let v = UserDefaults.standard.double(forKey: "terrainRefAlt"); return v > 0 ? v : 3500 }
        set { UserDefaults.standard.set(newValue, forKey: "terrainRefAlt"); objectWillChange.send(); recompute() }
    }
    func settingsChanged() { objectWillChange.send(); recompute() }
    var mapCenter: CLLocationCoordinate2D?
    private var lastLoc: CLLocation?
    private func recompute() { update(lastLoc, force: true) }
    @Published private(set) var info: String?
    @Published private(set) var version = 0
    private var last = Date.distantPast
    private var working = false
    private var pending = false

    /// Recompute from position, GPS altitude, winds at that altitude, terrain and the aircraft's best glide.
    func update(_ newLoc: CLLocation?, force: Bool = false) {
        if newLoc != nil { lastLoc = newLoc }
        guard enabled else { return }
        let altFt: Double
        let position: CLLocationCoordinate2D
        if useGPSAltitude {
            guard let loc = newLoc ?? lastLoc, loc.verticalAccuracy >= 0 else {
                info = "Waiting for a GPS altitude… (or turn GPS ALT off and set one)"
                return
            }
            altFt = loc.altitude * 3.28084
            position = loc.coordinate
        } else {
            guard let c = (newLoc ?? lastLoc)?.coordinate ?? mapCenter else { info = "No position yet"; return }
            altFt = manualAltitudeFt
            position = c
        }
        if working { if force { pending = true }; return }
        guard force || Date().timeIntervalSince(last) > 3 else { return }
        last = Date()
        working = true
        let p = AircraftStore.shared.profile
        let loc = CLLocation(coordinate: position, altitude: altFt / 3.28084, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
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
                if s.pending { s.pending = false; s.update(nil, force: true) }
                guard s.enabled else { return }
                s.ring = r.ring
                s.version += 1
                var t = String(format: "Glide from %.0f ft MSL%@ · best glide %.0f KIAS, %.0f:1", altFt, s.useGPSAltitude ? " (GPS)" : " (set)", p.bestGlideKIAS, p.glideRatio)
                if r.maxNM < 0.3 {
                    t = String(format: "At %.0f ft you're at or near the ground here, so there's no glide ring. ", altFt)
                      + (s.useGPSAltitude ? "Turn off GPS altitude and set one with −/+ to explore." : "Raise the altitude with +.")
                }
                t += wind.map { String(format: " · wind %03.0f°/%.0f kt", $0.dir, $0.spd) } ?? " · no wind data (still air)"
                if r.terrainMissing { t += " · terrain not downloaded here: sea level assumed" }
                s.info = t
            }
        }
    }

    /// Fly outward every 5° until the glide path meets the terrain (or 80 NM).
    nonisolated static func compute(center: CLLocationCoordinate2D, altitudeFt: Double, glideKIAS: Double, ratio: Double,
                                    wind: (dir: Double, spd: Double)?) -> (ring: [CLLocationCoordinate2D], terrainMissing: Bool, maxNM: Double) {
        var ring: [CLLocationCoordinate2D] = []
        var missing = false
        var maxNM = 0.0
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
            maxNM = max(maxNM, d)
            ring.append(p)
        }
        return (ring, missing, maxNM)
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
    var forecast = false          // from a TAF group valid at the ETA (otherwise the current METAR)
}

/// A minimum-altitude line on the profile (MSA near an airport, MEA/MOCA on airway legs, OROCA per 1° cell).
struct AltSegment: Identifiable {
    let id = UUID()
    let kind: String          // MSA, MEA, MOCA, OROCA
    let start, end: Double    // NM along the route
    let altitude: Double
    let label: String
    static func color(_ k: String) -> Color {
        switch k {
        case "MSA": return .green
        case "MEA": return Color(red: 0.35, green: 0.65, blue: 1)
        case "MOCA": return Color(red: 0.8, green: 0.5, blue: 1)
        default: return .orange
        }
    }
}

/// A slice of airspace along the route (floor to ceiling, ft MSL). Solid where the route is inside its
/// lateral boundary (flying through, under or over it); dashed where it's only beside the route.
struct ProfileAirspace: Identifiable {
    let id = UUID()
    let cls, name: String            // cls: B, C, D, or special use type P, R, W, MOA
    var special = false
    var ident = ""
    var item: AirspaceItem? = nil
    var color: UIColor { special ? AeroColor.special(cls) : AeroColor.airspace(cls) }
    var shortName: String {
        guard special else { return ident.isEmpty ? cls : "\(ident) \(cls)" }
        let n = name.uppercased().replacingOccurrences(of: " MOA", with: "")
        return cls == "MOA" ? "\(n) MOA" : n
    }
    let start, end: Double
    let floor, ceiling: Double
    var solid = true
    /// Beside the route: closest lateral distance (NM) and side ("L"/"R").
    var lateral: (nm: Double, side: String)? = nil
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
    @Published private(set) var segments: [AltSegment] = []
    @Published private(set) var airspace: [ProfileAirspace] = []
    private(set) var legGeometry: [RouteGeometry.Leg] = []
    @Published private(set) var total = 0.0
    @Published private(set) var loading = false
    @Published private(set) var note: String?
    @Published var depElev = 0.0
    @Published var destElev = 0.0
    /// Model freezing level (GFS via Open-Meteo) at points along the route at your ETA: (NM, ft MSL).
    @Published private(set) var freezingLine: [(Double, Double)] = []
    /// Where the cloud data came from ("current METARs" or "TAFs at your ETA").
    @Published private(set) var weatherSource = ""
    private var key = ""
    private var departure = Date()
    private var nmPerMinute = 100.0 / 60

    /// Clock time you pass a point `d` NM along the route.
    func eta(_ d: Double) -> Date { departure.addingTimeInterval(d / max(nmPerMinute, 0.3) * 60) }

    /// Position `d` NM along the route.
    func coordinate(at d: Double) -> CLLocationCoordinate2D? {
        guard let l = legGeometry.first(where: { d <= $0.start + $0.length + 0.001 }) ?? legGeometry.last else { return nil }
        return RouteGeometry.point(l, t: l.length > 0 ? min(max((d - l.start) / l.length, 0), 1) : 0)
    }

    /// Departure time and en-route minutes from the planner (cheap; no reload).
    func setTiming(departure: Date, minutes: Double?) {
        self.departure = departure
        if let m = minutes, m > 0, total > 0 { nmPerMinute = total / m }
    }

    func load(_ route: [NASRIndexEntry], force: Bool = false) async {
        let pts = route.compactMap(\.coordinate)
        let k = route.map { "\($0.id)\($0.lat ?? 0)" }.joined(separator: "|") + "@\(Int(departure.timeIntervalSince1970 / 900))"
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
        legGeometry = legs
        segments = Self.minimumSegments(route: route, legs: legs, samples: samples)
        let classes = AeroStore.shared.airspace, specials = AeroStore.shared.special, terr = track
        airspace = await Task.detached(priority: .userInitiated) {
            Self.airspaceSlices(samples: samples, terrain: terr, classes: classes, specials: specials)
        }.value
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

        // Clouds: current METARs for a departure now, TAF groups valid at your ETA for a later departure.
        clouds = []
        weatherSource = ""
        freezingLine = []
        let la0 = pts.map(\.latitude).min()! - 0.45, la1 = pts.map(\.latitude).max()! + 0.45
        let lo0 = pts.map(\.longitude).min()! - 0.6, lo1 = pts.map(\.longitude).max()! + 0.6
        let box = String(format: "%.3f,%.3f,%.3f,%.3f", la0, lo0, la1, lo1)
        func place(_ c: CLLocationCoordinate2D) -> (off: Double, along: Double)? {
            var best: (Double, Double)? = nil
            for l in legs {
                let off = IFRMinimumStore.distanceToLegNM(c, l.a, l.b)
                let along = min(l.length, max(0, RouteGeometry.nm(l.a, c) * cos((RoutePlanner.bearing(l.a, c) - l.course) * .pi / 180)))
                if off < (best?.0 ?? .infinity) { best = (off, l.start + along) }
            }
            return best.map { (off: $0.0, along: $0.1) }
        }
        let future = departure.timeIntervalSinceNow > 45 * 60
        if NetGate.allows(.metar) && future {
            if let tafs = await Self.fetchTAFs(bbox: box) {
                var out: [ProfileCloud] = []
                for t in tafs {
                    guard let b = place(t.coord), b.off <= 25 else { continue }
                    let when = eta(b.along)
                    guard let g = t.groups(at: when) else { continue }
                    let wx = g.wx.uppercased()
                    out.append(ProfileCloud(station: t.id, distance: b.along, offTrack: b.off,
                                            layers: g.layers.map { (cover: $0.0, baseMSL: t.elevFt + $0.1) },
                                            rain: wx.contains("RA") || wx.contains("DZ") || wx.contains("SH"),
                                            snow: wx.contains("SN") || wx.contains("PL") || wx.contains("GS"),
                                            convective: wx.contains("TS") || g.cb,
                                            freezing: wx.contains("FZ"),
                                            freezingLevelMSL: nil, forecast: true))
                }
                clouds = out.sorted { $0.distance < $1.distance }
                let f = DateFormatter(); f.dateFormat = "EEE h:mm a"
                weatherSource = out.isEmpty ? "No TAF covers your ETA along the route (TAFs reach about 24–30 h ahead)."
                                            : "Clouds are TAF forecasts for when you pass each station (departing \(f.string(from: departure)))."
            }
        } else if NetGate.allows(.metar) {
            if let ms = try? await MetarService.fetch(query: [URLQueryItem(name: "bbox", value: box)]) {
                var out: [ProfileCloud] = []
                for m in ms {
                    guard let la = m.lat, let lo = m.lon, let b = place(CLLocationCoordinate2D(latitude: la, longitude: lo)), b.off <= 25 else { continue }
                    let elevFt = (m.elev?.number ?? 0) * 3.28084
                    let layers = (m.clouds ?? []).compactMap { cl -> (String, Double)? in
                        guard let cov = cl.cover, ["FEW", "SCT", "BKN", "OVC", "OVX", "VV"].contains(cov), let base = cl.base?.number else { return nil }
                        return (cov == "VV" || cov == "OVX" ? "OVC" : cov, elevFt + base)
                    }
                    let wx = (m.wxString ?? "").uppercased()
                    let raw = (m.rawOb ?? "").uppercased()
                    let temp = m.temp?.number
                    out.append(ProfileCloud(station: m.icaoId, distance: b.along, offTrack: b.off, layers: layers.map { (cover: $0.0, baseMSL: $0.1) },
                                            rain: wx.contains("RA") || wx.contains("DZ") || wx.contains("SH"),
                                            snow: wx.contains("SN") || wx.contains("PL") || wx.contains("GS"),
                                            convective: wx.contains("TS") || raw.contains("CB") || raw.contains("TCU"),
                                            freezing: wx.contains("FZ"),
                                            freezingLevelMSL: temp.map { elevFt + max($0, 0) / 2 * 1000 }))
                }
                clouds = out.sorted { $0.distance < $1.distance }
                weatherSource = "Clouds are current METARs within 25 NM of the route."
            }
        }
        // Model freezing level along the route at your ETA.
        if NetGate.allows(.winds) {
            let n = max(2, min(10, Int(total / 15) + 2))
            let ds = (0..<n).map { total * Double($0) / Double(n - 1) }
            let cs = ds.compactMap { coordinate(at: $0) }
            if cs.count == ds.count, let fl = await Self.freezingLevels(cs, at: ds.map { eta($0) }) {
                freezingLine = zip(ds, fl).compactMap { d, v in v.map { (d, $0) } }
            }
        }
        note = notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    /// MSA within each airport's MSA radius, MEA/MOCA on airway legs, OROCA per 1° cell crossed.
    static func minimumSegments(route: [NASRIndexEntry], legs: [RouteGeometry.Leg],
                                samples: [(Double, RouteGeometry.Leg, Double)]) -> [AltSegment] {
        let aero = AeroStore.shared
        var out: [AltSegment] = []
        // MEA / MOCA
        for (i, l) in legs.enumerated() where i + 1 < route.count {
            let a = route[i], b = route[i + 1]
            if let aw = aero.airwayMEA(a, b) {
                if let m = aw.mea { out.append(AltSegment(kind: "MEA", start: l.start, end: l.start + l.length, altitude: Double(m), label: "\(aw.airway) MEA \(m)")) }
                if let mo = aero.airwayMOCA(a, b) { out.append(AltSegment(kind: "MOCA", start: l.start, end: l.start + l.length, altitude: Double(mo), label: "MOCA \(mo)")) }
            }
        }
        // OROCA: runs of equal value along the samples
        var run: (Double, Double, Int)?
        for (d, l, t) in samples {
            let v = aero.orocaFeet(at: RouteGeometry.point(l, t: t))
            if let v, let r = run, r.2 == v { run = (r.0, d, v); continue }
            if let r = run { out.append(AltSegment(kind: "OROCA", start: r.0, end: r.1, altitude: Double(r.2), label: "OROCA \(r.2)")) }
            run = v.map { (d, d, $0) }
        }
        if let r = run { out.append(AltSegment(kind: "OROCA", start: r.0, end: r.1, altitude: Double(r.2), label: "OROCA \(r.2)")) }
        // MSA for each airport on the route, within its radius
        for apt in route where apt.isAirport {
            guard let m = aero.msaFor(apt) else { continue }
            let mv = Double(aero.magVar(near: m.coordinate) ?? 0)
            let radius = Double(m.sectors.map(\.radius).max() ?? 25)
            var cur: (Double, Double, Int)?
            for (d, l, t) in samples {
                let p = RouteGeometry.point(l, t: t)
                guard RouteGeometry.nm(p, m.coordinate) <= radius else {
                    if let c = cur { out.append(AltSegment(kind: "MSA", start: c.0, end: c.1, altitude: Double(c.2), label: "\(apt.id) MSA \(c.2)")); cur = nil }
                    continue
                }
                let toCenter = (RoutePlanner.bearing(p, m.coordinate) + mv + 360).truncatingRemainder(dividingBy: 360)
                guard let alt = m.altitude(bearingToCenter: toCenter) else { continue }
                if let c = cur, c.2 == alt { cur = (c.0, d, alt) } else {
                    if let c = cur { out.append(AltSegment(kind: "MSA", start: c.0, end: c.1, altitude: Double(c.2), label: "\(apt.id) MSA \(c.2)")) }
                    cur = (d, d, alt)
                }
            }
            if let c = cur { out.append(AltSegment(kind: "MSA", start: c.0, end: c.1, altitude: Double(c.2), label: "\(apt.id) MSA \(c.2)")) }
        }
        return out
    }

    /// Airspace along the route: each B/C/D section and special use area (P, R, W, MOA, D) the route is inside
    /// laterally (solid: you fly through, under or over it) or within 8 NM of (dashed, with distance and side).
    /// Class A, E and G are left out.
    nonisolated static func airspaceSlices(samples: [(Double, RouteGeometry.Leg, Double)], terrain: [Double?],
                                           classes: [ClassAirspace], specials: [SpecialAirspace]) -> [ProfileAirspace] {
        guard !samples.isEmpty else { return [] }
        let offsets: [Double] = [-1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8, 8]
        let track = samples.map { RouteGeometry.point($0.1, t: $0.2) }
        let side = samples.map { s in offsets.map { RouteGeometry.point(s.1, t: s.2, offset: $0) } }
        var rects: [MKMapRect] = []
        var box = MKMapRect.null
        for i in samples.indices {
            var r = MKMapRect(origin: MKMapPoint(track[i]), size: MKMapSize(width: 1, height: 1))
            for p in side[i] { r = r.union(MKMapRect(origin: MKMapPoint(p), size: MKMapSize(width: 1, height: 1))) }
            rects.append(r)
            box = box.union(r)
        }
        /// Per sample: 0 outside, 1 beside (with signed offset), 2 inside.
        func states(_ rings: [[CLLocationCoordinate2D]], _ bbox: MKMapRect) -> [(Int, Double)] {
            samples.indices.map { i in
                guard bbox.intersects(rects[i]) else { return (0, 0) }
                if bbox.contains(MKMapPoint(track[i])) && AeroStore.inside(track[i], rings: rings) { return (2, 0) }
                for (k, p) in side[i].enumerated() where bbox.contains(MKMapPoint(p)) && AeroStore.inside(p, rings: rings) {
                    return (1, offsets[k])
                }
                return (0, 0)
            }
        }
        /// Runs of equal state (1 or 2): (first, last, closest signed offset).
        func runs(_ st: [(Int, Double)]) -> [(Int, Int, Bool, Double)] {
            var out: [(Int, Int, Bool, Double)] = []
            var i = 0
            while i < st.count {
                guard st[i].0 > 0 else { i += 1; continue }
                let kind = st[i].0
                var j = i, best = st[i].1
                while j + 1 < st.count && st[j + 1].0 == kind {
                    j += 1
                    if abs(st[j].1) < abs(best) { best = st[j].1 }
                }
                out.append((i, j, kind == 2, best))
                i = j + 1
            }
            return out
        }
        func ft(_ s: String) -> Double? {
            let u = s.uppercased()
            if u.contains("SFC") { return 0 }
            return Double(u.filter(\.isNumber)).map { u.hasPrefix("FL") ? $0 * 100 : $0 }
        }
        // Extend each run half a sample so neighbouring solid/dashed pieces meet.
        func span(_ s: Int, _ e: Int) -> (Double, Double) {
            let a = s > 0 ? (samples[s - 1].0 + samples[s].0) / 2 : samples[s].0
            let b = e + 1 < samples.count ? (samples[e].0 + samples[e + 1].0) / 2 : samples[e].0
            return (a, b)
        }
        var out: [ProfileAirspace] = []
        for a in classes where ["B", "C", "D"].contains(a.cls) && a.bbox.intersects(box) {
            guard let lo = ft(a.lower), let hi = ft(a.upper), hi > lo else { continue }
            for (s, e, solid, off) in runs(states(a.rings, a.bbox)) {
                let (d0, d1) = span(s, e)
                out.append(ProfileAirspace(cls: a.cls, name: a.name, ident: a.ident, item: .cls(a), start: d0, end: d1,
                                           floor: lo, ceiling: hi, solid: solid,
                                           lateral: solid ? nil : (abs(off), off < 0 ? "L" : "R")))
            }
        }
        for a in specials where ["P", "R", "W", "MOA", "D"].contains(a.type) && a.bbox.intersects(box) {
            for (s, e, solid, off) in runs(states(a.rings, a.bbox)) {
                // AGL limits sit above the highest terrain under this stretch; UNL is drawn off the top.
                let ground = (s...e).compactMap { terrain[safe: $0] ?? nil }.max() ?? 0
                func alt(_ v: String) -> Double? {
                    let u = v.uppercased()
                    if u.contains("SFC") { return 0 }
                    if u.hasPrefix("UNL") { return 99_999 }
                    guard let n = Double(u.filter(\.isNumber)) else { return nil }
                    if u.hasPrefix("FL") { return n * 100 }
                    return u.contains("AGL") ? ground + n : n
                }
                guard let lo = alt(a.lower), let hi = alt(a.upper), hi > lo else { continue }
                let (d0, d1) = span(s, e)
                out.append(ProfileAirspace(cls: a.type, name: a.name, special: true, item: .sua(a), start: d0, end: d1,
                                           floor: lo, ceiling: hi, solid: solid,
                                           lateral: solid ? nil : (abs(off), off < 0 ? "L" : "R")))
            }
        }
        return out
    }

    /// Open-Meteo GFS freezing level (ft MSL) at each point for its time; nil entries where missing.
    static func freezingLevels(_ pts: [CLLocationCoordinate2D], at times: [Date]) async -> [Double?]? {
        var comps = URLComponents(string: "https://api.open-meteo.com/v1/gfs")!
        let days = min(16, max(2, Int((times.last ?? Date()).timeIntervalSinceNow / 86400) + 2))
        comps.queryItems = [URLQueryItem(name: "latitude", value: pts.map { String(format: "%.3f", $0.latitude) }.joined(separator: ",")),
                            URLQueryItem(name: "longitude", value: pts.map { String(format: "%.3f", $0.longitude) }.joined(separator: ",")),
                            URLQueryItem(name: "hourly", value: "freezing_level_height"),
                            URLQueryItem(name: "timezone", value: "GMT"),
                            URLQueryItem(name: "timeformat", value: "unixtime"),
                            URLQueryItem(name: "forecast_days", value: String(days))]
        guard let url = comps.url, let (d, r) = try? await URLSession.shared.data(from: url),
              (r as? HTTPURLResponse)?.statusCode == 200, let json = try? JSONSerialization.jsonObject(with: d) else { return nil }
        let blocks: [[String: Any]] = (json as? [[String: Any]]) ?? [(json as? [String: Any]) ?? [:]]
        var out: [Double?] = []
        for (i, b) in blocks.enumerated() where i < times.count {
            guard let h = b["hourly"] as? [String: Any], let ts = h["time"] as? [Double], let v = h["freezing_level_height"] as? [Any],
                  !ts.isEmpty else { out.append(nil); continue }
            let target = times[i].timeIntervalSince1970
            let k = ts.indices.min { abs(ts[$0] - target) < abs(ts[$1] - target) }!
            out.append(k < v.count ? (v[k] as? NSNumber).map { $0.doubleValue * 3.28084 } : nil)
        }
        return out.count == times.count ? out : nil
    }

    struct TAF {
        let id: String, coord: CLLocationCoordinate2D, elevFt: Double
        struct Group { let from, to: Double; let change: String; let layers: [(String, Double)]; let wx: String; let cb: Bool }
        let groups: [Group]
        /// The prevailing group at a time, with TEMPO/PROB weather added in.
        func groups(at date: Date) -> (layers: [(String, Double)], wx: String, cb: Bool)? {
            let t = date.timeIntervalSince1970
            let covering = groups.filter { $0.from <= t && t < $0.to }
            guard let base = covering.last(where: { !["TEMPO", "PROB"].contains($0.change) }) else { return nil }
            let temp = covering.filter { ["TEMPO", "PROB"].contains($0.change) }
            return (base.layers, ([base.wx] + temp.map(\.wx)).joined(separator: " "), base.cb || temp.contains(where: \.cb))
        }
    }

    static func fetchTAFs(bbox: String) async -> [TAF]? {
        var comps = URLComponents(string: "https://aviationweather.gov/api/data/taf")!
        comps.queryItems = [URLQueryItem(name: "bbox", value: bbox), URLQueryItem(name: "format", value: "json")]
        var req = URLRequest(url: comps.url!)
        req.setValue("METARs-iOS/1.0", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return nil }
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap { Double($0.filter { "0123456789.".contains($0) }) } }
        var seen = Set<String>()
        return arr.compactMap { o -> TAF? in
            guard let id = o["icaoId"] as? String, let la = num(o["lat"]), let lo = num(o["lon"]), seen.insert(id).inserted,
                  let fc = o["fcsts"] as? [[String: Any]] else { return nil }
            let groups = fc.compactMap { g -> TAF.Group? in
                guard let a = num(g["timeFrom"]), let b = num(g["timeTo"]) else { return nil }
                var layers: [(String, Double)] = []
                var cb = false
                for c in (g["clouds"] as? [[String: Any]]) ?? [] {
                    guard let cov = c["cover"] as? String, let base = num(c["base"]), ["FEW", "SCT", "BKN", "OVC", "OVX"].contains(cov) else { continue }
                    layers.append((cov == "OVX" ? "OVC" : cov, base))
                    if let ty = c["type"] as? String, ty == "CB" || ty == "TCU" { cb = true }
                }
                if let vv = num(g["vertVis"]) { layers.append(("OVC", vv)) }
                var change = ((g["fcstChange"] as? String) ?? "").uppercased()
                if num(g["probability"]) != nil && change != "TEMPO" { change = "PROB" }
                return TAF.Group(from: a, to: b, change: change.hasPrefix("PROB") ? "PROB" : change, layers: layers,
                                 wx: (g["wxString"] as? String) ?? "", cb: cb)
            }
            return TAF(id: id, coord: .init(latitude: la, longitude: lo), elevFt: (num(o["elev"]) ?? 0) * 3.28084, groups: groups)
        }
    }

    /// Along-track distance and off-track distance (NM) of a position on the route.
    func project(_ c: CLLocationCoordinate2D) -> (along: Double, off: Double)? {
        var best: (Double, Double)?
        for l in legGeometry {
            let off = IFRMinimumStore.distanceToLegNM(c, l.a, l.b)
            let along = min(l.length, max(0, RouteGeometry.nm(l.a, c) * cos((RoutePlanner.bearing(l.a, c) - l.course) * .pi / 180)))
            if off < (best?.1 ?? .infinity) { best = (l.start + along, off) }
        }
        return best.map { (along: $0.0, off: $0.1) }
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

/// Sun position (NOAA approximation, ~0.1°) for daylight shading on the terrain profile.
enum Solar {
    nonisolated static func elevation(_ date: Date, _ c: CLLocationCoordinate2D) -> Double {
        let n = date.timeIntervalSince1970 / 86400 + 2440587.5 - 2451545.0
        let rad = Double.pi / 180
        let L = (280.460 + 0.9856474 * n).truncatingRemainder(dividingBy: 360)
        let g = (357.528 + 0.9856003 * n).truncatingRemainder(dividingBy: 360) * rad
        let lambda = (L + 1.915 * sin(g) + 0.020 * sin(2 * g)) * rad
        let eps = (23.439 - 0.0000004 * n) * rad
        let ra = atan2(cos(eps) * sin(lambda), cos(lambda)) / rad
        let dec = asin(sin(eps) * sin(lambda))
        let gmst = (18.697374558 + 24.06570982441908 * n).truncatingRemainder(dividingBy: 24) * 15
        let ha = (gmst + c.longitude - ra) * rad
        let lat = c.latitude * rad
        return asin(sin(lat) * sin(dec) + cos(lat) * cos(dec) * cos(ha)) / rad
    }
}

/// "Now" or a chosen departure time for the route; reloads winds and the terrain profile's weather.
struct DepartureTimeRow: View {
    @ObservedObject private var app = AppState.shared

    static func clock(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "EEE h:mm a"
        return f.string(from: d)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { app.departureTime != nil },
                                 set: { app.departureTime = $0 ? Self.nextQuarterHour() : nil; refresh() })) {
                Label(app.departureTime == nil ? "Depart now" : "Departure time", systemImage: "clock")
            }
            if app.departureTime != nil {
                DatePicker("Depart", selection: Binding(get: { app.departureTime ?? Date() },
                                                        set: { app.departureTime = $0; refresh() }),
                           in: Date().addingTimeInterval(-3600)...Date().addingTimeInterval(10 * 86400))
                if app.departureTime.map({ $0 < Date().addingTimeInterval(-3600) }) ?? false {
                    Text("That time has passed; planning with now.").font(.caption).foregroundStyle(.orange)
                }
            }
            Text(app.departureTime == nil ? "Winds, clouds and daylight are planned for leaving now."
                 : "Winds aloft, TAF clouds, freezing level and daylight are planned for this departure.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    static func nextQuarterHour() -> Date {
        let t = Date().addingTimeInterval(3600).timeIntervalSince1970
        return Date(timeIntervalSince1970: (t / 900).rounded(.up) * 900)
    }

    private func refresh() {
        let route = app.route
        Task {
            await WindsStore.shared.load(points: RoutePlanner.samplePoints(route), force: true)
        }
    }
}

/// Plot geometry shared by drawing and tap hit-testing.
struct ProfileLayout {
    let size: CGSize
    let lo: Double, span: Double, yMax: Double
    let left: CGFloat = 46, bottom: CGFloat = 48, top: CGFloat = 16, right: CGFloat = 10
    var w: CGFloat { size.width - left - right }
    var h: CGFloat { size.height - top - bottom }
    func x(_ d: Double) -> CGFloat { left + CGFloat((d - lo) / span) * w }
    func y(_ a: Double) -> CGFloat { top + h - CGFloat(max(a, 0) / yMax) * h }
    func rect(_ a: ProfileAirspace) -> CGRect {
        let topY = a.ceiling >= 99_999 ? top - 4 : y(a.ceiling)
        return CGRect(x: x(a.start), y: topY, width: max(x(a.end) - x(a.start), 2), height: y(a.floor) - topY)
    }
}

struct SunEvent: Identifiable {
    let id = UUID()
    let distance: Double
    let title: String
    let time: Date
    let color: Color
    var label: String { "\(title) \(DepartureTimeRow.clock(time))" }
}

struct TerrainProfileView: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var store = TerrainProfileStore.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @ObservedObject private var winds = WindsStore.shared
    @ObservedObject private var tracker = LocationTracker.shared
    @ObservedObject private var glide = GlideRingStore.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @AppStorage("routeAltitude") private var selectedAlt = 0.0
    @AppStorage("profileLines") private var linesRaw = "MSA,MEA,MOCA,OROCA"
    @AppStorage("profileAirspace") private var showAirspace = true
    @AppStorage("profileClouds") private var showClouds = true
    @AppStorage("profilePrecip") private var showPrecip = true
    @AppStorage("profileFreezing") private var showFreezing = true
    @AppStorage("profileDaylight") private var showDaylight = true
    @State private var zoom: Double = 1
    @State private var lastZoom: Double = 1
    @State private var center: Double?
    @State private var lastCenter: Double?
    @State private var radial: AeroTarget?
    @State private var sheet: ProfileSheet?
    @State private var selectedAirport: NASRIndexEntry?

    enum ProfileSheet: Identifiable {
        case info(AeroTarget), airspace(AeroTarget), weather(AeroTarget), items([AirspaceItem])
        var id: String {
            switch self {
            case .items(let i): return "x" + i.map(\.id).joined(separator: ",")
            case .info(let t): return "i\(t.id)"
            case .airspace(let t): return "a\(t.id)"
            case .weather(let t): return "w\(t.id)"
            }
        }
    }

    private var lines: Set<String> { Set(linesRaw.split(separator: ",").map(String.init)) }
    /// MEA/MOCA only matter on airways (IFR); MSA and OROCA are useful either way.
    private var availableLines: [String] { app.flightRules == "IFR" ? ["MSA", "MEA", "MOCA", "OROCA"] : ["MSA", "OROCA"] }

    private var window: ClosedRange<Double> {
        let total = max(store.total, 0.1)
        let span = total / max(zoom, 1)
        let c = min(max(center ?? total / 2, span / 2), total - span / 2)
        return (c - span / 2)...(c + span / 2)
    }

    /// Your position projected onto the route, with GPS altitude (or the glide ring's manual altitude).
    private var plane: (Double, Double)? {
        guard let loc = tracker.location, let p = store.project(loc.coordinate), p.off <= 10 else { return nil }
        let alt = glide.useGPSAltitude ? (loc.verticalAccuracy >= 0 ? loc.altitude * 3.28084 : nil) : glide.manualAltitudeFt
        return alt.map { (p.along, $0) }
    }

    private var loadKey: String {
        app.route.map(\.id).joined() + "@\(Int(app.plannedDeparture.timeIntervalSince1970 / 900))"
    }

    /// Sun elevation at ~300 points along the route at the time you pass them.
    private var sun: [(Double, Double)] {
        let total = store.total
        guard showDaylight, total > 0 else { return [] }
        return (0...300).compactMap { i -> (Double, Double)? in
            let d = total * Double(i) / 300
            guard let c = store.coordinate(at: d) else { return nil }
            return (d, Solar.elevation(store.eta(d), c))
        }
    }

    /// Sunset/sunrise, civil twilight (14 CFR 1.1 night) and sunset + 1 h (61.57 night currency) along the route.
    private func sunEvents(_ s: [(Double, Double)]) -> [SunEvent] {
        guard s.count > 1 else { return [] }
        var out: [SunEvent] = []
        func cross(_ level: Double) -> [(Double, Bool)] {          // (distance, setting)
            var r: [(Double, Bool)] = []
            for i in 1..<s.count {
                let (d0, e0) = s[i - 1], (d1, e1) = s[i]
                if (e0 - level) * (e1 - level) < 0 || (e1 == level && e0 != level) {
                    let f = (level - e0) / (e1 - e0)
                    r.append((d0 + (d1 - d0) * f, e1 < e0))
                }
            }
            return r
        }
        for (d, setting) in cross(-0.833) {
            out.append(SunEvent(distance: d, title: setting ? "Sunset" : "Sunrise", time: store.eta(d), color: .orange))
            if setting {
                let target = store.eta(d).addingTimeInterval(3600)
                if let i = s.firstIndex(where: { store.eta($0.0) >= target }) {
                    out.append(SunEvent(distance: s[i].0, title: "Sunset +1 h", time: target, color: .purple))
                }
            }
        }
        for (d, setting) in cross(-6) {
            out.append(SunEvent(distance: d, title: setting ? "Night" : "Night ends", time: store.eta(d), color: .indigo))
        }
        return out.sorted { $0.distance < $1.distance }
    }

    private func makeChart() -> ProfileChart {
        let s = sun
        return ProfileChart(store: store, flight: flightProfile(), cruise: cruise, window: window,
                            lines: lines.intersection(availableLines), plane: plane, showAirspace: showAirspace,
                            showClouds: showClouds, showPrecip: showPrecip, showFreezing: showFreezing,
                            sun: s, sunEvents: sunEvents(s))
    }

    @Environment(\.verticalSizeClass) private var verticalSize

    var body: some View {
        Group {
            if verticalSize == .compact && app.route.count >= 2 {
                // Landscape: just the chart, edge to edge, for exploring.
                interactiveChart
                    .background(Color(white: 0.06))
                    .overlay(alignment: .topTrailing) { layersMenu.padding(6).background(.ultraThinMaterial, in: Circle()).padding(4) }
                    .ignoresSafeArea(edges: [.top, .bottom])
                    .padding(.horizontal, 4)
                    .toolbar(.hidden, for: .tabBar)
                    .statusBarHidden()
            } else {
                portrait
            }
        }
        .onAppear { syncTiming() }
        .onChange(of: chosen?.minutes) { _ in syncTiming() }
        .onChange(of: app.departureTime) { _ in syncTiming() }
        .task(id: loadKey) { syncTiming(); await store.load(app.route) }
        .sheet(item: $sheet) { s in
            NavigationStack {
                Group {
                    switch s {
                    case .info(let t): AeroInfoView(target: t)
                    case .airspace(let t): AirspaceAtPointView(coordinate: t.coordinate, title: t.entry.id, airportEntry: t.entry.isAirport ? t.entry : nil)
                    case .weather(let t): StationWxView(entry: t.entry)
                    case .items(let i): AirspaceItemsView(items: i)
                    }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { sheet = nil } } }
            }
        }
        .sheet(item: $selectedAirport) { entry in
            NavigationStack {
                AirportInfoView(entry: entry, nasr: nasr, tpp: tpp)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { selectedAirport = nil } } }
            }
        }
    }

    private func syncTiming() {
        store.setTiming(departure: app.plannedDeparture, minutes: chosen?.minutes)
    }

    /// The chart with pinch/drag zoom, double-tap reset, and taps on waypoints and airspace.
    private var interactiveChart: some View {
        GeometryReader { geo in
            let chart = makeChart()
            chart
                .contentShape(Rectangle())
                .gesture(TapGesture(count: 2).exclusively(before: SpatialTapGesture()).onEnded { v in
                    switch v {
                    case .first: withAnimation { zoom = 1; lastZoom = 1; center = nil; lastCenter = nil }
                    case .second(let t): tapped(t.location, chart: chart, size: geo.size)
                    }
                })
                .simultaneousGesture(zoomPan)
                .overlay {
                    if let t = radial {
                        ZStack {
                            Color.black.opacity(0.001).contentShape(Rectangle()).onTapGesture { radial = nil }
                            RadialMenu(target: t, onAction: { handleRadial($0, t) }, onSwitch: { radial = $0 })
                                .position(x: min(max(t.point.x, 116), max(geo.size.width - 116, 116)),
                                          y: min(max(t.point.y, 116), max(geo.size.height - 116, 116)))
                        }
                    }
                }
        }
    }

    private func tapped(_ p: CGPoint, chart: ProfileChart, size: CGSize) {
        if radial != nil { radial = nil; return }
        switch chart.hit(p, size: size) {
        case .waypoint(let i):
            guard i < app.route.count else { return }
            let e = app.route[i]
            let n = e.site == "NAV" ? AeroStore.shared.navaid(e.id, near: e.coordinate) : nil
            let f = e.site == "FIX" ? AeroStore.shared.fix(e.id, near: e.coordinate) : nil
            radial = AeroTarget(entry: e, navaid: n, fix: f, point: p, routeIndex: i)
        case .airspace(let items):
            sheet = .items(items)
        case nil:
            break
        }
    }

    private func handleRadial(_ a: RadialAction, _ t: AeroTarget) {
        radial = nil
        switch a {
        case .direct: app.directTo(t.entry, from: nil)
        case .info: if t.entry.isAirport { selectedAirport = t.entry } else { sheet = .info(t) }
        case .airspace: sheet = .airspace(t)
        case .weather: sheet = .weather(t)
        case .route:
            if let i = t.routeIndex, i < app.route.count { app.route.remove(at: i) } else { app.addToRoute(t.entry) }
        case .waypoint:
            let w = UserWaypointStore.shared
            _ = w.add(t.coordinate, name: w.nextName())
        }
    }

    private var layersMenu: some View {
        Menu {
            Toggle(isOn: $showAirspace) { Label("Airspace", systemImage: "square.stack.3d.up") }
            Toggle(isOn: $showClouds) { Label("Clouds", systemImage: "cloud") }
            Toggle(isOn: $showPrecip) { Label("Precipitation", systemImage: "cloud.rain") }
            Toggle(isOn: $showFreezing) { Label("Freezing level & icing", systemImage: "thermometer.snowflake") }
            Toggle(isOn: $showDaylight) { Label("Daylight / night", systemImage: "sun.horizon") }
            Section("Minimum altitudes") {
                ForEach(availableLines, id: \.self) { k in
                    Toggle(k, isOn: Binding(get: { lines.contains(k) }, set: { on in
                        var s = lines
                        if on { s.insert(k) } else { s.remove(k) }
                        linesRaw = s.sorted().joined(separator: ",")
                    }))
                }
            }
        } label: {
            Image(systemName: "square.3.layers.3d")
        }
    }

    private var portrait: some View {
        NavigationStack {
            Group {
                if app.route.count < 2 {
                    ContentUnavailableCompat(title: "No route", message: "Build a route on the Route tab or the map to see terrain, obstacles and clouds along it.")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(app.route.map(\.id).joined(separator: " → ")).font(.subheadline.monospaced().bold())
                            interactiveChart
                                .frame(height: 360)
                                .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 10))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            HStack {
                                Text("Depart \(DepartureTimeRow.clock(app.plannedDeparture))").font(.caption.bold())
                                Spacer()
                                Text(zoom > 1.01 ? String(format: "%.1f×  ·  double-tap to reset", zoom) : "Pinch to zoom · tap a point or airspace")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            legend
                            summary
                            if !store.weatherSource.isEmpty { Text(store.weatherSource).font(.caption).foregroundStyle(.secondary) }
                            if let n = store.note { Text(n).font(.caption).foregroundStyle(.secondary) }
                            Text("Terrain is the highest ~180 m cell under the track (dark) and within 4 NM of it (light). Obstacles within 1 NM. Airspace outlines are solid where the route is inside the area's boundary and dashed where it's within 8 NM beside it. Cloud tops aren't reported. Freezing level is the GFS model at your ETA. Background shading is daylight, twilight and night at the time you pass each point. Not for navigation.")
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
                ToolbarItemGroup(placement: .topBarTrailing) {
                    layersMenu
                    if store.loading { ProgressView() } else {
                        Button { Task { await store.load(app.route, force: true) } } label: { Image(systemName: "arrow.clockwise") }
                    }
                }
            }
        }
    }

    private var zoomPan: some Gesture {
        MagnificationGesture()
            .onChanged { v in zoom = min(max(lastZoom * Double(v), 1), 40) }
            .onEnded { _ in lastZoom = zoom }
            .simultaneously(with: DragGesture(minimumDistance: 8)
                .onChanged { g in
                    let span = window.upperBound - window.lowerBound
                    let start = lastCenter ?? (window.lowerBound + span / 2)
                    // Drag right = look earlier along the route. ~300 pt of chart per window.
                    center = start - Double(g.translation.width) / 300 * span
                }
                .onEnded { _ in lastCenter = center })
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
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                key(Color(red: 0.55, green: 0.40, blue: 0.25), "Terrain")
                key(Color(red: 0.55, green: 0.40, blue: 0.25).opacity(0.4), "±4 NM")
                key(.red, "Obstacle")
                key(Color(uiColor: AeroColor.magenta), "Flight")
                key(.cyan, "0 °C")
            }
            HStack(spacing: 12) {
                key(Color(uiColor: AeroColor.classB), "B")
                key(Color(uiColor: AeroColor.classC), "C")
                key(Color(uiColor: AeroColor.classD), "D")
                key(Color(uiColor: AeroColor.special("R")), "R/P")
                key(Color(uiColor: AeroColor.special("MOA")), "MOA")
                Text("solid = on route · dashed = beside").foregroundStyle(.secondary)
            }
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
        let freezing = store.freezingLine.map(\.1).min() ?? store.clouds.compactMap(\.freezingLevelMSL).min()
        let clearance = highestTrack.map { cruise - $0 }
        let s = sun
        let nightNM = s.count > 1 ? zip(s, s.dropFirst()).reduce(0.0) { $0 + ($1.0.1 < -6 ? $1.1.0 - $1.0.0 : 0) } : 0
        return VStack(alignment: .leading, spacing: 6) {
            row("Planned cruise", "\(Int(cruise).formatted()) ft MSL")
            if let m = chosen?.minutes {
                row("Depart → arrive", "\(DepartureTimeRow.clock(app.plannedDeparture)) → \(DepartureTimeRow.clock(app.plannedDeparture.addingTimeInterval(m * 60)))")
            }
            ForEach(sunEvents(s)) { e in row(e.title, "\(DepartureTimeRow.clock(e.time)) at \(Int(e.distance)) NM") }
            if nightNM > 0.5 { row("Night (after civil twilight)", "\(Int(nightNM.rounded())) of \(Int(store.total.rounded())) NM", warn: true) }
            if let h = highestTrack { row("Highest terrain under track", "\(Int(h).formatted()) ft") }
            if let h = highestCorr { row("Highest terrain within 4 NM", "\(Int(h).formatted()) ft") }
            if let t = tallest { row("Tallest obstacle within 1 NM", "\(Int(t.amsl).formatted()) ft MSL (\(Int(t.agl)) AGL \(t.kind))") }
            if let c = clearance {
                row("Cruise clearance over terrain", "\(Int(c).formatted()) ft", warn: c < 1000)
            }
            if let b = lowestCloud { row("Lowest ceiling (BKN/OVC) near route", "\(Int(b).formatted()) ft MSL", warn: b < cruise + 500 && app.flightRules == "VFR") }
            if let f = freezing { row("Freezing level (lowest)", "\(Int(f).formatted()) ft MSL", warn: f < cruise) }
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
    var window: ClosedRange<Double> = 0...1
    var lines: Set<String> = []
    var plane: (Double, Double)? = nil
    var showAirspace = true
    var showClouds = true
    var showPrecip = true
    var showFreezing = true
    var sun: [(Double, Double)] = []
    var sunEvents: [SunEvent] = []

    enum Hit { case waypoint(Int), airspace([AirspaceItem]) }

    var body: some View {
        Canvas { ctx, size in render(&ctx, size) }
            .foregroundStyle(.white)
    }

    private func topOfChart() -> Double {
        let terrainTop: Double = store.corridor.compactMap { $0 }.max() ?? 0
        let obstacleTop: Double = store.obstacles.map(\.amsl).max() ?? 0
        let bases: [Double] = showClouds ? store.clouds.flatMap { c in c.layers.map(\.baseMSL) } : []
        let cloudTop: Double = bases.filter { $0 < cruise + 6000 }.max() ?? 0
        let top: Double = max(max(cruise, terrainTop), max(obstacleTop, cloudTop))
        return ((top + 1500) / 1000).rounded(.up) * 1000
    }

    func layout(_ size: CGSize) -> ProfileLayout {
        ProfileLayout(size: size, lo: window.lowerBound, span: max(window.upperBound - window.lowerBound, 0.1), yMax: topOfChart())
    }

    /// What's under a tap: a route point (its line or name) first, else the airspace areas containing it.
    func hit(_ p: CGPoint, size: CGSize) -> Hit? {
        let L = layout(size)
        let inLabels = p.y > L.top + L.h + 14
        let tol: CGFloat = inLabels ? 24 : 10
        if let best = store.waypoints.enumerated()
            .map({ ($0.offset, abs(L.x($0.element.distance) - p.x)) })
            .filter({ $0.1 <= tol }).min(by: { $0.1 < $1.1 }) {
            return .waypoint(best.0)
        }
        guard showAirspace, p.y <= L.top + L.h else { return nil }
        let hits = store.airspace
            .filter { $0.item != nil && L.rect($0).insetBy(dx: -4, dy: -4).contains(p) }
            .sorted { L.rect($0).width * L.rect($0).height < L.rect($1).width * L.rect($1).height }
        var seen = Set<String>()
        let items = hits.compactMap(\.item).filter { seen.insert($0.id).inserted }
        return items.isEmpty ? nil : .airspace(items)
    }

    private static func sky(_ e: Double) -> Color {
        // Night below -6°, twilight to +6°, day above.
        let night = (0.02, 0.02, 0.06), dusk = (0.20, 0.11, 0.20), day = (0.10, 0.16, 0.25)
        func mix(_ a: (Double, Double, Double), _ b: (Double, Double, Double), _ f: Double) -> Color {
            let t = min(max(f, 0), 1)
            return Color(red: a.0 + (b.0 - a.0) * t, green: a.1 + (b.1 - a.1) * t, blue: a.2 + (b.2 - a.2) * t)
        }
        return e < 0 ? mix(night, dusk, (e + 6) / 6) : mix(dusk, day, e / 6)
    }

    /// Model freezing level at a distance (linear between points).
    private func freezingAt(_ d: Double) -> Double? {
        let f = store.freezingLine
        guard let first = f.first else { return nil }
        if d <= first.0 { return first.1 }
        for i in 1..<f.count where f[i].0 >= d {
            let a = f[i - 1], b = f[i]
            return a.1 + (b.1 - a.1) * (d - a.0) / max(b.0 - a.0, 0.001)
        }
        return f.last?.1
    }

    private func render(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let L = layout(size)
        let lo = L.lo, span = L.span, yMax = L.yMax
        let left = L.left, top = L.top, w = L.w, h = L.h
        func x(_ d: Double) -> CGFloat { L.x(d) }
        func y(_ a: Double) -> CGFloat { L.y(a) }

        // Daylight / twilight / night behind everything.
        let vis = sun.filter { $0.0 >= lo - span * 0.05 && $0.0 <= lo + span * 1.05 }
        if vis.count >= 2 {
            let stops = vis.map { Gradient.Stop(color: Self.sky($0.1), location: min(max((x($0.0) - left) / max(w, 1), 0), 1)) }
            ctx.fill(Path(CGRect(x: left, y: top, width: w, height: h)),
                     with: .linearGradient(Gradient(stops: stops), startPoint: CGPoint(x: left, y: 0), endPoint: CGPoint(x: left + w, y: 0)))
        }

        // Height scale (ft MSL) on the left, with grid lines.
        let stepFt: Double = yMax > 24000 ? 5000 : yMax > 12000 ? 2000 : 1000
        for a in stride(from: 0.0, through: yMax, by: stepFt) {
            var p = Path(); p.move(to: CGPoint(x: left, y: y(a))); p.addLine(to: CGPoint(x: left + w, y: y(a)))
            ctx.stroke(p, with: .color(.white.opacity(0.08)), lineWidth: 1)
            var tick = Path(); tick.move(to: CGPoint(x: left - 4, y: y(a))); tick.addLine(to: CGPoint(x: left, y: y(a)))
            ctx.stroke(tick, with: .color(.gray), lineWidth: 1)
            ctx.draw(Text(Int(a).formatted()).font(.system(size: 9).monospacedDigit()).foregroundColor(.gray),
                     at: CGPoint(x: left - 6, y: y(a)), anchor: .trailing)
        }
        ctx.draw(Text("ft MSL").font(.system(size: 8, weight: .bold)).foregroundColor(.gray), at: CGPoint(x: 4, y: 6), anchor: .leading)
        var yAxis = Path(); yAxis.move(to: CGPoint(x: left, y: top)); yAxis.addLine(to: CGPoint(x: left, y: top + h))
        ctx.stroke(yAxis, with: .color(.gray.opacity(0.6)), lineWidth: 1)

        // Distance scale (NM along the route) on the bottom: a "nice" step for the visible stretch.
        let steps: [Double] = [0.5, 1, 2, 5, 10, 20, 25, 50, 100, 200]
        let stepNM = steps.first { span / $0 <= 7 } ?? 500
        var xAxis = Path(); xAxis.move(to: CGPoint(x: left, y: top + h)); xAxis.addLine(to: CGPoint(x: left + w, y: top + h))
        ctx.stroke(xAxis, with: .color(.gray.opacity(0.6)), lineWidth: 1)
        var d0 = (lo / stepNM).rounded(.up) * stepNM
        while d0 <= lo + span + 0.0001 {
            var tick = Path(); tick.move(to: CGPoint(x: x(d0), y: top + h)); tick.addLine(to: CGPoint(x: x(d0), y: top + h + 4))
            ctx.stroke(tick, with: .color(.gray), lineWidth: 1)
            let label = stepNM < 1 ? String(format: "%.1f", d0) : String(Int(d0.rounded()))
            ctx.draw(Text(label).font(.system(size: 9).monospacedDigit()).foregroundColor(.gray), at: CGPoint(x: x(d0), y: top + h + 11))
            d0 += stepNM
        }
        ctx.draw(Text("NM").font(.system(size: 8, weight: .bold)).foregroundColor(.gray), at: CGPoint(x: left + w, y: top + h + 22), anchor: .trailing)

        // Everything below stays inside the plot horizontally (pinch-zoomed content is cut at the axes).
        ctx.clip(to: Path(CGRect(x: left, y: 0, width: w, height: size.height)))

        // Waypoints: dotted line, name and the time you pass it under the distance scale.
        let tf = DateFormatter(); tf.dateFormat = "h:mm"
        for wp in store.waypoints {
            var p = Path(); p.move(to: CGPoint(x: x(wp.distance), y: top)); p.addLine(to: CGPoint(x: x(wp.distance), y: top + h))
            ctx.stroke(p, with: .color(.white.opacity(0.25)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            let lx = min(max(x(wp.distance), left + 14), left + w - 24)
            ctx.draw(Text(wp.name).font(.system(size: 9, weight: .bold)).foregroundColor(.white), at: CGPoint(x: lx, y: top + h + 25))
            ctx.draw(Text(tf.string(from: store.eta(wp.distance))).font(.system(size: 8).monospacedDigit()).foregroundColor(.gray),
                     at: CGPoint(x: lx, y: top + h + 37))
        }
        // Sunset / night markers
        for (k, e) in sunEvents.enumerated() where e.distance >= lo && e.distance <= lo + span {
            var p = Path(); p.move(to: CGPoint(x: x(e.distance), y: top)); p.addLine(to: CGPoint(x: x(e.distance), y: top + h))
            ctx.stroke(p, with: .color(e.color.opacity(0.8)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            ctx.draw(Text(e.label).font(.system(size: 8, weight: .bold)).foregroundColor(e.color),
                     at: CGPoint(x: x(e.distance) + 3, y: top + 18 + CGFloat(k % 3) * 10), anchor: .leading)
        }

        // Airspace behind the terrain, in the map's colors; labels go on top later.
        var labels: [(String, Color, CGRect)] = []
        if showAirspace {
            // Special use areas first (usually larger), then B/C/D on top.
            let ordered = store.airspace.filter(\.special) + store.airspace.filter { !$0.special }.sorted { $0.cls > $1.cls }
            for a in ordered where a.end >= lo && a.start <= lo + span {
                let col = Color(uiColor: a.color)
                let r = L.rect(a)
                let path = Path(r)
                ctx.fill(path, with: .color(col.opacity(!a.solid ? 0.04 : a.cls == "P" ? 0.18 : a.special ? 0.10 : (a.cls == "D" ? 0.10 : 0.14))))
                ctx.stroke(path, with: .color(col.opacity(a.solid ? 1 : 0.85)),
                           style: StrokeStyle(lineWidth: a.solid ? 2 : 1.3, dash: a.solid ? [] : [5, 4]))
                let ceil = a.ceiling >= 99_999 ? "UNL" : a.ceiling >= 18_000 ? "FL\(Int(a.ceiling / 100))" : String(Int(a.ceiling / 100))
                var label = "\(a.shortName) \(ceil)/\(a.floor == 0 ? "SFC" : String(Int(a.floor / 100)))"
                if let lat = a.lateral { label += " · \(Int(lat.nm.rounded())) NM \(lat.side)" }
                // Above the floor for shelves (floors differ, so stacked shelves don't collide); under the top for SFC areas.
                let ly = a.floor > 0 ? r.maxY - 8 : max(r.minY, top) + 8
                let lx = min(max(r.midX, left + 40), left + w - 40)
                labels.append((label, col, CGRect(x: lx - 40, y: ly - 5, width: 80, height: 10)))
            }
        }
        let brown = Color(red: 0.55, green: 0.40, blue: 0.25)
        func area(_ vals: [Double?], _ color: Color) {
            guard !store.distances.isEmpty else { return }
            var p = Path()
            p.move(to: CGPoint(x: x(store.distances[0]), y: y(0)))
            for (i, d) in store.distances.enumerated() { p.addLine(to: CGPoint(x: x(d), y: y(vals[safe: i].flatMap { $0 } ?? 0))) }
            p.addLine(to: CGPoint(x: x(store.distances.last!), y: y(0)))
            p.closeSubpath()
            ctx.fill(p, with: .color(color))
        }
        area(store.corridor, brown.opacity(0.4))
        area(store.track, brown)

        // Freezing level: model line along the route, or METAR estimates when that's missing.
        if showFreezing {
            if store.freezingLine.count >= 2 {
                var p = Path()
                for (i, f) in store.freezingLine.enumerated() {
                    let pt = CGPoint(x: x(f.0), y: y(min(f.1, yMax)))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                ctx.stroke(p, with: .color(.cyan), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                let mid = min(max(lo + span * 0.1, 0), store.total)
                if let f = freezingAt(mid), f < yMax {
                    ctx.draw(Text("0 °C").font(.system(size: 8, weight: .bold)).foregroundColor(.cyan), at: CGPoint(x: x(mid), y: y(f) - 7))
                }
            } else {
                for c in store.clouds where c.freezingLevelMSL != nil && c.freezingLevelMSL! < yMax {
                    var p = Path(); let fy = y(c.freezingLevelMSL!)
                    p.move(to: CGPoint(x: x(c.distance) - 14, y: fy)); p.addLine(to: CGPoint(x: x(c.distance) + 14, y: fy))
                    ctx.stroke(p, with: .color(.cyan), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
            }
        }
        // Clouds, precipitation and icing symbols per station.
        for c in store.clouds {
            let fl = c.freezingLevelMSL ?? freezingAt(c.distance)
            let shown = c.layers.filter { $0.baseMSL < yMax }
            var anchors: [(CGRect, Bool)] = []          // (rect, icing risk)
            for l in shown {
                let rect = CGRect(x: x(c.distance) - 18, y: y(l.baseMSL + 700), width: 36, height: max(y(l.baseMSL) - y(l.baseMSL + 700), 6))
                if showClouds {
                    let cover: Double = ["FEW": 0.25, "SCT": 0.45, "BKN": 0.7, "OVC": 0.9][l.cover] ?? 0.5
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(.white.opacity(cover)))
                    if c.forecast { ctx.stroke(Path(roundedRect: rect, cornerRadius: 6), with: .color(.yellow.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [2, 2])) }
                    ctx.draw(Text("\(l.cover) \(Int(l.baseMSL / 100))").font(.system(size: 8, weight: .bold)).foregroundColor(.black),
                             at: CGPoint(x: rect.midX, y: rect.midY))
                }
                anchors.append((rect, fl.map { l.baseMSL + 700 > $0 } ?? false && l.cover != "FEW"))
            }
            if anchors.isEmpty { anchors = [(CGRect(x: x(c.distance) - 18, y: top + 14, width: 36, height: 8), false)] }
            for (j, a) in anchors.enumerated() {
                var sym: [(String, Color)] = []
                if showPrecip && j == 0 {
                    if c.convective { sym.append(("cloud.bolt.fill", .yellow)) }
                    if c.rain { sym.append(("cloud.rain.fill", .cyan)) }
                    if c.snow { sym.append(("snowflake", .white)) }
                }
                if showFreezing && (c.freezing || a.1) { sym.append(("thermometer.snowflake", Color(red: 0.6, green: 0.8, blue: 1))) }   // icing risk
                for (k, s) in sym.enumerated() {
                    var img = ctx.resolve(Image(systemName: s.0))
                    img.shading = .color(s.1)
                    ctx.draw(img, in: CGRect(x: a.0.maxX + 1 + CGFloat(k) * 12, y: a.0.minY - 2, width: 11, height: 11))
                }
            }
            if showClouds || showPrecip {
                ctx.draw(Text(c.station + (c.forecast ? " TAF" : "")).font(.system(size: 7)).foregroundColor(.gray), at: CGPoint(x: x(c.distance), y: top + 6))
            }
        }
        // Obstacles
        for o in store.obstacles {
            var p = Path(); p.move(to: CGPoint(x: x(o.distance), y: y(o.amsl - o.agl))); p.addLine(to: CGPoint(x: x(o.distance), y: y(o.amsl)))
            ctx.stroke(p, with: .color(.red), lineWidth: 1.5)
            ctx.fill(Path(ellipseIn: CGRect(x: x(o.distance) - 2, y: y(o.amsl) - 2, width: 4, height: 4)), with: .color(.red))
        }
        // Minimum altitude lines (MSA, MEA, MOCA, OROCA)
        for s in store.segments where lines.contains(s.kind) && s.end >= lo && s.start <= lo + span {
            let col = AltSegment.color(s.kind)
            var p = Path(); p.move(to: CGPoint(x: x(s.start), y: y(s.altitude))); p.addLine(to: CGPoint(x: x(max(s.end, s.start + span / 200)), y: y(s.altitude)))
            let dash: [CGFloat] = s.kind == "OROCA" ? [6, 4] : s.kind == "MOCA" ? [2, 3] : []
            ctx.stroke(p, with: .color(col), style: StrokeStyle(lineWidth: 2, dash: dash))
            let mid = (max(s.start, lo) + min(s.end, lo + span)) / 2
            ctx.draw(Text(s.label).font(.system(size: 8, weight: .bold)).foregroundColor(col), at: CGPoint(x: x(mid), y: y(s.altitude) - 7))
        }
        // Airspace labels, nudged apart so none sit on top of each other.
        var placed: [CGRect] = []
        for (text, col, r0) in labels {
            var r = r0
            var tries = 0
            while placed.contains(where: { $0.intersects(r) }) && tries < 6 { r = r.offsetBy(dx: 0, dy: tries % 2 == 0 ? -11 : 11 * CGFloat(tries)); tries += 1 }
            placed.append(r)
            let t = ctx.resolve(Text(text).font(.system(size: 8, weight: .heavy)).foregroundColor(col))
            let sz = t.measure(in: CGSize(width: 300, height: 20))
            let bg = CGRect(x: r.midX - sz.width / 2 - 2, y: r.midY - sz.height / 2 - 1, width: sz.width + 4, height: sz.height + 2)
            ctx.fill(Path(roundedRect: bg, cornerRadius: 3), with: .color(.black.opacity(0.55)))
            ctx.draw(t, at: CGPoint(x: r.midX, y: r.midY))
        }
        // Flight path
        if flight.count >= 2 {
            var p = Path(); p.move(to: CGPoint(x: x(flight[0].0), y: y(flight[0].1)))
            for f in flight.dropFirst() { p.addLine(to: CGPoint(x: x(f.0), y: y(f.1))) }
            ctx.stroke(p, with: .color(Color(uiColor: AeroColor.magenta)), lineWidth: 2.5)
            ctx.draw(Text("\(Int(cruise).formatted()) ft").font(.system(size: 10, weight: .heavy)).foregroundColor(Color(uiColor: AeroColor.magenta)),
                     at: CGPoint(x: x(store.total / 2), y: y(cruise) - 9))
        }
        // You
        if let pl = plane, pl.0 >= lo, pl.0 <= lo + span {
            var img = ctx.resolve(Image(systemName: "airplane"))
            img.shading = .color(.cyan)
            let pt = CGPoint(x: x(pl.0), y: y(pl.1))
            ctx.draw(img, in: CGRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20))
            ctx.draw(Text("\(Int(pl.1).formatted()) ft").font(.system(size: 9, weight: .heavy)).foregroundColor(.cyan),
                     at: CGPoint(x: pt.x, y: pt.y - 16))
        }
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
