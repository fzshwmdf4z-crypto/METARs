import SwiftUI
import CoreLocation

/// METARs within 50 NM either side of the route (departure and destination included), in route order;
/// or, for a single airport, every METAR within 50 NM of it, nearest first.
struct RouteMetarsSection: View {
    let route: [NASRIndexEntry]
    let single: NASRIndexEntry?
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @ObservedObject private var net = NetworkModeStore.shared
    @State private var waiting = false        // wanted while offline; retried when a connection returns
    @State private var rows: [(metar: Metar, detail: String)] = []
    @State private var loading = false
    @State private var failed: String?

    static let radiusNM = 50.0

    private var key: String { route.count >= 2 ? route.map(\.id).joined(separator: ",") : single?.id ?? "" }

    var body: some View {
        if route.count >= 2 || single != nil {
            Section {
                if loading && rows.isEmpty {
                    HStack {
                        ProgressView()
                        Text(net.ultraConstrained ? "Finding reporting stations over satellite…" : "Finding reporting stations…")
                            .foregroundStyle(.secondary)
                    }
                }
                if waiting {
                    Text("No internet connection. METARs along the route will be pulled when a connection is available.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { Task { await load() } } label: { Label("Pull METARs", systemImage: "arrow.clockwise") }
                        .disabled(!net.connected || loading)
                }
                if let failed { Text(failed).font(.caption).foregroundStyle(.red) }
                if !loading && !waiting && rows.isEmpty && failed == nil { Text("No METARs within 50 NM").foregroundStyle(.secondary) }
                ForEach(rows, id: \.metar.icaoId) { r in
                    let content = VStack(alignment: .leading, spacing: 2) {
                        MetarRow(metar: r.metar)
                        Text(r.detail).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if let e = nasr.resolve(r.metar.icaoId) {
                        NavigationLink { AirportInfoView(entry: e, nasr: nasr, tpp: tpp) } label: { content }
                    } else {
                        content
                    }
                }
            } header: {
                HStack {
                    Text(route.count >= 2 ? "METARs along route (±50 NM)" : "METARs within 50 NM of \(single?.id ?? "")")
                    Spacer()
                    if !rows.isEmpty { Text("\(rows.count)") }
                }
            }
            // Re-runs when the route changes, and when the connection comes back.
            .task(id: key + (net.connected ? "|on" : "|off")) { await load() }
        }
    }

    private func load() async {
        guard NetGate.allows(.metar) else { failed = "Weather is off in constrained network mode."; return }
        let pts = route.count >= 2 ? route.compactMap(\.coordinate) : (single?.coordinate).map { [$0] } ?? []
        guard !pts.isEmpty else { rows = []; return }
        guard net.connected else { waiting = true; failed = nil; return }
        loading = true
        defer { loading = false }
        let latPad = Self.radiusNM / 60 + 0.05
        let midLat = pts.map(\.latitude).reduce(0, +) / Double(pts.count)
        let lonPad = latPad / max(cos(midLat * .pi / 180), 0.3)
        let box = String(format: "%.3f,%.3f,%.3f,%.3f",
                         pts.map(\.latitude).min()! - latPad, pts.map(\.longitude).min()! - lonPad,
                         pts.map(\.latitude).max()! + latPad, pts.map(\.longitude).max()! + lonPad)
        do {
            let ms = try await MetarService.fetch(query: [URLQueryItem(name: "bbox", value: box)])
            failed = nil
            waiting = false
            if pts.count >= 2 {
                let legs = RouteGeometry.legs(pts)
                var out: [(Metar, Double, Double, String)] = []           // metar, along, off, detail
                for m in ms {
                    guard let la = m.lat, let lo = m.lon else { continue }
                    let c = CLLocationCoordinate2D(latitude: la, longitude: lo)
                    var best: (off: Double, along: Double, side: Double)? = nil
                    for l in legs {
                        let off = IFRMinimumStore.distanceToLegNM(c, l.a, l.b)
                        if off < (best?.off ?? .infinity) {
                            let t = HSINav.trackDistances(c, l.a, l.b)
                            best = (off, l.start + min(max(t.along, 0), l.length), t.xtk)
                        }
                    }
                    guard let b = best, b.off <= Self.radiusNM else { continue }
                    let side = b.off < 2 ? "on route" : "\(Int(b.off.rounded())) NM \(b.side >= 0 ? "right" : "left")"
                    out.append((m, b.along, b.off, "\(Int(b.along.rounded())) NM along route · \(side)"))
                }
                rows = out.sorted { $0.1 < $1.1 }.map { (metar: $0.0, detail: $0.3) }
            } else if let c = pts.first {
                var out: [(Metar, Double, String)] = []
                for m in ms {
                    guard let la = m.lat, let lo = m.lon else { continue }
                    let p = CLLocationCoordinate2D(latitude: la, longitude: lo)
                    let d = RouteGeometry.nm(c, p)
                    guard d <= Self.radiusNM else { continue }
                    let brg = RoutePlanner.bearing(c, p)
                    let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
                    let detail = d < 1 ? "at the field" : "\(Int(d.rounded())) NM \(dirs[Int((brg + 22.5) / 45) % 8]) of \(single?.id ?? "")"
                    out.append((m, d, detail))
                }
                rows = out.sorted { $0.1 < $1.1 }.map { (metar: $0.0, detail: $0.2) }
            }
        } catch is NetGate.Offline {
            waiting = true
        } catch let err as URLError where [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                                           .cannotConnectToHost, .dataNotAllowed, .internationalRoamingOff].contains(err.code) {
            waiting = true
            failed = nil
        } catch {
            failed = error.localizedDescription
        }
    }
}
