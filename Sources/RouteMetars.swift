import SwiftUI
import CoreLocation

/// The Route tab's METARs, and only for what's being planned right now:
/// - a route: the departure's METAR first, the destination's last, and in between only reporting
///   stations along the way (within the set distance of the route and between its two ends), in route order;
/// - a single airport, navaid or fix: every METAR within the set distance of it, nearest first.
/// The distance is a setting (About → Route METARs), 5–50 NM, default 25.
struct RouteMetarsSection: View {
    let route: [NASRIndexEntry]
    let single: NASRIndexEntry?
    /// Bumped by the Route tab's refresh button / pull to refresh.
    var reloadToken = 0
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @ObservedObject private var datis = DATISStore.shared
    @ObservedObject private var net = NetworkModeStore.shared
    @State private var waiting = false        // wanted while offline; retried when a connection returns
    @State private var rows: [(metar: Metar, detail: String)] = []
    @State private var notes: [String] = []   // e.g. "No METAR at 5B2 (departure)"
    @State private var loading = false
    @State private var failed: String?
    @State private var datisStation: StationID?
    @State private var updated: Date?
    @State private var freshness: String?     // "live" / "cached · HH:mmZ" / "EXPIRED · HH:mmZ"

    /// Allowed "off route" distances, NM each side (also the radius around a single station).
    static let corridorChoices: [Double] = [5, 10, 15, 20, 25, 30, 40, 50]
    @AppStorage("metarCorridorNM") private var radiusNM = 25.0

    private var isRoute: Bool { route.count >= 2 }
    private var key: String { isRoute ? route.map(\.id).joined(separator: ",") : single?.id ?? "" }

