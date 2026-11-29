import SwiftUI
import MapKit

// MARK: - Obstacles (FAA DOF)

/// Immutable obstacle table with a 1°x1° bucket index (safe to read from render threads).
final class ObstacleData {
    let lat: [Float], lon: [Float]
    let agl: [UInt16], amsl: [UInt16]
    let type: [UInt8], flags: [UInt8]
    let types: [String]
    let buckets: [Int: [Int32]]

    init(raw: Data, types: [String]) {
        let n = raw.count / 14
        var la = [Float](repeating: 0, count: n), lo = la
        var ag = [UInt16](repeating: 0, count: n), am = ag
        var ty = [UInt8](repeating: 0, count: n), fl = ty
        var b: [Int: [Int32]] = [:]
        raw.withUnsafeBytes { p in
            for i in 0..<n {
                let o = i * 14
                let latI = p.loadUnaligned(fromByteOffset: o, as: Int32.self)
                let lonI = p.loadUnaligned(fromByteOffset: o + 4, as: Int32.self)
                la[i] = Float(latI) / 1e5
                lo[i] = Float(lonI) / 1e5
                ag[i] = p.loadUnaligned(fromByteOffset: o + 8, as: UInt16.self)
                am[i] = p.loadUnaligned(fromByteOffset: o + 10, as: UInt16.self)
                ty[i] = p.load(fromByteOffset: o + 12, as: UInt8.self)
                fl[i] = p.load(fromByteOffset: o + 13, as: UInt8.self)
                b[Self.key(Double(la[i]), Double(lo[i])), default: []].append(Int32(i))
            }
        }
        lat = la; lon = lo; agl = ag; amsl = am; type = ty; flags = fl
        self.types = types
        buckets = b
    }

    static func key(_ lat: Double, _ lon: Double) -> Int { Int(floor(lat) + 90) * 1000 + Int(floor(lon) + 180) }

    func indices(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) -> [Int32] {
        var out: [Int32] = []
        guard maxLat - minLat < 30, maxLon - minLon < 40 else { return out }
        for la in Int(floor(minLat))...Int(floor(maxLat)) {
            for lo in Int(floor(minLon))...Int(floor(maxLon)) {
                if let b = buckets[Self.key(Double(la), Double(lo))] { out += b }
            }
        }
        return out
    }

    func typeName(_ i: Int) -> String { Int(type[i]) < types.count ? types[Int(type[i])] : "OBSTACLE" }
}

struct ObstacleInfo: Identifiable {
    let id: Int
    let type: String
    let agl: Int, amsl: Int
    let lit: Bool, verified: Bool, marked: Bool
    let lat: Double, lon: Double
}

@MainActor
final class ObstacleStore: ObservableObject {
    static let shared = ObstacleStore()
    struct Meta: Codable { let currency: String; let file: String; let count: Int; let types: [String]; let nextCurrency: String; let nextRelease: String; let built: String? }

    @Published private(set) var meta: Meta?
    @Published private(set) var data: ObstacleData?
    @Published private(set) var downloading = false
    @Published var status: String?

    private static let base = URL(string: "https://github.com/fzshwmdf4z-crypto/METARs/releases/download/dof-latest/")!
    private static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Obstacles")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    init() {
        if let d = try? Data(contentsOf: Self.dir.appendingPathComponent("dof-meta.json")),
           let m = try? JSONDecoder().decode(Meta.self, from: d) { meta = m }
    }

    /// Data stops being current at the next DOF currency date.
    var expires: Date? { meta.flatMap { Self.day($0.nextRelease) } }
    var isExpired: Bool { expires.map { Date() >= $0 } ?? false }
    var fileBytes: Int { ((try? FileManager.default.attributesOfItem(atPath: Self.dir.appendingPathComponent("dof.bin.z").path))?[.size] as? Int) ?? 0 }

    static func day(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy-MM-dd"
        return f.date(from: s)
    }

    /// Load the downloaded file into memory (on demand, when the layer is shown).
    func loadIfNeeded() async {
        guard data == nil, let m = meta,
              let blob = try? Data(contentsOf: Self.dir.appendingPathComponent("dof.bin.z")) else { return }
        let types = m.types
        data = await Task.detached(priority: .userInitiated) { () -> ObstacleData? in
            guard let raw = try? (blob as NSData).decompressed(using: .zlib) as Data else { return nil }
            return ObstacleData(raw: raw, types: types)
        }.value
    }

    func download() async {
        downloading = true
        defer { downloading = false }
        status = "Downloading FAA obstacle file…"
        do {
            let (md, mr) = try await URLSession.shared.data(from: Self.base.appendingPathComponent("dof-meta.json"))
            guard (mr as? HTTPURLResponse)?.statusCode == 200 else { status = "Obstacle data not published yet"; return }
            let m = try JSONDecoder().decode(Meta.self, from: md)
            let (bd, br) = try await URLSession.shared.data(from: Self.base.appendingPathComponent("dof.bin.z"))
            guard (br as? HTTPURLResponse)?.statusCode == 200 else { status = "Download failed"; return }
            try bd.write(to: Self.dir.appendingPathComponent("dof.bin.z"), options: .atomic)
            try md.write(to: Self.dir.appendingPathComponent("dof-meta.json"), options: .atomic)
            meta = m
            data = nil
            await loadIfNeeded()
            status = nil
        } catch let err {
            status = err.localizedDescription
        }
    }

    func delete() {
        try? FileManager.default.removeItem(at: Self.dir)
        meta = nil; data = nil
    }
}

