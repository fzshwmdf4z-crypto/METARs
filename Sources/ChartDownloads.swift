import SwiftUI
import MapKit
import CoreLocation

// MARK: - Tiles saved on disk (read from any thread)

enum ChartTileStore {
    static let root: URL = {
        var u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChartTiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? u.setResourceValues(v)
        return u
    }()

    static func dir(_ key: String) -> URL { root.appendingPathComponent(key, isDirectory: true) }
    static func file(_ key: String, z: Int, x: Int, y: Int) -> URL {
        dir(key).appendingPathComponent("\(z)", isDirectory: true).appendingPathComponent("\(x)_\(y).png")
    }
    static func read(_ key: String, z: Int, x: Int, y: Int) -> Data? {
        try? Data(contentsOf: file(key, z: z, x: x, y: y))
    }
    static func exists(_ key: String, z: Int, x: Int, y: Int) -> Bool {
        FileManager.default.fileExists(atPath: file(key, z: z, x: x, y: y).path)
    }
    static func remove(_ key: String) { try? FileManager.default.removeItem(at: dir(key)) }

    struct TileKey: Hashable { let z, x, y: Int }

    static func tile(lat: Double, lon: Double, z: Int) -> (Int, Int) {
        let n = Double(1 << z)
        let x = Int((lon + 180) / 360 * n)
        let r = lat * .pi / 180
        let y = Int((1 - Foundation.log(tan(r) + 1 / cos(r)) / .pi) / 2 * n)
        let m = (1 << z) - 1
        return (min(max(x, 0), m), min(max(y, 0), m))
    }

