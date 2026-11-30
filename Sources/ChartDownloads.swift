import SwiftUI
import MapKit
import CoreLocation

// MARK: - Tiles saved on disk (read/written from any thread)

/// Layout: Application Support/ChartTiles/<layer>/c<yyyyMMdd cycle>/<z>/<x>_<y>.png
enum ChartTileStore {
    /// Chart layers that are saved (all on the 56-day VFR/IFR enroute cycle).
    static let layerKeys: Set<String> = ["vfr", "tac", "ifrLow", "ifrHigh"]

    static let root: URL = {
        var u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChartTiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? u.setResourceValues(v)
        return u
    }()

    private static let lock = NSLock()
    private static var madeDirs = Set<String>()
    private static var bytes: [String: Int] = [:]          // current cycle, per layer
    private static var olderCycles: [String: [String]] = [:]  // newest first

    static func cycleID(_ start: Date = ChartCycle.start()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd"
        return "c" + f.string(from: start)
    }
    static func cycleDate(_ id: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd"
        return f.date(from: String(id.dropFirst())).map { $0.addingTimeInterval(9 * 3600) }
    }

    static func layerDir(_ key: String) -> URL { root.appendingPathComponent(key, isDirectory: true) }
    static func dir(_ key: String, _ cycle: String = cycleID()) -> URL { layerDir(key).appendingPathComponent(cycle, isDirectory: true) }
    static func file(_ key: String, _ cycle: String = cycleID(), z: Int, x: Int, y: Int) -> URL {
        dir(key, cycle).appendingPathComponent("\(z)", isDirectory: true).appendingPathComponent("\(x)_\(y).png")
    }
    static func exists(_ key: String, z: Int, x: Int, y: Int) -> Bool {
        FileManager.default.fileExists(atPath: file(key, z: z, x: x, y: y).path)
    }

    /// Current-cycle tile, or else the newest expired one (flagged).
    static func read(_ key: String, z: Int, x: Int, y: Int) -> (data: Data, expired: Bool)? {
        if let d = try? Data(contentsOf: file(key, z: z, x: x, y: y)) { return (d, false) }
        lock.lock(); let older = olderCycles[key] ?? []; lock.unlock()
        for c in older {
            if let d = try? Data(contentsOf: file(key, c, z: z, x: x, y: y)) { return (d, true) }
        }
        return nil
    }

    static var autoSave: Bool { UserDefaults.standard.object(forKey: "chartAutoSave") as? Bool ?? true }
    static var limitBytes: Int { (UserDefaults.standard.object(forKey: "chartAutoLimitMB") as? Int ?? 2000) << 20 }

    static func totalBytes() -> Int { lock.lock(); defer { lock.unlock() }; return bytes.values.reduce(0, +) }

    /// Save a tile into the current cycle. `force` = explicit download (ignores the auto-save switch and limit).
    @discardableResult
    static func save(_ key: String, z: Int, x: Int, y: Int, data: Data, force: Bool = false) -> Bool {
        guard layerKeys.contains(key), data.count > 100 else { return false }
        if !force && (!autoSave || totalBytes() >= limitBytes) { return false }
        let cycle = cycleID()
        let zdir = dir(key, cycle).appendingPathComponent("\(z)", isDirectory: true)
        lock.lock()
        let need = madeDirs.insert(zdir.path).inserted
        lock.unlock()
        if need { try? FileManager.default.createDirectory(at: zdir, withIntermediateDirectories: true) }
        let url = zdir.appendingPathComponent("\(x)_\(y).png")
        let isNew = !FileManager.default.fileExists(atPath: url.path)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        if isNew { lock.lock(); bytes[key, default: 0] += data.count; lock.unlock() }
        return true
    }

    struct CycleStats: Identifiable {
        let cycle: String
        let tiles: Int
        let bytes: Int
        var id: String { cycle }
        var start: Date? { ChartTileStore.cycleDate(cycle) }
        var expires: Date? { start?.addingTimeInterval(ChartCycle.length) }
        var current: Bool { cycle == ChartTileStore.cycleID() }
    }

