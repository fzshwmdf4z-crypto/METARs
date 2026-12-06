import SwiftUI
import Network
import MapKit
import CoreLocation

// MARK: - Data sources and their constrained-network policy

/// Everything the app pulls from the network (see docs/DATA_SOURCES.md), with what happens in constrained mode.
enum DataSource: String, CaseIterable, Identifiable {
    case metar, mapMetarTaf, pirep, sigmet, datis, notams, tfrList, winds, gdl39
    case tfrShapes, nasr, aero, tpp, chartPDF, kneeboard, chartTiles, obstacles, terrain
    case gairmet, navaid, traffic, radar, webPages, appleMap

    var id: String { rawValue }

    enum Policy { case live, local, cached, blocked, apple }

    var policy: Policy {
        switch self {
        case .metar, .mapMetarTaf, .pirep, .sigmet, .datis, .notams, .tfrList, .winds: return .live
        case .gdl39: return .local
        case .tfrShapes, .nasr, .aero, .tpp, .chartPDF, .kneeboard, .chartTiles, .obstacles, .terrain: return .cached
        case .gairmet, .navaid, .traffic, .radar, .webPages: return .blocked
        case .appleMap: return .apple
        }
    }

    var title: String {
        switch self {
        case .metar: return "METARs (Route tab)"
        case .mapMetarTaf: return "Map METAR / TAF layers"
        case .pirep: return "PIREPs"
        case .sigmet: return "SIGMETs / AIRMETs"
        case .datis: return "D-ATIS text"
        case .notams: return "NOTAMs"
        case .tfrList: return "TFR list"
        case .winds: return "Winds aloft"
        case .gdl39: return "GDL 39 (GPS, traffic, FIS-B)"
        case .tfrShapes: return "TFR shapes"
        case .nasr: return "Airport data (NASR)"
        case .aero: return "Navaids, fixes, airspace, ARTCC"
        case .tpp: return "Chart index (d-TPP)"
        case .chartPDF: return "Approach plates / diagrams"
        case .kneeboard: return "AOPA kneeboard"
        case .chartTiles: return "VFR sectional, TAC, IFR low, IFR high charts"
        case .obstacles: return "Obstacles (DOF)"
        case .terrain: return "Terrain (SRTM)"
        case .gairmet: return "G-AIRMETs"
        case .navaid: return "NAVAID layer"
        case .traffic: return "adsb.fi internet traffic"
        case .radar: return "Radar tiles"
        case .webPages: return "Web pages (Charts tab, 1800wxBrief, LiveATC, GFA)"
        case .appleMap: return "Apple satellite / street base map"
        }
    }

    /// How it behaves in constrained mode, and roughly how much it costs.
    var note: String {
        switch self {
        case .metar: return "~1–2 KB per station"
        case .mapMetarTaf: return "Only when zoomed in (≤ 2° view), ~5–40 KB"
        case .pirep: return "Visible area, last 2 h, ~5–30 KB"
        case .sigmet: return "National, refreshed every 15 min instead of 5"
        case .datis: return "~1–3 KB when you open one"
        case .notams: return "5–200 KB per airport"
        case .tfrList: return "~10 KB every 10 min; drawn with saved shapes"
        case .winds: return "30–150 KB per route, kept 30 min"
        case .gdl39: return "Bluetooth, no internet needed"
        case .tfrShapes: return "Uses shapes from the last Wi-Fi refresh (new TFRs appear in the list only)"
        case .nasr: return "Saved index and state files only"
        case .aero: return "Saved 28-day data only (6.3 MB)"
        case .tpp: return "Saved index only"
        case .chartPDF: return "Offline airports only"
        case .kneeboard: return "Offline airports only"
        case .chartTiles: return "Tiles saved while browsing or by area download; Topo uses whatever the web cache kept"
        case .obstacles: return "Saved file only; no download"
        case .terrain: return "Saved tiles only; no download"
        case .gairmet: return "Large national polygons (50–500 KB)"
        case .navaid: return "Static data; not worth the bandwidth"
        case .traffic: return "5–150 KB every few seconds. Use the GDL 39 instead"
        case .radar: return "Tile imagery, too heavy"
        case .webPages: return "Pages are hundreds of KB to MB"
        case .appleMap: return "Managed by iOS, not the app. Pick a chart layer to avoid it"
        }
    }
}

// MARK: - Thread-safe gate used by every network call

enum NetGate {
    private static let lock = NSLock()
    private static var _constrained = false
    private static var _online = true
    private static var _slowLink = false