// MARK: - Terrain (SRTM)

/// Elevation tiles (1°x1°, 1200x1200 cells of 3″, metres). Thread-safe LRU cache.
final class TerrainCache: @unchecked Sendable {
    static let shared = TerrainCache()
    private let lock = NSLock()
    private var tiles: [String: [Int16]] = [:]
    private var order: [String] = []
    private var missing = Set<String>()
    private let size = 1200

    static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Terrain")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func name(lat: Int, lon: Int) -> String {
        "\(lat >= 0 ? "N" : "S")\(String(format: "%02d", abs(lat)))\(lon < 0 ? "W" : "E")\(String(format: "%03d", abs(lon)))"
    }

    func invalidate() {
        lock.lock(); tiles = [:]; order = []; missing = []; lock.unlock()
    }

    private func tile(_ name: String) -> [Int16]? {
        lock.lock()
        if let t = tiles[name] { lock.unlock(); return t }
        if missing.contains(name) { lock.unlock(); return nil }
        lock.unlock()
        guard let blob = try? Data(contentsOf: Self.dir.appendingPathComponent("\(name).ter")),
              let raw = try? (blob as NSData).decompressed(using: .zlib) as Data,
              raw.count == size * size * 2 else {
            lock.lock(); missing.insert(name); lock.unlock()
            return nil
        }
        var g = [Int16](repeating: 0, count: size * size)
        raw.withUnsafeBytes { p in
            for r in 0..<size {
                var acc: Int32 = 0
                for c in 0..<size {
                    let v = Int32(p.loadUnaligned(fromByteOffset: (r * size + c) * 2, as: Int16.self))
                    acc = c == 0 ? v : Int32(Int16(truncatingIfNeeded: acc + v))
                    g[r * size + c] = Int16(truncatingIfNeeded: acc)
                }
            }
        }
        lock.lock()
        tiles[name] = g
        order.append(name)
        if order.count > 16 { tiles[order.removeFirst()] = nil }
        lock.unlock()
        return g
    }

    /// Elevation in metres at a coordinate, nil if no tile on the phone.
    func elevation(lat: Double, lon: Double) -> Int16? {
        let la = Int(floor(lat)), lo = Int(floor(lon))
        guard let g = tile(Self.name(lat: la, lon: lo)) else { return nil }
        let r = min(size - 1, max(0, Int((Double(la + 1) - lat) * Double(size))))
        let c = min(size - 1, max(0, Int((lon - Double(lo)) * Double(size))))
        return g[r * size + c]
    }
}

@MainActor
final class TerrainStore: ObservableObject {
    static let shared = TerrainStore()
    struct Tile: Codable { let name: String; let lat: Int; let lon: Int; let size: Int; let bytes: Int; let maxM: Int }
    struct Index: Codable { let region: String; let source: String; let resolution: String; let built: String; let tiles: [Tile] }

    @Published private(set) var index: Index?
    @Published private(set) var downloaded: Set<String> = []
    @Published private(set) var progress: Double?
    @Published var status: String?

    private static let base = URL(string: "https://github.com/fzshwmdf4z-crypto/METARs/releases/download/terrain-ne/")!

    init() {
        if let d = try? Data(contentsOf: TerrainCache.dir.appendingPathComponent("terrain-index.json")),
           let i = try? JSONDecoder().decode(Index.self, from: d) { index = i }
        refreshDownloaded()
    }

