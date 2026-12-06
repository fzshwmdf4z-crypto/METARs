import SwiftUI
import CoreLocation

/// "Download route": pull EVERYTHING this route could need for a no-service flight — VFR/IFR charts and
/// terrain/obstacles along the corridor, all aeronautical datasets (NASR, navaids/fixes/airspace, chart
/// index, D-ATIS list) refreshed if missing or expired, instrument procedures + AOPA kneeboards for the
/// departure and destination, and a fresh pull of all route weather cached for offline viewing (shown
/// expired once past its validity window — see NetCache). Static data stays cached on its own cycle; only
/// weather is time-stamped and served stale when offline.
@MainActor final class RouteDownloader: ObservableObject {
    static let shared = RouteDownloader()

    enum State: Equatable { case pending, running, done, skipped, failed(String) }
    struct Step: Identifiable {
        let id: String
        var title: String
        var state: State = .pending
        var detail: String = ""
        var progress: Double? = nil      // 0…1 when known
    }

    @Published private(set) var steps: [Step] = []
    @Published private(set) var running = false
    @Published private(set) var finishedAt: Date?
    private var task: Task<Void, Never>?

    var overall: Double {
        guard !steps.isEmpty else { return 0 }
        let done = steps.filter { if case .done = $0.state { return true }; if case .skipped = $0.state { return true }; if case .failed = $0.state { return true }; return false }.count
        let frac = steps.first { if case .running = $0.state { return true }; return false }?.progress ?? 0
        return min(1, (Double(done) + frac) / Double(steps.count))
    }

    func cancel() { task?.cancel(); ChartDownloadStore.shared.cancel(); running = false }

    func start(route: [NASRIndexEntry]) {
        guard !running else { return }
        running = true; finishedAt = nil
        buildSteps(route: route)
        task = Task { await run(route: route); self.running = false; self.finishedAt = Date() }
    }

    // MARK: - Step plan

    private func buildSteps(route: [NASRIndexEntry]) {
        let dep = route.first, dest = route.last
        var s: [Step] = [
            Step(id: "vfr",     title: "VFR sectional charts"),
            Step(id: "ifrLow",  title: "IFR low enroute charts"),
            Step(id: "ifrHigh", title: "IFR high enroute charts"),
            Step(id: "terrain", title: "Terrain (SRTM)"),
            Step(id: "obstacles", title: "Obstacles (FAA DOF)"),
            Step(id: "nasr",    title: "Airport data (FAA NASR)"),
            Step(id: "aero",    title: "Navaids, fixes & airspace"),
            Step(id: "tpp",     title: "Instrument chart index (d-TPP)"),
            Step(id: "datis",   title: "D-ATIS airport list"),
        ]
        if let d = dep, d.isAirportEntry { s.append(Step(id: "pkg-\(d.id)", title: "\(d.id) procedures + kneeboard")) }
        if let d = dest, d.isAirportEntry, d.id != dep?.id { s.append(Step(id: "pkg-\(d.id)", title: "\(d.id) procedures + kneeboard")) }
        s.append(Step(id: "wx", title: "Route weather (cached offline)"))
        steps = s
    }

    private func idx(_ id: String) -> Int? { steps.firstIndex { $0.id == id } }
    private func set(_ id: String, _ state: State, _ detail: String? = nil, progress: Double? = nil) {
        guard let i = idx(id) else { return }
        steps[i].state = state
        if let detail { steps[i].detail = detail }
        steps[i].progress = progress
    }