    /// False when iOS reports no usable network path (no Wi-Fi, cellular or satellite).
    /// Callers skip network requests instead of waiting for them to time out.
    static var online: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _online }
        set { lock.lock(); _online = newValue; lock.unlock() }
    }

    /// True on a satellite (ultra-constrained) link: requests may still work, but slowly.
    static var slowLink: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _slowLink }
        set { lock.lock(); _slowLink = newValue; lock.unlock() }
    }

    struct Offline: LocalizedError {
        var errorDescription: String? { "No internet connection." }
    }

    /// Throws `Offline` immediately when there's no network path.
    static func requireOnline() throws {
        if !online { throw Offline() }
    }

    static var constrained: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _constrained }
        set { lock.lock(); _constrained = newValue; lock.unlock() }
    }

    static func allows(_ s: DataSource) -> Bool {
        guard constrained else { return true }
        switch s.policy {
        case .live, .local, .apple: return true
        case .cached, .blocked: return false
        }
    }

    struct Blocked: LocalizedError {
        let source: DataSource
        var errorDescription: String? { NetGate.message(source) }
    }

    static func check(_ s: DataSource) throws {
        if !allows(s) { throw Blocked(source: s) }
    }

    static func message(_ s: DataSource) -> String {
        s.policy == .cached
            ? "\(s.title): not saved on this phone, and downloads are off in Constrained network mode. Prepare on Wi-Fi in About → Constrained network."
            : "\(s.title) is off in Constrained network mode."
    }
}

// MARK: - Mode and network detection

@MainActor
final class NetworkModeStore: ObservableObject {
    static let shared = NetworkModeStore()
    private static let d = UserDefaults.standard

    enum Mode: String, CaseIterable, Identifiable {
        case auto, on, off
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: return "Automatic"
            case .on: return "Always on"
            case .off: return "Off"
            }
        }
    }

    @Published var mode = Mode(rawValue: d.string(forKey: "constrainedMode") ?? "") ?? .auto {
        didSet { Self.d.set(mode.rawValue, forKey: "constrainedMode"); update() }
    }
    @Published var includeLowDataMode = d.bool(forKey: "constrainedLowData") {
        didSet { Self.d.set(includeLowDataMode, forKey: "constrainedLowData"); update() }
    }

    @Published private(set) var ultraConstrained = false
    @Published private(set) var lowDataMode = false
    @Published private(set) var expensive = false
    @Published private(set) var connected = true
    @Published private(set) var interface = "—"
    @Published private(set) var active = false

    /// True when this build can read NWPath.isUltraConstrained (built with the iOS 26 SDK and running iOS 26).
    let canDetectSatellite: Bool

    private let monitor = NWPathMonitor()

    init() {
        var can = false
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { can = true }
        #endif
        canDetectSatellite = can
        monitor.pathUpdateHandler = { [weak self] path in
            var ultra = false
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) { ultra = path.isUltraConstrained }
            #endif
            let low = path.isConstrained
            let exp = path.isExpensive
            let ok = path.status == .satisfied
            let name: String
            if path.usesInterfaceType(.wifi) { name = "Wi-Fi" }
            else if path.usesInterfaceType(.cellular) { name = ultra ? "Cellular (satellite)" : "Cellular" }
            else if path.usesInterfaceType(.wiredEthernet) { name = "Ethernet" }
            else if ok { name = "Other" }
            else { name = "No connection" }
            // Set synchronously so a request started right after a change sees it.
            NetGate.online = ok
            NetGate.slowLink = ultra
            Task { @MainActor in
                guard let self else { return }
                if name != self.interface || ok != self.connected || ultra != self.ultraConstrained || low != self.lowDataMode {
                    AppLog.shared.log("NET", "\(name)\(ok ? "" : " (no path)")\(ultra ? " · satellite/ultra-constrained" : "")\(low ? " · low data" : "")\(exp ? " · expensive" : "")")
                }
                self.ultraConstrained = ultra
                self.lowDataMode = low
                self.expensive = exp
                self.connected = ok
                self.interface = name
                self.update()
            }
        }
        monitor.start(queue: DispatchQueue(label: "net.monitor"))
        update()
    }

    private func update() {
        let on: Bool
        switch mode {
        case .on: on = true
        case .off: on = false
        case .auto: on = ultraConstrained || (includeLowDataMode && lowDataMode)
        }
        NetGate.constrained = on
        if active != on { active = on }
    }

    var reason: String {
        switch mode {
        case .on: return "Turned on manually"
        case .off: return "Turned off manually"
        case .auto:
            if ultraConstrained { return "Satellite (ultra-constrained) network detected" }
            if includeLowDataMode && lowDataMode { return "Low Data Mode is on" }
            return "Normal network"
        }
    }
}