    func refreshDownloaded() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: TerrainCache.dir.path)) ?? []
        downloaded = Set(files.filter { $0.hasSuffix(".ter") }.map { String($0.dropLast(4)) })
    }

    var bytesOnPhone: Int {
        downloaded.reduce(0) { s, n in
            s + (((try? FileManager.default.attributesOfItem(atPath: TerrainCache.dir.appendingPathComponent("\(n).ter").path))?[.size] as? Int) ?? 0)
        }
    }

    func downloadRegion() async {
        progress = 0
        defer { progress = nil }
        do {
            let (d, r) = try await URLSession.shared.data(from: Self.base.appendingPathComponent("terrain-index.json"))
            guard (r as? HTTPURLResponse)?.statusCode == 200 else { status = "Terrain not published yet"; return }
            let idx = try JSONDecoder().decode(Index.self, from: d)
            try d.write(to: TerrainCache.dir.appendingPathComponent("terrain-index.json"), options: .atomic)
            index = idx
            for (i, t) in idx.tiles.enumerated() {
                let (td, tr) = try await URLSession.shared.data(from: Self.base.appendingPathComponent("\(t.name).ter"))
                if (tr as? HTTPURLResponse)?.statusCode == 200 {
                    try td.write(to: TerrainCache.dir.appendingPathComponent("\(t.name).ter"), options: .atomic)
                }
                progress = Double(i + 1) / Double(idx.tiles.count)
                if i % 5 == 0 { refreshDownloaded() }
            }
            refreshDownloaded()
            TerrainCache.shared.invalidate()
            status = nil
        } catch let err {
            status = err.localizedDescription
        }
    }

    func delete() {
        try? FileManager.default.removeItem(at: TerrainCache.dir)
        TerrainCache.shared.invalidate()
        index = nil
        refreshDownloaded()
    }
}

// MARK: - Map layers

/// Shared rendering settings (read from render threads).
struct TerrainSettings: Equatable {
    var relative: Bool          // true: red/yellow vs reference altitude; false: shaded relief
    var referenceFt: Double
}

final class TerrainOverlay: MKTileOverlay {
    var settings: TerrainSettings
    init(settings: TerrainSettings) {
        self.settings = settings
        super.init(urlTemplate: nil)
        minimumZ = 6
        maximumZ = 16
        canReplaceMapContent = false
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        let s = settings
        DispatchQueue.global(qos: .userInitiated).async {
            result(Self.render(path, s), nil)
        }
    }