    var body: some View {
        if isRoute || single != nil {
            Section {
                if loading && rows.isEmpty {
                    HStack {
                        ProgressView()
                        Text(net.ultraConstrained ? "Finding reporting stations over satellite…" : "Finding reporting stations…")
                            .foregroundStyle(.secondary)
                    }
                }
                if waiting {
                    Text("No internet connection. METARs will be pulled when a connection is available.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { Task { await load() } } label: { Label("Pull METARs", systemImage: "arrow.clockwise") }
                        .disabled(!net.connected || loading)
                }
                if let failed { Text(failed).font(.caption).foregroundStyle(.red) }
                if !loading && !waiting && rows.isEmpty && failed == nil {
                    Text(isRoute ? "No METARs along this route" : "No METARs within \(Int(radiusNM)) NM").foregroundStyle(.secondary)
                }
                ForEach(notes, id: \.self) { n in
                    Label(n, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(rows, id: \.metar.icaoId) { r in row(r) }
            } header: {
                HStack {
                    Text(title)
                    Spacer()
                    if !rows.isEmpty { Text("\(rows.count)") }
                }
            } footer: {
                if let freshness {
                    let expired = freshness.hasPrefix("EXPIRED")
                    Text(expired ? "⚠︎ \(freshness) (no connection — showing last saved) · Pull down to refresh"
                                 : (freshness == "live"
                                    ? "Updated \(updated?.formatted(date: .omitted, time: .shortened) ?? "") · Pull down to refresh"
                                    : "\(freshness) · Pull down to refresh"))
                        .foregroundStyle(expired ? Color.orange : Color.secondary)
                } else if let updated {
                    Text("Updated \(updated.formatted(date: .omitted, time: .shortened)) · Pull down to refresh")
                }
            }
            .task(id: key + (net.connected ? "|on" : "|off") + "|\(reloadToken)|\(Int(radiusNM))") { await load() }
            .sheet(item: $datisStation) { s in
                NavigationStack {
                    DATISView(station: s.id)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { datisStation = nil } } }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    private var title: String {
        if isRoute, let a = route.first, let b = route.last { return "METARs \(a.id) → \(b.id) (±\(Int(radiusNM)) NM)" }
        return "METARs within \(Int(radiusNM)) NM of \(single?.id ?? "")"
    }

    @ViewBuilder private func row(_ r: (metar: Metar, detail: String)) -> some View {
        let content = VStack(alignment: .leading, spacing: 2) {
            MetarRow(metar: r.metar)
            Text(r.detail).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        HStack(alignment: .top) {
            if let e = nasr.resolve(r.metar.icaoId) {
                NavigationLink { AirportInfoView(entry: e, nasr: nasr, tpp: tpp) } label: { content }
            } else {
                content
            }
            if datis.has(r.metar.icaoId) {
                Button { datisStation = StationID(id: r.metar.icaoId) } label: {
                    Text("D-ATIS")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.borderless)
                .padding(.top, 2)
            }
        }
    }

    private func load() async {
        guard NetGate.allows(.metar) else { failed = "Weather is off in constrained network mode."; return }
        let pts = isRoute ? route.compactMap(\.coordinate) : (single?.coordinate).map { [$0] } ?? []
        guard !pts.isEmpty else { rows = []; notes = []; return }
        // Try the fetch even offline: CachedFetch serves the last saved METARs (flagged expired). Only if
        // there is no cached copy does it throw Offline, which we surface as "waiting".
        loading = true
        defer { loading = false }
        let latPad = radiusNM / 60 + 0.05
        let midLat = pts.map(\.latitude).reduce(0, +) / Double(pts.count)
        let lonPad = latPad / max(cos(midLat * .pi / 180), 0.3)
        let box = String(format: "%.3f,%.3f,%.3f,%.3f",
                         pts.map(\.latitude).min()! - latPad, pts.map(\.longitude).min()! - lonPad,
                         pts.map(\.latitude).max()! + latPad, pts.map(\.longitude).max()! + lonPad)
        do {
            let (ms, result) = try await MetarService.fetchResult(query: [URLQueryItem(name: "bbox", value: box)])
            failed = nil
            waiting = false
            updated = result.asOf
            freshness = result.freshness
            if isRoute { buildRoute(ms, pts) } else if let c = pts.first { buildSingle(ms, c) }
        } catch is NetGate.Offline {
            waiting = true          // offline and nothing cached yet
        } catch let err as URLError where [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                                           .cannotConnectToHost, .dataNotAllowed, .internationalRoamingOff].contains(err.code) {
            waiting = true
            failed = nil
        } catch {
            failed = error.localizedDescription
        }
    }

    /// Departure first, destination last, en-route stations between them in route order.
    private func buildRoute(_ ms: [Metar], _ pts: [CLLocationCoordinate2D]) {
        guard let dep = route.first, let dest = route.last else { return }
        let legs = RouteGeometry.legs(pts)
        let total = legs.last.map { $0.start + $0.length } ?? 0
        let depID = dep.isAirport ? NASRStore.metarID(dep) : nil
        let destID = dest.isAirport ? NASRStore.metarID(dest) : nil
        var first: (Metar, String)?
        var last: (Metar, String)?
        var middle: [(Metar, Double, String)] = []            // metar, along-route NM, detail
        for m in ms {
            if m.icaoId == depID { first = (m, "Departure"); continue }
            if m.icaoId == destID { last = (m, "Destination"); continue }
            guard let la = m.lat, let lo = m.lon else { continue }
            let c = CLLocationCoordinate2D(latitude: la, longitude: lo)
            var best: (off: Double, along: Double, side: Double)? = nil
            for l in legs {
                let off = IFRMinimumStore.distanceToLegNM(c, l.a, l.b)
                if off < (best?.off ?? .infinity) {
                    let t = HSINav.trackDistances(c, l.a, l.b)
                    best = (off, l.start + t.along, t.xtk)        // not clamped: < 0 is behind, > total is past
                }
            }
            // En route only: within the corridor and between the two ends (not behind the departure or
            // beyond the destination).
            guard let b = best, b.off <= radiusNM, b.along >= 0, b.along <= total else { continue }
            let side = b.off < 2 ? "on route" : "\(Int(b.off.rounded())) NM \(b.side >= 0 ? "right" : "left")"
            middle.append((m, b.along, "\(Int(b.along.rounded())) NM along route · \(side)"))
        }
        var out: [(metar: Metar, detail: String)] = []
        var n: [String] = []
        if let f = first { out.append((f.0, f.1)) } else { n.append("No METAR at \(dep.id) (departure)") }
        out += middle.sorted { $0.1 < $1.1 }.map { (metar: $0.0, detail: $0.2) }
        if let l = last { out.append((l.0, l.1)) } else if dest.id != dep.id { n.append("No METAR at \(dest.id) (destination)") }
        rows = out
        notes = n
    }

    /// Everything within the set distance of one airport, navaid or fix, nearest first.
    private func buildSingle(_ ms: [Metar], _ c: CLLocationCoordinate2D) {
        guard let s = single else { return }
        let ownID = s.isAirport ? NASRStore.metarID(s) : nil
        var out: [(Metar, Double, String)] = []
        for m in ms {
            guard let la = m.lat, let lo = m.lon else { continue }
            let p = CLLocationCoordinate2D(latitude: la, longitude: lo)
            let d = RouteGeometry.nm(c, p)
            guard d <= radiusNM else { continue }
            let brg = RoutePlanner.bearing(c, p)
            let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
            let detail = m.icaoId == ownID || d < 1 ? "at \(s.id)" : "\(Int(d.rounded())) NM \(dirs[Int((brg + 22.5) / 45) % 8]) of \(s.id)"
            out.append((m, m.icaoId == ownID ? -1 : d, detail))
        }
        rows = out.sorted { $0.1 < $1.1 }.map { (metar: $0.0, detail: $0.2) }
        notes = s.isAirport && !out.contains(where: { $0.0.icaoId == ownID }) ? ["No METAR at \(s.id); nearest stations shown"] : []
    }
}