    /// Walk the folders (slow-ish; call off the main thread). Also refreshes the in-memory totals.
    static func scan() -> [String: [CycleStats]] {
        let fm = FileManager.default
        let now = cycleID()
        var out: [String: [CycleStats]] = [:]
        var cur: [String: Int] = [:]
        var older: [String: [String]] = [:]
        for key in layerKeys {
            let cycles = ((try? fm.contentsOfDirectory(atPath: layerDir(key).path)) ?? []).filter { $0.hasPrefix("c") }.sorted(by: >)
            for c in cycles {
                var n = 0, b = 0
                if let e = fm.enumerator(at: dir(key, c), includingPropertiesForKeys: [.fileSizeKey]) {
                    for case let u as URL in e where u.pathExtension == "png" {
                        n += 1
                        b += (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    }
                }
                out[key, default: []].append(CycleStats(cycle: c, tiles: n, bytes: b))
                if c == now { cur[key] = b } else if c < now { older[key, default: []].append(c) }
            }
        }
        lock.lock(); bytes = cur; olderCycles = older; lock.unlock()
        return out
    }

    static func remove(_ key: String, cycle: String? = nil) {
        try? FileManager.default.removeItem(at: cycle.map { dir(key, $0) } ?? layerDir(key))
        lock.lock(); madeDirs = []; lock.unlock()
    }

    /// Build 32 saved tiles at <layer>/<z>/...; move them into a cycle folder.
    static func migrateFlatLayout(cycleStart: [String: Date]) {
        let fm = FileManager.default
        for key in layerKeys {
            let items = (try? fm.contentsOfDirectory(atPath: layerDir(key).path)) ?? []
            let zs = items.filter { Int($0) != nil }
            guard !zs.isEmpty else { continue }
            let c = cycleID(cycleStart[key] ?? ChartCycle.start())
            try? fm.createDirectory(at: dir(key, c), withIntermediateDirectories: true)
            for z in zs { try? fm.moveItem(at: layerDir(key).appendingPathComponent(z), to: dir(key, c).appendingPathComponent(z)) }
        }
    }

    struct TileKey: Hashable { let z, x, y: Int }

    static func tile(lat: Double, lon: Double, z: Int) -> (Int, Int) {
        let n = Double(1 << z)
        let x = Int((lon + 180) / 360 * n)
        let r = lat * .pi / 180
        let y = Int((1 - Foundation.log(tan(r) + 1 / cos(r)) / .pi) / 2 * n)
        let m = (1 << z) - 1
        return (min(max(x, 0), m), min(max(y, 0), m))
    }

    /// All tiles from minZ to maxZ covering the boxes (south, west, north, east).
    static func keys(boxes: [(Double, Double, Double, Double)], minZ: Int = 5, maxZ: Int) -> [TileKey] {
        var out = Set<TileKey>()
        for (s, w, n, e) in boxes {
            for z in minZ...max(minZ, maxZ) {
                let (x0, y0) = tile(lat: min(n, 85), lon: w, z: z)
                let (x1, y1) = tile(lat: max(s, -85), lon: e, z: z)
                for x in min(x0, x1)...max(x0, x1) {
                    for y in min(y0, y1)...max(y0, y1) { out.insert(TileKey(z: z, x: x, y: y)) }
                }
            }
        }
        return out.sorted { ($0.z, $0.x, $0.y) < ($1.z, $1.x, $1.y) }
    }
}

// MARK: - Fill in around what you look at

/// After the map settles, quietly saves the visible area a few levels coarser and up to two levels finer,
/// so zooming in later works offline. Only on an unconstrained network (optionally Wi-Fi only).
@MainActor
final class ChartAutoFill {
    static let shared = ChartAutoFill()
    private var task: Task<Void, Never>?
    static let maxPerView = 350

    var enabled: Bool { UserDefaults.standard.object(forKey: "chartAutoFill") as? Bool ?? true }
    var wifiOnly: Bool { UserDefaults.standard.object(forKey: "chartAutoFillWifiOnly") as? Bool ?? false }