    /// Run `op` while mirroring a child store's progress into the step. A side task polls `progress`
    /// (everything is main-actor isolated, so no shared mutable state crosses actors).
    private func track(_ id: String, _ progress: @escaping () -> Double?, _ op: () async -> Void) async {
        set(id, .running, progress: progress())
        let poll = Task { [weak self] in
            while !Task.isCancelled {
                if let self, let i = self.idx(id) { self.steps[i].progress = progress() }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        await op()
        poll.cancel()
        if let i = idx(id) { steps[i].progress = progress() }
    }

    // MARK: - Run

    private func run(route: [NASRIndexEntry]) async {
        let cs = ChartDownloadStore.shared
        // Charts along a 50 NM corridor (route mode uses the active route + favorites + position).
        cs.region = .route
        if cs.radiusNM < 50 { cs.radiusNM = 50 }
        for (id, layer) in [("vfr", ChartLayer.vfr), ("ifrLow", .ifrLow), ("ifrHigh", .ifrHigh)] {
            if Task.isCancelled { break }
            cs.enabled.insert(layer.rawValue)
            await track(id, { cs.progress }) { await cs.download(layer) }
            set(id, .done, cs.status ?? "saved")
        }

        // Terrain — static; download the region if we don't have it yet.
        if TerrainStore.shared.index == nil || TerrainStore.shared.downloaded.isEmpty {
            await track("terrain", { TerrainStore.shared.progress }) { await TerrainStore.shared.downloadRegion() }
            set("terrain", .done, "\(TerrainStore.shared.downloaded.count) tiles")
        } else { set("terrain", .skipped, "already downloaded") }

        // Obstacles (DOF) — refresh if missing or past its currency.
        if ObstacleStore.shared.meta == nil || ObstacleStore.shared.isExpired {
            await track("obstacles", { nil }) { await ObstacleStore.shared.download() }
            set("obstacles", .done, ObstacleStore.shared.meta.map { "currency \($0.currency)" } ?? "downloaded")
        } else { set("obstacles", .skipped, "current") }

        // NASR airport data — refresh the index if missing/expired, then cache the endpoint states.
        set("nasr", .running)
        let nasr = NASRStore.shared
        if nasr.index.isEmpty || (nasr.expires.map { Date() >= $0 } ?? true) { await nasr.loadIndex(force: true) }
        let states = Set([route.first?.state, route.last?.state].compactMap { $0 }.filter { !$0.isEmpty })
        for st in states where !Task.isCancelled { _ = try? await nasr.cacheStateFile(st) }
        set("nasr", .done, nasr.effective.map { "effective \($0)" + (states.isEmpty ? "" : " · states \(states.sorted().joined(separator: ","))") } ?? "loaded")

        // Navaids / fixes / airspace.
        set("aero", .running)
        await AeroStore.shared.loadIfNeeded()
        set("aero", .done, AeroStore.shared.meta.map { "effective \($0.effective)" } ?? "loaded")

        // d-TPP instrument chart index.
        set("tpp", .running)
        if TPPStore.shared.cycle == nil { await TPPStore.shared.load() }
        set("tpp", .done, TPPStore.shared.cycle.map { "cycle \($0)" } ?? "loaded")

        // D-ATIS airport list.
        set("datis", .running)
        await DATISStore.shared.refreshIfNeeded()
        set("datis", .done, DATISStore.shared.effective.map { "effective \($0)" } ?? "loaded")

        // Instrument procedures + AOPA kneeboard for departure and destination.
        var endpoints: [NASRIndexEntry] = []
        if let d = route.first, d.isAirportEntry { endpoints.append(d) }
        if let d = route.last, d.isAirportEntry, d.id != route.first?.id { endpoints.append(d) }
        for e in endpoints where !Task.isCancelled {
            let stepID = "pkg-\(e.id)"
            let off = OfflineStore.shared
            let airport = try? await nasr.airport(e.id, state: e.state)
            if TPPStore.shared.airports.isEmpty { await TPPStore.shared.load() }
            let t = TPPStore.shared.airports.first { $0.ident == e.id && $0.state == e.state }
                ?? TPPStore.shared.airports.first { $0.ident == e.id }
            await track(stepID, { off.progress[e.id] }) {
                await off.download(entry: e, airport: airport, tpp: t,
                                   cycle: TPPStore.shared.cycle, nasrEffective: nasr.effective)
            }
            if let msg = off.messages[e.id] { set(stepID, .done, msg) }
            else { set(stepID, .done, off.packages[e.id].map { "\($0.files.count) charts\($0.hasKneeboard ? " + kneeboard" : "")" } ?? "saved") }
        }

        // Route weather — pull fresh and cache for offline (served stale w/ expiry when no service).
        set("wx", .running)
        let n = await RouteWeatherWarmer.warm(route: route)
        set("wx", Task.isCancelled ? .failed("cancelled") : .done, "\(n) products cached")
    }
}

private extension NASRIndexEntry {
    /// Airport (not a navaid/fix) with coordinates — the only kind we build offline packages / endpoints for.
    var isAirportEntry: Bool { lat != nil && lon != nil && !id.isEmpty }
}

/// Fetches each route weather product once (via CachedFetch, so it's stored for offline). Best-effort:
/// a product that fails doesn't stop the rest.
enum RouteWeatherWarmer {
    static func warm(route: [NASRIndexEntry]) async -> Int {
        let pts = route.compactMap(\.coordinate)
        guard !pts.isEmpty else { return 0 }
        let lats = pts.map(\.latitude), lons = pts.map(\.longitude)
        let latPad = 50.0 / 60 + 0.05
        let midLat = lats.reduce(0, +) / Double(pts.count)
        let lonPad = latPad / max(cos(midLat * .pi / 180), 0.3)
        let bbox = String(format: "%.3f,%.3f,%.3f,%.3f",
                          lats.min()! - latPad, lons.min()! - lonPad, lats.max()! + latPad, lons.max()! + lonPad)
        var count = 0
        // METAR (route corridor) — routed through CachedFetch inside MetarService.
        if (try? await MetarService.fetch(query: [URLQueryItem(name: "bbox", value: bbox)])) != nil { count += 1 }
        // TAF for departure and destination.
        for e in [route.first, route.last].compactMap({ $0 }) where e.lat != nil {
            var comps = URLComponents(string: "https://aviationweather.gov/api/data/taf")!
            comps.queryItems = [URLQueryItem(name: "ids", value: e.icao.isEmpty ? e.id : e.icao),
                                URLQueryItem(name: "format", value: "json")]
            var req = URLRequest(url: comps.url!); req.setValue("METARs-iOS/1.0", forHTTPHeaderField: "User-Agent")
            if (try? await CachedFetch.data(for: req, product: .taf)) != nil { count += 1 }
        }
        // Winds aloft along the route (open-meteo) and TFRs — routed through CachedFetch in their stores.
        await WindsStore.shared.load(points: pts, force: true); count += 1
        await TFRStore.shared.refresh(); count += 1
        // NOTAMs + D-ATIS for the endpoints.
        for e in [route.first, route.last].compactMap({ $0 }) {
            if (try? await NOTAMService.fetch(location: e.id)) != nil { count += 1 }
        }
        await DATISStore.shared.refreshIfNeeded(force: true); count += 1
        return count
    }
}