// MARK: - Prepare on Wi-Fi

@MainActor
final class ConstrainedPrepStore: ObservableObject {
    static let shared = ConstrainedPrepStore()
    private static let d = UserDefaults.standard

    @Published var includeAirports = d.object(forKey: "prepAirports") as? Bool ?? true {
        didSet { Self.d.set(includeAirports, forKey: "prepAirports") }
    }
    @Published var includeObstacles = d.object(forKey: "prepObstacles") as? Bool ?? true {
        didSet { Self.d.set(includeObstacles, forKey: "prepObstacles") }
    }
    @Published var includeTerrain = d.bool(forKey: "prepTerrain") {
        didSet { Self.d.set(includeTerrain, forKey: "prepTerrain") }
    }
    @Published private(set) var running = false
    @Published private(set) var step: String?
    @Published private(set) var progress: Double?
    @Published private(set) var log: [String] = []
    @Published private(set) var lastPrepared = d.object(forKey: "prepLast") as? Date
    private var cancelled = false

    /// Airports from favorite routes and the current route.
    func plannedAirports() -> [NASRIndexEntry] {
        let nasr = NASRStore.shared
        var ids = AppState.shared.route.filter(\.isAirport).map(\.id)
        for r in FavoritesStore.shared.routes { ids += r.ids }
        var seen = Set<String>()
        var out: [NASRIndexEntry] = []
        for id in ids {
            guard let e = AppState.shared.route.first(where: { $0.id == id }) ?? nasr.resolve(id),
                  seen.insert(e.id).inserted else { continue }
            out.append(e)
        }
        return out
    }

    /// Centers for tile caching: planned airports plus the current position.
    func tileCenters() -> [CLLocationCoordinate2D] {
        var c = plannedAirports().compactMap { e -> CLLocationCoordinate2D? in
            guard let la = e.lat, let lo = e.lon else { return nil }
            return CLLocationCoordinate2D(latitude: la, longitude: lo)
        }
        if let loc = LocationTracker.shared.location?.coordinate { c.append(loc) }
        return c
    }

    func cancel() { cancelled = true }

    func run() async {
        guard !running else { return }
        running = true
        cancelled = false
        log = []
        defer { running = false; step = nil; progress = nil }

        let nasr = NASRStore.shared, tpp = TPPStore.shared

        step = "Airport database index"
        await nasr.loadIndex()
        if nasr.index.isEmpty { log.append("✗ Airport database: \(nasr.status ?? "failed")"); return }

        step = "Airport data, all states"
        let states = Array(Set(nasr.index.map(\.state))).filter { !$0.isEmpty }.sorted()
        var got = 0, failed = 0
        for (i, s) in states.enumerated() {
            if cancelled { log.append("Cancelled"); return }
            progress = Double(i) / Double(max(states.count, 1))
            do { if try await nasr.cacheStateFile(s) { got += 1 } } catch { failed += 1 }
        }
        progress = nil
        log.append(failed == 0 ? "✓ Airport data: \(states.count) states saved (\(got) new)" : "⚠︎ Airport data: \(failed) states failed")

        step = "Navaids, fixes and airspace"
        await AeroStore.shared.download()
        log.append(AeroStore.shared.meta != nil ? "✓ Navaids, fixes, airspace: cycle \(AeroStore.shared.meta!.effective)" : "✗ \(AeroStore.shared.status ?? "Aero data failed")")

        step = "Chart index (d-TPP)"
        await tpp.load()
        log.append(tpp.airports.isEmpty ? "✗ Chart index: \(tpp.status ?? "failed")" : "✓ Chart index: cycle \(tpp.cycle ?? "?")")

        step = "D-ATIS airport list"
        await DATISStore.shared.refreshIfNeeded(force: true)
        log.append("✓ D-ATIS list")

        step = "TFR list and shapes"
        await TFRStore.shared.refresh()
        log.append(TFRStore.shared.error == nil ? "✓ TFRs: \(TFRStore.shared.tfrs.count) with shapes saved" : "✗ \(TFRStore.shared.error ?? "TFRs failed")")

        if includeAirports {
            let offline = OfflineStore.shared
            let list = plannedAirports()
            for (i, e) in list.enumerated() {
                if cancelled { log.append("Cancelled"); return }
                step = "Offline airport \(e.id) (\(i + 1) of \(list.count))"
                if let p = offline.packages[e.id], p.expires > Date() { log.append("✓ \(e.id): already saved"); continue }
                let apt = try? await nasr.airport(e.id, state: e.state)
                let t = tpp.airports.first { $0.ident == e.id && $0.state == e.state } ?? tpp.airports.first { $0.ident == e.id }
                await offline.download(entry: e, airport: apt, tpp: t, cycle: tpp.cycle, nasrEffective: nasr.effective)
                log.append(offline.packages[e.id] != nil ? "✓ \(e.id): charts saved" : "✗ \(e.id): \(offline.messages[e.id] ?? "failed")")
            }
            if list.isEmpty { log.append("– No route or favorite airports to save") }
        }

        if !ChartDownloadStore.shared.enabled.isEmpty {
            step = "Charts (area download)"
            await ChartDownloadStore.shared.downloadSelected()
            log.append("✓ " + (ChartDownloadStore.shared.status ?? "Charts done"))
        }

        if includeObstacles {
            step = "Obstacles (DOF)"
            let o = ObstacleStore.shared
            if o.meta == nil || o.isExpired { await o.download() }
            log.append(o.meta != nil ? "✓ Obstacles saved" : "✗ Obstacles: \(o.status ?? "failed")")
        }
        if includeTerrain {
            step = "Terrain (Northeast)"
            await TerrainStore.shared.downloadRegion()
            log.append("✓ Terrain: \(TerrainStore.shared.downloaded.count) tiles on phone")
        }

        lastPrepared = Date()
        Self.d.set(lastPrepared, forKey: "prepLast")
        log.append("Done. Winds aloft and weather are still pulled live (they go stale too fast to save).")
    }
}