    func viewed(_ map: MKMapView, layer: ChartLayer?) {
        task?.cancel()
        guard let layer, ChartTileStore.layerKeys.contains(layer.rawValue), let t = layer.tiles,
              ChartTileStore.autoSave, enabled, NetGate.allows(.chartTiles),
              NetworkModeStore.shared.connected,
              !(wifiOnly && NetworkModeStore.shared.expensive),
              ChartTileStore.totalBytes() < ChartTileStore.limitBytes else { return }
        let r = map.region
        guard r.span.longitudeDelta > 0, map.bounds.width > 0 else { return }
        let z = Int((Foundation.log2(360 * Double(map.bounds.width) / 256 / r.span.longitudeDelta)).rounded())
        let fillMax = min(ChartDownloadStore.shared.zoom(layer) + 1, t.maxZ, z + 2)
        let minZ = max(5, z - 3)
        guard fillMax >= minZ else { return }
        let pad = 0.15
        let box = (r.center.latitude - r.span.latitudeDelta * (0.5 + pad), r.center.longitude - r.span.longitudeDelta * (0.5 + pad),
                   r.center.latitude + r.span.latitudeDelta * (0.5 + pad), r.center.longitude + r.span.longitudeDelta * (0.5 + pad))
        let key = layer.rawValue
        let overlay = ChartTileOverlay(template: t.template, maxZ: t.maxZ)
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)      // wait until you stop panning
            guard !Task.isCancelled else { return }
            // Coarse levels first: cheap, and they're what the map enlarges when detail is missing.
            let wanted = ChartTileStore.keys(boxes: [box], minZ: minZ, maxZ: fillMax)
                .filter { !ChartTileStore.exists(key, z: $0.z, x: $0.x, y: $0.y) }
                .prefix(Self.maxPerView)
            guard !wanted.isEmpty else { return }
            let list = Array(wanted)
            for start in stride(from: 0, to: list.count, by: 4) {
                if Task.isCancelled || !NetGate.allows(.chartTiles) { return }
                await withTaskGroup(of: Void.self) { g in
                    for k in list[start..<min(start + 4, list.count)] {
                        let url = overlay.url(forTilePath: MKTileOverlayPath(x: k.x, y: k.y, z: k.z, contentScaleFactor: 1))
                        g.addTask(priority: .background) {
                            let req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 30)
                            if let (data, resp) = try? await ChartTileOverlay.session.data(for: req),
                               (resp as? HTTPURLResponse)?.statusCode == 200, UIImage(data: data) != nil {
                                ChartTileStore.save(key, z: k.z, x: k.x, y: k.y, data: data)
                            }
                        }
                    }
                }
            }
            self?.task = nil
            ChartDownloadStore.shared.rescanSoon()
        }
    }
}

// MARK: - Chart cycle (VFR sectionals and IFR enroute share the 56-day cycle)

enum ChartCycle {
    /// 2026-11-26 is a 56-day VFR/IFR enroute chart date.
    static let anchor = Date(timeIntervalSince1970: 1_795_651_200)   // 2026-11-26 00:00Z
    static let length: TimeInterval = 56 * 86_400

    static func start(for d: Date = Date()) -> Date {
        let n = floor(d.timeIntervalSince(anchor) / length)
        return anchor.addingTimeInterval(n * length + 9 * 3600)       // 0901Z effective
    }
    static func next(for d: Date = Date()) -> Date { start(for: d).addingTimeInterval(length) }
}

// MARK: - Downloader, stats and expiry

@MainActor
final class ChartDownloadStore: ObservableObject {
    static let shared = ChartDownloadStore()
    private static let d = UserDefaults.standard

    /// Charts that are saved (all on the 56-day VFR / IFR enroute cycle).
    static let layers: [ChartLayer] = [.vfr, .tac, .ifrLow, .ifrHigh]