    /// All tiles from zoom 5 to maxZ covering the boxes (south, west, north, east).
    static func keys(boxes: [(Double, Double, Double, Double)], maxZ: Int) -> [TileKey] {
        var out = Set<TileKey>()
        for (s, w, n, e) in boxes {
            for z in 5...max(5, maxZ) {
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

// MARK: - Downloader

@MainActor
final class ChartDownloadStore: ObservableObject {
    static let shared = ChartDownloadStore()
    private static let d = UserDefaults.standard

    /// The three charts that can be saved.
    static let layers: [ChartLayer] = [.vfr, .ifrLow, .ifrHigh]

    enum Region: String, CaseIterable, Identifiable {
        case northeast, route
        var id: String { rawValue }
        var title: String { self == .northeast ? "Northeast (NY & New England)" : "Around route & favorites" }
    }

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
    @Published var maxZoom: [String: Int] = (d.dictionary(forKey: "chartDLZoom") as? [String: Int]) ?? ["vfr": 11, "ifrLow": 10, "ifrHigh": 9] {
        didSet { Self.d.set(maxZoom, forKey: "chartDLZoom") }
    }
    @Published private(set) var meta: [String: Meta] = [:]
    @Published private(set) var running: String?
    @Published private(set) var progress: Double?
    @Published var status: String?
    private var cancelled = false

    init() {
        if let data = Self.d.data(forKey: "chartDLMeta"),
           let m = try? JSONDecoder().decode([String: Meta].self, from: data) { meta = m }
    }

    private func saveMeta() {
        if let data = try? JSONEncoder().encode(meta) { Self.d.set(data, forKey: "chartDLMeta") }
    }

    func zoom(_ l: ChartLayer) -> Int { min(maxZoom[l.rawValue] ?? 10, l.tiles?.maxZ ?? 12) }

    /// Approximate size per tile, for the estimate only.
    static func bytesPerTile(_ l: ChartLayer) -> Int {
        switch l {
        case .vfr: return 35_000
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

    func delete(_ l: ChartLayer) {
        ChartTileStore.remove(l.rawValue)
        meta[l.rawValue] = nil
        saveMeta()
    }

    func downloadSelected() async {
        for l in Self.layers where enabled.contains(l.rawValue) {
            if cancelled { break }
            await download(l)
        }
    }

    func download(_ l: ChartLayer) async {
        guard running == nil, let t = l.tiles else { return }
        guard NetGate.allows(.chartTiles) else { status = NetGate.message(.chartTiles); return }
        running = l.title
        cancelled = false
        progress = 0
        status = nil
        defer { running = nil; progress = nil }

        let key = l.rawValue
        let cycle = ChartCycle.start()
        // New chart cycle: start over so old charts don't mix with new ones.
        if let m = meta[key], m.cycleStart < cycle { ChartTileStore.remove(key) }

        let all = keys(l)
        let overlay = ChartTileOverlay(template: t.template, maxZ: t.maxZ)
        var done = 0, missing = 0, failed = 0
        var bytes = 0
        var made = Set<Int>()
        let fm = FileManager.default

        for start in stride(from: 0, to: all.count, by: 12) {
            if cancelled { status = "Cancelled"; break }
            let chunk = Array(all[start..<min(start + 12, all.count)])
            for z in Set(chunk.map(\.z)) where !made.contains(z) {
                try? fm.createDirectory(at: ChartTileStore.dir(key).appendingPathComponent("\(z)"), withIntermediateDirectories: true)
                made.insert(z)
            }
            let results = await withTaskGroup(of: (Int, Int).self) { g -> [(Int, Int)] in
                for k in chunk {
                    if ChartTileStore.exists(key, z: k.z, x: k.x, y: k.y) {
                        let size = ((try? fm.attributesOfItem(atPath: ChartTileStore.file(key, z: k.z, x: k.x, y: k.y).path))?[.size] as? Int) ?? 0
                        g.addTask { (1, size) }
                        continue
                    }
                    let url = overlay.url(forTilePath: MKTileOverlayPath(x: k.x, y: k.y, z: k.z, contentScaleFactor: 1))
                    let dest = ChartTileStore.file(key, z: k.z, x: k.x, y: k.y)
                    g.addTask {
                        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                        req.setValue("METARs-iOS (personal)", forHTTPHeaderField: "User-Agent")
                        for attempt in 0..<2 {
                            if let (data, r) = try? await URLSession.shared.data(for: req) {
                                let code = (r as? HTTPURLResponse)?.statusCode ?? 0
                                if code == 200, data.count > 100, UIImage(data: data) != nil {
                                    try? data.write(to: dest, options: .atomic)
                                    return (1, data.count)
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
                if ok == 1 { done += 1; bytes += b } else if ok == 0 { missing += 1 } else { failed += 1 }
            }
            progress = Double(start + chunk.count) / Double(max(all.count, 1))
            status = "\(l.title): \(done) of \(all.count) tiles, \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
        }

        meta[key] = Meta(tiles: done, bytes: bytes, maxZ: zoom(l), region: region.title,
                         downloaded: Date(), cycleStart: cycle)
        saveMeta()
        var s = "\(l.title): \(done) tiles saved (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))"
        if missing > 0 { s += ", \(missing) outside the chart" }
        if failed > 0 { s += ", \(failed) failed (run again to retry)" }
        status = s
    }
}

// MARK: - Screen

struct ChartDownloadsView: View {
    @ObservedObject private var store = ChartDownloadStore.shared
    @ObservedObject private var net = NetworkModeStore.shared

    var body: some View {
        List {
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
            } header: { Text("Area") }

            ForEach(ChartDownloadStore.layers) { l in layerSection(l) }

            Section {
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
                        Label("Download selected charts", systemImage: "arrow.down.circle.fill")
                    }
                    .disabled(net.active || store.enabled.isEmpty)
                }
                if let s = store.status { Text(s).font(.footnote) }
            } footer: {
                Text("Uses Wi-Fi-sized amounts of data. Saved tiles are used everywhere on the map, even with a good connection, and when you zoom past the saved detail the map enlarges the closest saved tile. VFR and IFR enroute charts change every 56 days; current cycle ends \(ChartCycle.next().formatted(date: .abbreviated, time: .omitted)).")
            }
        }
        .navigationTitle("Chart downloads")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func layerSection(_ l: ChartLayer) -> some View {
        let on = Binding(get: { store.enabled.contains(l.rawValue) },
                         set: { if $0 { store.enabled.insert(l.rawValue) } else { store.enabled.remove(l.rawValue) } })
        let zoom = Binding(get: { store.zoom(l) }, set: { store.maxZoom[l.rawValue] = $0 })
        let est = store.estimate(l)
        return Section {
            Toggle(isOn: on) { Label(l.title, systemImage: l.icon) }
            Stepper("Detail: zoom \(store.zoom(l))\(detailHint(l))", value: zoom, in: 6...(l.tiles?.maxZ ?? 12))
            row("Estimate", "\(est.tiles) tiles, ~\(ByteCountFormatter.string(fromByteCount: Int64(est.bytes), countStyle: .file))")
            if let m = store.meta[l.rawValue] {
                row("Saved", "\(m.tiles) tiles, \(ByteCountFormatter.string(fromByteCount: Int64(m.bytes), countStyle: .file)), zoom \(m.maxZ)")
                row("Area", m.region)
                HStack {
                    Text("Cycle ends")
                    Spacer()
                    Text(m.expires.formatted(date: .abbreviated, time: .omitted) + (m.expired ? " · EXPIRED" : ""))
                        .foregroundStyle(m.expired ? .red : .secondary)
                }
                Button("Delete \(l.title)", role: .destructive) { store.delete(l) }
                    .disabled(store.running != nil)
            } else {
                row("Saved", "Nothing yet")
            }
        }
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