// MARK: - About → Constrained network

struct ConstrainedNetworkView: View {
    @ObservedObject private var net = NetworkModeStore.shared
    @ObservedObject private var prep = ConstrainedPrepStore.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @ObservedObject private var offline = OfflineStore.shared
    @ObservedObject private var tfr = TFRStore.shared
    @ObservedObject private var obstacles = ObstacleStore.shared
    @ObservedObject private var terrain = TerrainStore.shared

    var body: some View {
        List {
            Section {
                Picker("Constrained mode", selection: $net.mode) {
                    ForEach(NetworkModeStore.Mode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Also when Low Data Mode is on", isOn: $net.includeLowDataMode)
                HStack {
                    Text("Now")
                    Spacer()
                    Label(net.active ? "Constrained" : "Normal", systemImage: net.active ? "antenna.radiowaves.left.and.right.slash" : "wifi")
                        .foregroundStyle(net.active ? .orange : .green)
                        .font(.body.weight(.semibold))
                }
                row("Why", net.reason)
                row("Network", net.interface)
                row("Satellite (ultra-constrained)", net.canDetectSatellite ? (net.ultraConstrained ? "Yes" : "No") : "Can't detect (needs iOS 26 build)")
                row("Low Data Mode", net.lowDataMode ? "On" : "Off")
            } header: {
                Text("Mode")
            } footer: {
                Text("Automatic turns on when iOS reports a carrier satellite (ultra-constrained) link. In constrained mode only small live feeds are fetched; everything else comes from data saved on the phone.")
            }

            Section {
                ForEach(DataSource.allCases.filter { $0.policy == .live || $0.policy == .local }) { sourceRow($0, color: .green, icon: "checkmark.circle.fill") }
            } header: { Text("Live in constrained mode") }

            Section {
                ForEach(DataSource.allCases.filter { $0.policy == .cached }) { s in
                    sourceRow(s, color: .blue, icon: "internaldrive.fill", status: cacheStatus(s))
                }
            } header: { Text("Saved data only") }

            Section {
                ForEach(DataSource.allCases.filter { $0.policy == .blocked || $0.policy == .apple }) { s in
                    sourceRow(s, color: s.policy == .apple ? .secondary : .red,
                              icon: s.policy == .apple ? "questionmark.circle.fill" : "xmark.circle.fill")
                }
            } header: { Text("Turned off in constrained mode") }

            prepSection

            Section {
                Text("This build includes the com.apple.developer.networking.carrier-constrained.app-optimized entitlement (set to true). Apple has to approve it in the signing profile, and a free Apple ID through SideStore usually can't get that, so the entitlement may be removed when the app is installed. The mode on this screen works either way: detection and the limits on data are built into the app.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: { Text("Entitlement") }
        }
        .navigationTitle("Constrained network")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var prepSection: some View {
        let planned = prep.plannedAirports()
        let charts = ChartDownloadStore.shared
        return Section {
            if let d = prep.lastPrepared {
                row("Last prepared", d.formatted(date: .abbreviated, time: .shortened))
            }
            Toggle("Offline charts for route & favorite airports (\(planned.count))", isOn: $prep.includeAirports)
            Toggle("Obstacles (10 MB)", isOn: $prep.includeObstacles)
            Toggle("Terrain, Northeast (84 MB)", isOn: $prep.includeTerrain)
            NavigationLink {
                ChartDownloadsView()
            } label: {
                HStack {
                    Label("VFR / IFR low / IFR high charts", systemImage: "map")
                    Spacer()
                    Text(ChartDownloadStore.layers.filter { charts.enabled.contains($0.rawValue) }.map(\.title).joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }

            if prep.running {
                VStack(alignment: .leading, spacing: 6) {
                    Text(prep.step ?? "Working…").font(.subheadline)
                    if let p = prep.progress { ProgressView(value: p) } else { ProgressView() }
                }
                Button("Cancel", role: .destructive) { prep.cancel() }
            } else {
                Button {
                    Task { await prep.run() }
                } label: {
                    Label("Prepare for constrained mode", systemImage: "arrow.down.circle.fill")
                }
                .disabled(net.active)
                if net.active {
                    Text("Downloads are off while constrained mode is on. Connect to Wi-Fi, or set the mode to Off for a moment.")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
            ForEach(Array(prep.log.enumerated()), id: \.offset) { _, line in
                Text(line).font(.footnote)
            }
        } header: {
            Text("Prepare on Wi-Fi")
        } footer: {
            Text("Saves the airport database for every state, the chart index, D-ATIS list, TFR shapes, offline airport charts and the selected VFR/IFR charts so they work without a fast connection.")
        }
    }

    private func cacheStatus(_ s: DataSource) -> String? {
        switch s {
        case .nasr:
            let c = nasr.cacheInfo()
            return nasr.index.isEmpty ? "Not saved" : "\(c.states.count) states, \(ByteCountFormatter.string(fromByteCount: Int64(c.bytes), countStyle: .file))"
        case .tpp: return tpp.airports.isEmpty ? "Not saved" : "Cycle \(tpp.cycle ?? "?")"
        case .aero:
            let a = AeroStore.shared
            return a.meta == nil ? "Not saved" : "Cycle \(a.meta!.effective)" + (a.isExpired ? " (expired)" : "")
        case .chartPDF, .kneeboard: return "\(offline.packages.count) offline airports"
        case .tfrShapes: return TFRStore.savedShapesDate.map { "Saved \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Not saved"
        case .obstacles: return obstacles.meta == nil ? "Not saved" : (obstacles.isExpired ? "Saved, expired" : "Saved")
        case .terrain: return terrain.downloaded.isEmpty ? "Not saved" : "\(terrain.downloaded.count) tiles"
        case .chartTiles:
            let st = ChartDownloadStore.shared
            let parts = ChartDownloadStore.layers.compactMap { l -> String? in
                if let c = st.current(l) { return "\(l.title) \(ByteCountFormatter.string(fromByteCount: Int64(c.bytes), countStyle: .file))" }
                return st.expiredCycles(l).isEmpty ? nil : "\(l.title) expired"
            }
            return parts.isEmpty ? "Not saved" : parts.joined(separator: " · ")
        default: return nil
        }
    }

    private func sourceRow(_ s: DataSource, color: Color, icon: String, status: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.title)
                Text(s.note).font(.caption).foregroundStyle(.secondary)
                if let status { Text(status).font(.caption.weight(.semibold)).foregroundStyle(.blue) }
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k)
            Spacer()
            Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

extension URLRequest {
    /// Opt this request into carrier **satellite** (ultra-constrained) networking, plus constrained and
    /// expensive interfaces, so lightweight live data still loads when the only link is satellite.
    ///
    /// Only the small text-weather pulls (METAR/TAF/PIREP/SIGMET/winds/D-ATIS/NOTAM/TFR) call this; heavy
    /// downloads (chart tiles, plates, terrain, DOF) deliberately do NOT, so they never run up a satellite
    /// data bill — matching `DataSource.Policy`. `allowsUltraConstrainedNetworkAccess` is iOS 26.1+; the
    /// constrained/expensive flags default true but are set explicitly for clarity. Requires the
    /// carrier-constrained entitlements (see METARs.entitlements) to actually traverse a carrier satellite.
    func allowingSatellite() -> URLRequest {
        var r = self
        r.allowsConstrainedNetworkAccess = true
        r.allowsExpensiveNetworkAccess = true
        if #available(iOS 26.1, *) {
            r.allowsUltraConstrainedNetworkAccess = true
        }
        return r
    }
}