    enum Region: String, CaseIterable, Identifiable {
        case northeast, route
        var id: String { rawValue }
        var title: String { self == .northeast ? "Northeast (NY & New England)" : "Around route & favorites" }
    }

    /// Record of the last full-area download per layer.
    struct Meta: Codable {
        var tiles: Int
        var bytes: Int
        var maxZ: Int
        var region: String
        var downloaded: Date
        var cycleStart: Date
        var expires: Date { cycleStart.addingTimeInterval(ChartCycle.length) }
        var expired: Bool { Date() >= expires }
    }

    @Published var region = Region(rawValue: d.string(forKey: "chartDLRegion") ?? "") ?? .northeast {
        didSet { Self.d.set(region.rawValue, forKey: "chartDLRegion") }
    }
    @Published var radiusNM = d.object(forKey: "chartDLRadius") as? Double ?? 100 {
        didSet { Self.d.set(radiusNM, forKey: "chartDLRadius") }
    }
    @Published var enabled: Set<String> = Set((d.string(forKey: "chartDLLayers") ?? "vfr,ifrLow,ifrHigh").split(separator: ",").map(String.init)) {
        didSet { Self.d.set(enabled.sorted().joined(separator: ","), forKey: "chartDLLayers") }
    }
    @Published var maxZoom: [String: Int] = (d.dictionary(forKey: "chartDLZoom") as? [String: Int]) ?? ["vfr": 11, "tac": 12, "ifrLow": 10, "ifrHigh": 9] {
        didSet { Self.d.set(maxZoom, forKey: "chartDLZoom") }
    }
    @Published var autoSave = ChartTileStore.autoSave { didSet { Self.d.set(autoSave, forKey: "chartAutoSave") } }
    @Published var autoFill = d.object(forKey: "chartAutoFill") as? Bool ?? true { didSet { Self.d.set(autoFill, forKey: "chartAutoFill") } }
    @Published var autoFillWifiOnly = d.object(forKey: "chartAutoFillWifiOnly") as? Bool ?? false { didSet { Self.d.set(autoFillWifiOnly, forKey: "chartAutoFillWifiOnly") } }
    @Published var limitMB = d.object(forKey: "chartAutoLimitMB") as? Int ?? 2000 { didSet { Self.d.set(limitMB, forKey: "chartAutoLimitMB") } }

    @Published private(set) var meta: [String: Meta] = [:]
    @Published private(set) var stats: [String: [ChartTileStore.CycleStats]] = [:]
    @Published private(set) var expiredInUse: Set<String> = []
    @Published private(set) var running: String?
    @Published private(set) var progress: Double?
    @Published var status: String?
    private var cancelled = false
    private var rescanTask: Task<Void, Never>?

    init() {
        if let data = Self.d.data(forKey: "chartDLMeta"),
           let m = try? JSONDecoder().decode([String: Meta].self, from: data) { meta = m }
        let starts = meta.mapValues(\.cycleStart)
        Task.detached(priority: .utility) {
            ChartTileStore.migrateFlatLayout(cycleStart: starts)
            let s = ChartTileStore.scan()
            await MainActor.run { ChartDownloadStore.shared.apply(s) }
        }
    }

    private func saveMeta() {
        if let data = try? JSONEncoder().encode(meta) { Self.d.set(data, forKey: "chartDLMeta") }
    }

    private func apply(_ s: [String: [ChartTileStore.CycleStats]]) {
        stats = s
        // Keep one expired cycle as an offline fallback; delete anything older.
        let now = ChartTileStore.cycleID()
        for (key, cycles) in s {
            let old = cycles.filter { $0.cycle < now }.sorted { $0.cycle > $1.cycle }
            for c in old.dropFirst() { ChartTileStore.remove(key, cycle: c.cycle) }
        }
    }

    func rescan() {
        Task.detached(priority: .utility) {
            let s = ChartTileStore.scan()
            await MainActor.run { ChartDownloadStore.shared.apply(s) }
        }
    }