    private static func render(_ p: MKTileOverlayPath, _ s: TerrainSettings) -> Data? {
        let n = 256, z = Double(p.z)
        let scale = Double(1 << p.z)
        // Elevation grid with a 1-pixel border for hillshade
        var e = [Double](repeating: .nan, count: (n + 2) * (n + 2))
        var any = false
        for py in -1...n {
            let ty = (Double(p.y) + (Double(py) + 0.5) / Double(n)) / scale
            let lat = atan(sinh(.pi * (1 - 2 * ty))) * 180 / .pi
            for px in -1...n {
                let lon = (Double(p.x) + (Double(px) + 0.5) / Double(n)) / scale * 360 - 180
                if let v = TerrainCache.shared.elevation(lat: lat, lon: lon) {
                    e[(py + 1) * (n + 2) + (px + 1)] = Double(v)
                    any = true
                }
            }
        }
        guard any else { return nil }
        let midLat = atan(sinh(.pi * (1 - 2 * (Double(p.y) + 0.5) / scale))) * 180 / .pi
        let mpp = 156_543.03 * cos(midLat * .pi / 180) / pow(2, z) / (Double(n) / 256)
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let refM = s.referenceFt * 0.3048
        for y in 0..<n {
            for x in 0..<n {
                let c = e[(y + 1) * (n + 2) + (x + 1)]
                guard !c.isNaN, c > 0.5 else { continue }    // no data / sea level water
                var r = 0.0, g = 0.0, b = 0.0, a = 0.0
                if s.relative {
                    if c > refM - 30.48 { r = 220; g = 30; b = 30; a = 150 }          // within 100 ft or above
                    else if c > refM - 304.8 { r = 235; g = 200; b = 20; a = 120 }    // within 1,000 ft
                    else { continue }
                } else {
                    let ft = c * 3.28084
                    let stops: [(Double, (Double, Double, Double))] = [
                        (0, (70, 130, 70)), (1000, (120, 160, 85)), (2000, (175, 180, 105)),
                        (3000, (190, 160, 115)), (4000, (165, 130, 95)), (5000, (200, 190, 180)), (6500, (245, 245, 245))]
                    var col = stops.last!.1
                    for i in 1..<stops.count where ft <= stops[i].0 {
                        let f = (ft - stops[i - 1].0) / (stops[i].0 - stops[i - 1].0)
                        let c0 = stops[i - 1].1, c1 = stops[i].1
                        col = (c0.0 + (c1.0 - c0.0) * f, c0.1 + (c1.1 - c0.1) * f, c0.2 + (c1.2 - c0.2) * f)
                        break
                    }
                    func at(_ dx: Int, _ dy: Int) -> Double {
                        let v = e[(y + 1 + dy) * (n + 2) + (x + 1 + dx)]
                        return v.isNaN ? c : v
                    }
                    let dzdx = (at(1, 0) - at(-1, 0)) / (2 * mpp)
                    let dzdy = (at(0, 1) - at(0, -1)) / (2 * mpp)
                    let slope = atan(2.0 * (dzdx * dzdx + dzdy * dzdy).squareRoot())
                    let aspect = atan2(dzdy, -dzdx)
                    let zen = 45.0 * .pi / 180, az = 315.0 * .pi / 180
                    var shade = cos(zen) * cos(slope) + sin(zen) * sin(slope) * cos(az - aspect)
                    shade = 0.55 + 0.6 * max(0, shade)
                    r = min(255, col.0 * shade); g = min(255, col.1 * shade); b = min(255, col.2 * shade); a = 165
                }
                let i = (y * n + x) * 4
                // premultiplied RGBA
                px[i] = UInt8(r * a / 255); px[i + 1] = UInt8(g * a / 255); px[i + 2] = UInt8(b * a / 255); px[i + 3] = UInt8(a)
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let img = ctx.makeImage() else { return nil }
        return UIImage(cgImage: img).pngData()
    }
}

/// Draws obstacles straight from the in-memory table.
final class ObstacleOverlay: NSObject, MKOverlay {
    let data: ObstacleData
    var settings: TerrainSettings
    var colorRelative: Bool
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    let boundingMapRect = MKMapRect.world
    init(data: ObstacleData, settings: TerrainSettings, colorRelative: Bool) {
        self.data = data; self.settings = settings; self.colorRelative = colorRelative
    }

    static func minAGL(zoom: Double) -> UInt16 {
        zoom < 8 ? 1000 : zoom < 9 ? 500 : zoom < 10 ? 300 : zoom < 11 ? 200 : 0
    }
}

final class ObstacleRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in ctx: CGContext) {
        guard let o = overlay as? ObstacleOverlay else { return }
        let zoom = log2(MKMapSize.world.width * Double(zoomScale) / 256)
        guard zoom >= 7 else { return }
        let pad = mapRect.width * 0.1
        let r = mapRect.insetBy(dx: -pad, dy: -pad)
        let nw = MKMapPoint(x: r.minX, y: r.minY).coordinate, se = MKMapPoint(x: r.maxX, y: r.maxY).coordinate
        let d = o.data
        let minAGL = ObstacleOverlay.minAGL(zoom: zoom)
        let size = 9 / Double(zoomScale)
        let refFt = o.settings.referenceFt
        ctx.setLineWidth(CGFloat(1.2 / Double(zoomScale)))
        ctx.setLineJoin(.round)
        for i32 in d.indices(minLat: se.latitude, maxLat: nw.latitude, minLon: nw.longitude, maxLon: se.longitude) {
            let i = Int(i32)
            guard d.agl[i] >= minAGL else { continue }
            let mp = MKMapPoint(CLLocationCoordinate2D(latitude: Double(d.lat[i]), longitude: Double(d.lon[i])))
            guard r.contains(mp) else { continue }
            let p = point(for: mp)
            let h = size * (d.agl[i] >= 1000 ? 1.5 : d.agl[i] >= 500 ? 1.25 : 1)
            let color: UIColor
            if o.colorRelative {
                let top = Double(d.amsl[i])
                color = top > refFt - 100 ? .systemRed : top > refFt - 1000 ? .systemYellow : UIColor(white: 0.2, alpha: 1)
            } else {
                color = d.agl[i] >= 1000 ? .systemRed : d.agl[i] >= 500 ? .systemOrange : UIColor(white: 0.15, alpha: 1)
            }
            // Chart-style obstacle symbol: inverted V with a dot
            let path = CGMutablePath()
            path.move(to: CGPoint(x: p.x - h * 0.45, y: p.y))
            path.addLine(to: CGPoint(x: p.x, y: p.y - h))
            path.addLine(to: CGPoint(x: p.x + h * 0.45, y: p.y))
            ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.8).cgColor)
            ctx.setLineWidth(CGFloat(3 / Double(zoomScale)))
            ctx.addPath(path); ctx.strokePath()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(CGFloat(1.4 / Double(zoomScale)))
            ctx.addPath(path); ctx.strokePath()
            let dot = h * 0.16
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: p.x - dot, y: p.y - dot * 0.3 - dot, width: dot * 2, height: dot * 2))
            if d.flags[i] & 1 != 0 {          // lighted: small spark
                ctx.setFillColor(UIColor.systemYellow.cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - dot * 0.8, y: p.y - h - dot * 1.6, width: dot * 1.6, height: dot * 1.6))
            }
        }
    }
}

