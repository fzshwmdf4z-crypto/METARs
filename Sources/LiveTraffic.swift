import SwiftUI
import MapKit

/// Live ADS-B/MLAT/TIS-B aircraft from the free adsb.fi Open Data API (non-commercial, 1 request/second).
struct NetAircraft: Identifiable, Equatable {
    let id: String              // ICAO hex
    let callsign: String
    let registration: String
    let type: String
    let desc: String
    let owner: String
    let lat: Double, lon: Double
    let altBaro: Int?           // nil on ground
    let onGround: Bool
    let gs: Double?
    let track: Double?
    let verticalRate: Double?
    let squawk: String
    let source: String          // adsb_icao, tisb_icao, mlat, ...
    let seen: Double?
    let category: String
}

@MainActor
final class LiveTrafficStore: ObservableObject {
    static let shared = LiveTrafficStore()
    private static let d = UserDefaults.standard
    @Published var enabled = d.bool(forKey: "adsbfiEnabled") { didSet { Self.d.set(enabled, forKey: "adsbfiEnabled"); if !enabled { clear() } } }
    @Published var radiusNM = d.object(forKey: "adsbfiRadius") as? Double ?? 40 { didSet { Self.d.set(radiusNM, forKey: "adsbfiRadius") } }
    @Published var interval = d.object(forKey: "adsbfiInterval") as? Double ?? 10 { didSet { Self.d.set(interval, forKey: "adsbfiInterval") } }
    @Published var showGround = d.bool(forKey: "adsbfiShowGround") { didSet { Self.d.set(showGround, forKey: "adsbfiShowGround") } }
    @Published private(set) var aircraft: [NetAircraft] = []
    @Published private(set) var updated: Date?
    @Published var status: String?
    private var lastRequest = Date.distantPast

    func fetch(center: CLLocationCoordinate2D, radius: Double) async {
        guard NetGate.allows(.traffic) else {
            if !aircraft.isEmpty { aircraft = [] }
            status = "Paused: constrained network (GDL 39 traffic still works)"
            return
        }
        guard Date().timeIntervalSince(lastRequest) >= 1.1 else { return }   // ≤ 1 request/second
        lastRequest = Date()
        let dist = Int(min(max(radius, 5), 250))
        let url = URL(string: String(format: "https://opendata.adsb.fi/api/v2/lat/%.4f/lon/%.4f/dist/%d", center.latitude, center.longitude, dist))!
        do {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            req.setValue("METARs-iOS (personal, non-commercial)", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { status = code == 429 ? "adsb.fi rate limit; slowing down" : "adsb.fi HTTP \(code)"; return }
            let root = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let list = (root["aircraft"] as? [[String: Any]]) ?? (root["ac"] as? [[String: Any]]) ?? []
            aircraft = list.compactMap(Self.parse).filter { showGround || !$0.onGround }
            updated = Date()
            status = nil
        } catch let err {
            status = "adsb.fi: \(err.localizedDescription)"
        }
    }

    func clear() { aircraft = []; updated = nil }

    private static func parse(_ a: [String: Any]) -> NetAircraft? {
        guard let hex = a["hex"] as? String, let lat = num(a["lat"]), let lon = num(a["lon"]) else { return nil }
        let altRaw = a["alt_baro"]
        let ground = (altRaw as? String) == "ground"
        return NetAircraft(id: hex,
                           callsign: (a["flight"] as? String)?.trimmingCharacters(in: .whitespaces) ?? "",
                           registration: a["r"] as? String ?? "",
                           type: a["t"] as? String ?? "",
                           desc: a["desc"] as? String ?? "",
                           owner: a["ownOp"] as? String ?? "",
                           lat: lat, lon: lon,
                           altBaro: ground ? nil : num(altRaw).map { Int($0) },
                           onGround: ground,
                           gs: num(a["gs"]), track: num(a["track"]),
                           verticalRate: num(a["baro_rate"]) ?? num(a["geom_rate"]),
                           squawk: a["squawk"] as? String ?? "",
                           source: a["type"] as? String ?? "",
                           seen: num(a["seen_pos"]) ?? num(a["seen"]),
                           category: a["category"] as? String ?? "")
    }

    private static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
}

final class NetTrafficAnnotation: MKPointAnnotation {
    var aircraft: NetAircraft
    init(_ a: NetAircraft) {
        aircraft = a
        super.init()
        coordinate = CLLocationCoordinate2D(latitude: a.lat, longitude: a.lon)
    }
}

struct LiveTrafficSettingsSection: View {
    @ObservedObject private var store = LiveTrafficStore.shared

    var body: some View {
        Section {
            Toggle("Show live traffic on the map", isOn: $store.enabled)
            HStack {
                Text("Max radius")
                Slider(value: $store.radiusNM, in: 10...250, step: 10)
                Text("\(Int(store.radiusNM)) nm").monospacedDigit().frame(width: 60, alignment: .trailing)
            }
            HStack {
                Text("Refresh every")
                Slider(value: $store.interval, in: 5...60, step: 5)
                Text("\(Int(store.interval)) s").monospacedDigit().frame(width: 44, alignment: .trailing)
            }
            Toggle("Include aircraft on the ground", isOn: $store.showGround)
            if let s = store.status { Text(s).font(.caption).foregroundStyle(.orange) }
        } header: {
            Text("Live traffic (adsb.fi)")
        } footer: {
            Text("Free adsb.fi Open Data API, no key needed, for personal non-commercial use (1 request per second). Internet-based and delayed, so not for collision avoidance. The ADS-B Exchange API requires a paid key, so it isn't used.")
        }
    }
}

struct NetAircraftView: View {
    let a: NetAircraft
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(a.registration.isEmpty ? (a.callsign.isEmpty ? a.id.uppercased() : a.callsign) : a.registration).font(.title3.bold())
                    if !a.desc.isEmpty { Text(a.desc.capitalized).foregroundStyle(.secondary) }
                    if !a.owner.isEmpty { Text(a.owner.capitalized).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Section {
                row("Callsign", a.callsign)
                row("Type", a.type)
                row("Category", a.category)
                row("Altitude", a.onGround ? "On ground" : a.altBaro.map { "\($0.formatted()) ft" } ?? "—")
                row("Groundspeed", a.gs.map { "\(Int($0)) kt" } ?? "—")
                row("Track", a.track.map { String(format: "%03.0f°", $0) } ?? "—")
                row("Vertical rate", a.verticalRate.map { "\(Int($0)) fpm" } ?? "—")
                row("Squawk", a.squawk)
                row("ICAO hex", a.id.uppercased())
                row("Source", a.source.replacingOccurrences(of: "_", with: " "))
                row("Position age", a.seen.map { String(format: "%.0f s", $0) } ?? "—")
            } footer: { Text("Data: adsb.fi community network.") }
        }
        .navigationTitle(a.callsign.isEmpty ? a.id.uppercased() : a.callsign)
        .navigationBarTitleDisplayMode(.inline)
    }
    private func row(_ l: String, _ v: String) -> some View {
        HStack { Text(l).foregroundStyle(.secondary); Spacer(); Text(v.isEmpty ? "—" : v) }.font(.subheadline)
    }
}