    /// Coalesce rescans after many small saves.
    func rescanSoon() {
        rescanTask?.cancel()
        rescanTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { rescan() }
        }
    }

    nonisolated static func noteExpiredServed(_ key: String) {
        Task { @MainActor in
            let s = ChartDownloadStore.shared
            if !s.expiredInUse.contains(key) { s.expiredInUse.insert(key) }
        }
    }
    func clearExpiredInUse() { expiredInUse = [] }

    func current(_ l: ChartLayer) -> ChartTileStore.CycleStats? { stats[l.rawValue]?.first { $0.current } }
    func expiredCycles(_ l: ChartLayer) -> [ChartTileStore.CycleStats] { (stats[l.rawValue] ?? []).filter { !$0.current } }
    var totalBytes: Int { stats.values.flatMap { $0 }.reduce(0) { $0 + $1.bytes } }

    /// Short summary for About: worst status across saved charts.
    var expirySummary: (text: String, warn: Bool)? {
        let saved = Self.layers.filter { current($0) != nil || !expiredCycles($0).isEmpty }
        guard !saved.isEmpty else { return nil }
        if saved.contains(where: { current($0) == nil }) { return ("Expired charts saved", true) }
        let days = Int(ChartCycle.next().timeIntervalSinceNow / 86_400)
        return (days <= 7 ? "Expire in \(max(days, 0)) d" : "Current to \(ChartCycle.next().formatted(.dateTime.month(.abbreviated).day()))", days <= 7)
    }

    func zoom(_ l: ChartLayer) -> Int { min(maxZoom[l.rawValue] ?? 10, l.tiles?.maxZ ?? 12) }

    /// Approximate size per tile, for the estimate only.
    static func bytesPerTile(_ l: ChartLayer) -> Int {
        switch l {
        case .vfr, .tac: return 35_000
        case .ifrLow: return 22_000
        default: return 15_000
        }
    }

    func boxes() -> [(Double, Double, Double, Double)] {
        switch region {
        case .northeast:
            return [(40.0, -80.0, 47.6, -66.8)]
        case .route:
            let r = radiusNM / 60
            return ConstrainedPrepStore.shared.tileCenters().map { c in
                let lr = r / max(cos(c.latitude * .pi / 180), 0.2)
                return (c.latitude - r, c.longitude - lr, c.latitude + r, c.longitude + lr)
            }
        }
    }

    func keys(_ l: ChartLayer) -> [ChartTileStore.TileKey] {
        ChartTileStore.keys(boxes: boxes(), maxZ: zoom(l))
    }

    func estimate(_ l: ChartLayer) -> (tiles: Int, bytes: Int) {
        let n = keys(l).count
        return (n, n * Self.bytesPerTile(l))
    }

    func cancel() { cancelled = true }

    func delete(_ l: ChartLayer, cycle: String? = nil) {
        ChartTileStore.remove(l.rawValue, cycle: cycle)
        if cycle == nil || cycle == ChartTileStore.cycleID() { meta[l.rawValue] = nil; saveMeta() }
        expiredInUse.remove(l.rawValue)
        rescan()
    }

    func downloadSelected() async {
        cancelled = false
        for l in Self.layers where enabled.contains(l.rawValue) {
            if cancelled { break }
            await download(l)
        }
    }

    /// Fill the chosen area. Tiles already saved this cycle (by browsing or an earlier download) are skipped.
    func download(_ l: ChartLayer) async {
        guard running == nil, let t = l.tiles else { return }
        guard NetGate.allows(.chartTiles) else { status = NetGate.message(.chartTiles); return }
        running = l.title
        progress = 0
        status = nil
        defer { running = nil; progress = nil; rescan() }

        let key = l.rawValue
        let all = keys(l)
        let overlay = ChartTileOverlay(template: t.template, maxZ: t.maxZ)
        var have = 0, got = 0, missing = 0, failed = 0, bytes = 0

        for start in stride(from: 0, to: all.count, by: 12) {
            if cancelled { status = "Cancelled"; break }
            let chunk = Array(all[start..<min(start + 12, all.count)])
            let results = await withTaskGroup(of: (Int, Int).self) { g -> [(Int, Int)] in
                for k in chunk {
                    if ChartTileStore.exists(key, z: k.z, x: k.x, y: k.y) { g.addTask { (2, 0) }; continue }
                    let url = overlay.url(forTilePath: MKTileOverlayPath(x: k.x, y: k.y, z: k.z, contentScaleFactor: 1))
                    g.addTask {
                        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                        req.setValue("METARs-iOS (personal)", forHTTPHeaderField: "User-Agent")
                        for attempt in 0..<2 {
                            if let (data, r) = try? await URLSession.shared.data(for: req) {
                                let code = (r as? HTTPURLResponse)?.statusCode ?? 0
                                if code == 200, data.count > 100, UIImage(data: data) != nil {
                                    return ChartTileStore.save(key, z: k.z, x: k.x, y: k.y, data: data, force: true) ? (1, data.count) : (-1, 0)
                                }
                                if code == 404 || code == 400 || code == 200 { return (0, 0) }   // outside the chart
                            }
                            if attempt == 0 { try? await Task.sleep(nanoseconds: 500_000_000) }
                        }
                        return (-1, 0)
                    }
                }
                var out: [(Int, Int)] = []
                for await r in g { out.append(r) }
                return out
            }
            for (ok, b) in results {
                switch ok {
                case 2: have += 1
                case 1: got += 1; bytes += b
                case 0: missing += 1
                default: failed += 1
                }
            }
            progress = Double(start + chunk.count) / Double(max(all.count, 1))
            status = "\(l.title): \(have + got) of \(all.count) tiles (\(got) new, \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))"
        }

        if !cancelled {
            meta[key] = Meta(tiles: have + got, bytes: bytes, maxZ: zoom(l), region: region.title,
                             downloaded: Date(), cycleStart: ChartCycle.start())
            saveMeta()
        }
        var s = "\(l.title): \(have + got) tiles on phone (\(got) new, \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))"
        if missing > 0 { s += ", \(missing) outside the chart" }
        if failed > 0 { s += ", \(failed) failed (run again to retry)" }
        status = s
    }
}

