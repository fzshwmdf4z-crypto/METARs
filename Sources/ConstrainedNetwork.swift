import SwiftUI
import Network
import MapKit
import CoreLocation

// MARK: - Data sources and their constrained-network policy

/// Everything the app pulls from the network (see docs/DATA_SOURCES.md), with what happens in constrained mode.
enum DataSource: String, CaseIterable, Identifiable {
    case metar, mapMetarTaf, pirep, sigmet, datis, notams, tfrList, winds, gdl39
    case tfrShapes, nasr, tpp, chartPDF, kneeboard, chartTiles, obstacles, terrain
    case gairmet, navaid, traffic, radar, webPages, appleMap

    var id: String { rawValue }

    enum Policy { case live, local, cached, blocked, apple }

    var policy: Policy {
        switch self {
        case .metar, .mapMetarTaf, .pirep, .sigmet, .datis, .notams, .tfrList, .winds: return .live
        case .gdl39: return .local
        case .tfrShapes, .nasr, .tpp, .chartPDF, .kneeboard, .chartTiles, .obstacles, .terrain: return .cached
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
        case .tpp: return "Chart index (d-TPP)"
        case .chartPDF: return "Approach plates / diagrams"
        case .kneeboard: return "AOPA kneeboard"
        case .chartTiles: return "VFR/IFR/Topo map tiles"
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
        case .tpp: return "Saved index only"
        case .chartPDF: return "Offline airports only"
        case .kneeboard: return "Offline airports only"
        case .chartTiles: return "Saved tiles only; unsaved areas are blank"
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
            Task { @MainActor in
                guard let self else { return }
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

    @Published var tilesRadiusNM = d.object(forKey: "prepTilesRadius") as? Double ?? 100 {
        didSet { Self.d.set(tilesRadiusNM, forKey: "prepTilesRadius") }
    }
    @Published var tilesMaxZoom = d.object(forKey: "prepTilesMaxZoom") as? Int ?? 10 {
        didSet { Self.d.set(tilesMaxZoom, forKey: "prepTilesMaxZoom") }
    }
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

    var layer: ChartLayer {
        ChartLayer(rawValue: Self.d.string(forKey: "mapLayer") ?? "") ?? .vfr
    }

    /// Airports from favorite routes and the current route.
    func plannedAirports() -> [NASRIndexEntry] {
        let nasr = NASRStore.shared
        var ids = AppState.shared.route.map(\.id)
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

    struct TileKey: Hashable { let z, x, y: Int }

    func tileKeys() -> [TileKey] {
        guard let t = layer.tiles else { return [] }
        let maxZ = min(tilesMaxZoom, t.maxZ)
        var keys = Set<TileKey>()
        let radiusDeg = tilesRadiusNM / 60
        for c in tileCenters() {
            let latR = radiusDeg
            let lonR = radiusDeg / max(cos(c.latitude * .pi / 180), 0.2)
            for z in 5...max(5, maxZ) {
                let (x0, y0) = Self.tile(lat: min(c.latitude + latR, 85), lon: c.longitude - lonR, z: z)
                let (x1, y1) = Self.tile(lat: max(c.latitude - latR, -85), lon: c.longitude + lonR, z: z)
                for x in min(x0, x1)...max(x0, x1) {
                    for y in min(y0, y1)...max(y0, y1) { keys.insert(TileKey(z: z, x: x, y: y)) }
                }
            }
        }
        return keys.sorted { ($0.z, $0.x, $0.y) < ($1.z, $1.x, $1.y) }
    }

    static func tile(lat: Double, lon: Double, z: Int) -> (Int, Int) {
        let n = Double(1 << z)
        let x = Int((lon + 180) / 360 * n)
        let r = lat * .pi / 180
        let y = Int((1 - Foundation.log(tan(r) + 1 / cos(r)) / .pi) / 2 * n)
        let m = (1 << z) - 1
        return (min(max(x, 0), m), min(max(y, 0), m))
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

        let keys = tileKeys()
        if let t = layer.tiles, !keys.isEmpty {
            step = "\(layer.title) tiles"
            var done = 0, bad = 0
            let overlay = ChartTileOverlay(template: t.template, maxZ: t.maxZ)
            for chunk in stride(from: 0, to: keys.count, by: 8).map({ Array(keys[$0..<min($0 + 8, keys.count)]) }) {
                if cancelled { log.append("Cancelled after \(done) tiles"); return }
                await withTaskGroup(of: Bool.self) { g in
                    for k in chunk {
                        let url = overlay.url(forTilePath: MKTileOverlayPath(x: k.x, y: k.y, z: k.z, contentScaleFactor: 1))
                        g.addTask {
                            let req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 30)
                            guard let (_, r) = try? await ChartTileOverlay.session.data(for: req) else { return false }
                            return (r as? HTTPURLResponse)?.statusCode == 200
                        }
                    }
                    for await ok in g { if ok { done += 1 } else { bad += 1 } }
                }
                progress = Double(done + bad) / Double(keys.count)
            }
            progress = nil
            log.append("✓ \(layer.title) tiles: \(done) saved" + (bad > 0 ? ", \(bad) missing (outside chart coverage)" : ""))
        } else if layer.tiles == nil {
            log.append("– Map tiles skipped: \(layer.title) is an Apple base map")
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
        let keys = prep.tileKeys()
        let planned = prep.plannedAirports()
        return Section {
            if let d = prep.lastPrepared {
                row("Last prepared", d.formatted(date: .abbreviated, time: .shortened))
            }
            Toggle("Offline charts for route & favorite airports (\(planned.count))", isOn: $prep.includeAirports)
            Toggle("Obstacles (10 MB)", isOn: $prep.includeObstacles)
            Toggle("Terrain, Northeast (84 MB)", isOn: $prep.includeTerrain)
            Picker("Map tiles radius", selection: $prep.tilesRadiusNM) {
                ForEach([25.0, 50, 100, 200], id: \.self) { Text("\(Int($0)) NM").tag($0) }
            }
            Stepper("Tile detail: zoom \(prep.tilesMaxZoom)", value: $prep.tilesMaxZoom, in: 7...12)
            row("Tiles (\(prep.layer.title))", prep.layer.tiles == nil ? "Apple map, not saved"
                : "\(keys.count) tiles, ~\(max(1, keys.count * 30 / 1024)) MB")
            Text("Tiles are saved around \(prep.tileCenters().count) points: your route and favorite airports, plus your current position. Change the chart layer on the Map tab to save a different one.")
                .font(.footnote).foregroundStyle(.secondary)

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
            Text("Saves the airport database for every state, the chart index, D-ATIS list, TFR shapes, offline charts and map tiles so they work without a fast connection.")
        }
    }

    private func cacheStatus(_ s: DataSource) -> String? {
        switch s {
        case .nasr:
            let c = nasr.cacheInfo()
            return nasr.index.isEmpty ? "Not saved" : "\(c.states.count) states, \(ByteCountFormatter.string(fromByteCount: Int64(c.bytes), countStyle: .file))"
        case .tpp: return tpp.airports.isEmpty ? "Not saved" : "Cycle \(tpp.cycle ?? "?")"
        case .chartPDF, .kneeboard: return "\(offline.packages.count) offline airports"
        case .tfrShapes: return TFRStore.savedShapesDate.map { "Saved \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Not saved"
        case .obstacles: return obstacles.meta == nil ? "Not saved" : (obstacles.isExpired ? "Saved, expired" : "Saved")
        case .terrain: return terrain.downloaded.isEmpty ? "Not saved" : "\(terrain.downloaded.count) tiles"
        case .chartTiles: return ByteCountFormatter.string(fromByteCount: Int64(ChartTileOverlay.session.configuration.urlCache?.currentDiskUsage ?? 0), countStyle: .file) + " saved"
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