// MARK: - About sections

struct TerrainObstacleSettingsSections: View {
    @ObservedObject private var obstacles = ObstacleStore.shared
    @ObservedObject private var terrain = TerrainStore.shared

    var body: some View {
        Section {
            if let m = obstacles.meta {
                row("DOF currency", m.currency)
                row("Obstacles", m.count.formatted())
                if let e = obstacles.expires {
                    HStack {
                        Text("Next FAA release").foregroundStyle(.secondary)
                        Spacer()
                        Text(e.formatted(date: .abbreviated, time: .omitted) + (obstacles.isExpired ? " · EXPIRED" : ""))
                            .foregroundStyle(obstacles.isExpired ? .red : .primary)
                    }.font(.subheadline)
                }
                row("On phone", ByteCountFormatter.string(fromByteCount: Int64(obstacles.fileBytes), countStyle: .file))
                if obstacles.isExpired {
                    Text("A newer obstacle file should be available — download again.").font(.caption).foregroundStyle(.red)
                }
            } else {
                row("Status", "Not downloaded")
            }
            if let s = obstacles.status { Text(s).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button(obstacles.downloading ? "Downloading…" : (obstacles.meta == nil ? "Download" : "Re-pull")) {
                    Task { await obstacles.download() }
                }
                .disabled(obstacles.downloading)
                Spacer()
                Button("Delete", role: .destructive) { obstacles.delete() }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Obstacles (FAA DOF)")
        } footer: {
            Text("FAA Digital Obstacle File for the whole US, published every 56 days. Shown on the Map tab under ☰ Show → Obstacles.")
        }

        Section {
            if let i = terrain.index {
                row("Region", "Northeast (NY, New England, PA/NJ)")
                row("Tiles on phone", "\(terrain.downloaded.count) of \(i.tiles.count)")
                row("Size", ByteCountFormatter.string(fromByteCount: Int64(terrain.bytesOnPhone), countStyle: .file))
                Text("\(i.source) · \(i.resolution)").font(.caption).foregroundStyle(.secondary)
            } else {
                row("Status", "Not downloaded")
            }
            if let p = terrain.progress { ProgressView(value: p) }
            if let s = terrain.status { Text(s).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button(terrain.progress != nil ? "Downloading…" : (terrain.downloaded.isEmpty ? "Download Northeast" : "Re-pull")) {
                    Task { await terrain.downloadRegion() }
                }
                .disabled(terrain.progress != nil)
                Spacer()
                Button("Delete", role: .destructive) { terrain.delete() }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Terrain (SRTM)")
        } footer: {
            Text("Elevation from the Shuttle Radar Topography Mission, about 90 m spacing using the highest 30 m sample in each cell. Terrain doesn't expire. Use Wi-Fi: the region is roughly 100 MB.")
        }
    }

    private func row(_ l: String, _ v: String) -> some View {
        HStack { Text(l).foregroundStyle(.secondary); Spacer(); Text(v) }.font(.subheadline)
    }
}

struct ObstacleDetailView: View {
    let o: ObstacleInfo
    var body: some View {
        List {
            Section {
                Text(o.type.capitalized).font(.title3.bold())
                row("Height above ground", "\(o.agl.formatted()) ft AGL")
                row("Top of obstacle", "\(o.amsl.formatted()) ft MSL")
                row("Lighted", o.lit ? "Yes" : "No")
                row("Marked", o.marked ? "Yes" : "No")
                row("Verified", o.verified ? "Yes" : "No (unverified)")
                row("Position", String(format: "%.5f, %.5f", o.lat, o.lon))
            } footer: { Text("FAA Digital Obstacle File.") }
        }
        .navigationTitle("Obstacle")
        .navigationBarTitleDisplayMode(.inline)
    }
    private func row(_ l: String, _ v: String) -> some View {
        HStack { Text(l).foregroundStyle(.secondary); Spacer(); Text(v) }.font(.subheadline)
    }
}