// MARK: - Screen

struct ChartDownloadsView: View {
    @ObservedObject private var store = ChartDownloadStore.shared
    @ObservedObject private var net = NetworkModeStore.shared

    private func size(_ b: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file) }

    var body: some View {
        List {
            Section {
                HStack {
                    Text("Current cycle")
                    Spacer()
                    Text("\(ChartCycle.start().formatted(date: .abbreviated, time: .omitted)) – \(ChartCycle.next().formatted(date: .abbreviated, time: .omitted))")
                        .foregroundStyle(.secondary)
                }
                row("On phone", size(store.totalBytes))
                if let e = store.expirySummary {
                    HStack {
                        Text("Status")
                        Spacer()
                        Text(e.text).foregroundStyle(e.warn ? .orange : .green)
                    }
                }
            } header: { Text("Charts") } footer: {
                Text("VFR sectionals, TACs and IFR enroute charts change every 56 days. Expired tiles are kept for one cycle as an offline fallback; the map warns when it shows them.")
            }

            Section {
                Toggle("Save charts as I browse", isOn: $store.autoSave)
                Toggle("Fill in around what I view", isOn: $store.autoFill).disabled(!store.autoSave)
                Toggle("Fill in on Wi-Fi only", isOn: $store.autoFillWifiOnly).disabled(!store.autoSave || !store.autoFill)
                Picker("Auto-save limit", selection: $store.limitMB) {
                    ForEach([500, 1000, 2000, 4000], id: \.self) { Text($0 >= 1000 ? "\($0 / 1000) GB" : "\($0) MB").tag($0) }
                }
            } header: { Text("Automatic") } footer: {
                Text("Every chart tile you look at is saved for this cycle. When you stop panning, the app also saves the area you're looking at a few zoom levels coarser and up to two finer (up to the detail set below, at most \(ChartAutoFill.maxPerView) tiles per view), so looking over a route before a flight caches it. Nothing is fetched in constrained mode. Area downloads below aren't limited.")
            }

            ForEach(ChartDownloadStore.layers) { l in layerSection(l) }

            Section {
                Picker("Area", selection: $store.region) {
                    ForEach(ChartDownloadStore.Region.allCases) { Text($0.title).tag($0) }
                }
                if store.region == .route {
                    Picker("Radius", selection: $store.radiusNM) {
                        ForEach([25.0, 50, 100, 200], id: \.self) { Text("\(Int($0)) NM").tag($0) }
                    }
                    Text("Around \(ConstrainedPrepStore.shared.tileCenters().count) points: route and favorite airports, plus your current position.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let r = store.running {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Downloading \(r)…")
                        if let p = store.progress { ProgressView(value: p) }
                    }
                    Button("Cancel", role: .destructive) { store.cancel() }
                } else {
                    Button {
                        Task { await store.downloadSelected() }
                    } label: {
                        Label("Download selected charts for area", systemImage: "arrow.down.circle.fill")
                    }
                    .disabled(net.active || store.enabled.isEmpty)
                }
                if let s = store.status { Text(s).font(.footnote) }
            } header: { Text("Download an area") } footer: {
                Text("Fills in every tile for the area, skipping tiles already saved. Use it on Wi-Fi.")
            }
        }
        .navigationTitle("Chart downloads")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { store.rescan() }
    }

    private func layerSection(_ l: ChartLayer) -> some View {
        let on = Binding(get: { store.enabled.contains(l.rawValue) },
                         set: { if $0 { store.enabled.insert(l.rawValue) } else { store.enabled.remove(l.rawValue) } })
        let zoom = Binding(get: { store.zoom(l) }, set: { store.maxZoom[l.rawValue] = $0 })
        let est = store.estimate(l)
        let cur = store.current(l)
        return Section {
            Toggle(isOn: on) { Label("Include in area download", systemImage: l.icon) }
            Stepper("Detail: zoom \(store.zoom(l))\(detailHint(l))", value: zoom, in: 6...(l.tiles?.maxZ ?? 12))
            row("Area estimate", "\(est.tiles) tiles, ~\(size(est.bytes))")
            if let cur {
                HStack {
                    Text("This cycle")
                    Spacer()
                    Text("\(cur.tiles) tiles, \(size(cur.bytes))").foregroundStyle(.secondary)
                }
                HStack {
                    Text("Expires")
                    Spacer()
                    let days = Int(ChartCycle.next().timeIntervalSinceNow / 86_400)
                    Text(ChartCycle.next().formatted(date: .abbreviated, time: .omitted) + (days <= 7 ? " · \(max(days, 0)) days" : ""))
                        .foregroundStyle(days <= 7 ? .orange : .secondary)
                }
            } else {
                row("This cycle", "Nothing saved")
            }
            if let m = store.meta[l.rawValue], !m.expired {
                row("Area downloaded", "\(m.region), zoom \(m.maxZ), \(m.downloaded.formatted(date: .abbreviated, time: .omitted))")
            }
            ForEach(store.expiredCycles(l)) { c in
                HStack {
                    VStack(alignment: .leading) {
                        Text("Expired \(c.expires?.formatted(date: .abbreviated, time: .omitted) ?? "")").foregroundStyle(.red)
                        Text("\(c.tiles) tiles, \(size(c.bytes)) · offline fallback").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Delete", role: .destructive) { store.delete(l, cycle: c.cycle) }
                        .buttonStyle(.borderless)
                }
            }
            if cur != nil || !store.expiredCycles(l).isEmpty {
                Button("Delete all \(l.title) tiles", role: .destructive) { store.delete(l) }
                    .disabled(store.running != nil)
            }
        } header: { Text(l.title) }
    }

    private func detailHint(_ l: ChartLayer) -> String {
        let z = store.zoom(l)
        if z >= (l.tiles?.maxZ ?? 12) { return " (full)" }
        if l == .vfr && z == 11 { return " (readable)" }
        return ""
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k)
            Spacer()
            Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
    }
}
