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
    let tallBuckets: [Int: [Int32]]      // ≥ 500 ft AGL, for zoomed-out views

    init(raw: Data, types: [String]) {
        let n = raw.count / 14
        var la = [Float](repeating: 0, count: n), lo = la
        var ag = [UInt16](repeating: 0, count: n), am = ag
        var ty = [UInt8](repeating: 0, count: n), fl = ty
        var b: [Int: [Int32]] = [:]
        var tb: [Int: [Int32]] = [:]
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
                let k = Self.key(Double(la[i]), Double(lo[i]))
                b[k, default: []].append(Int32(i))
                if ag[i] >= 500 { tb[k, default: []].append(Int32(i)) }
            }
        }
        lat = la; lon = lo; agl = ag; amsl = am; type = ty; flags = fl
        self.types = types
        buckets = b
        tallBuckets = tb
    }

    static func key(_ lat: Double, _ lon: Double) -> Int { Int(floor(lat) + 90) * 1000 + Int(floor(lon) + 180) }

    func indices(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double, tallOnly: Bool = false) -> [Int32] {
        var out: [Int32] = []
        guard maxLat - minLat < 30, maxLon - minLon < 40 else { return out }
        let src = tallOnly ? tallBuckets : buckets
        for la in Int(floor(minLat))...Int(floor(maxLat)) {
            for lo in Int(floor(minLon))...Int(floor(maxLon)) {
                if let b = src[Self.key(Double(la), Double(lo))] { out += b }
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
        guard NetGate.allows(.obstacles) else { status = NetGate.message(.obstacles); return }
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

/// Elevation tiles (1°x1°) as a max-elevation pyramid: 1200² (3″), 600² (6″), 300² (12″), 150² (24″), 75² (48″).
/// Each coarser cell holds the HIGHEST elevation inside it, so peaks are never lost when zoomed out.
/// Coarse levels (12″–48″) stay in memory and are saved to disk; 3″/6″ are decoded on demand (small LRU).
final class TerrainCache: @unchecked Sendable {
    static let shared = TerrainCache()
    static let sizes = [1200, 600, 300, 150, 75]

    private let lock = NSLock()
    private var fine: [Int: [[Int16]]] = [:]      // key -> [level0, level1]
    private var fineOrder: [Int] = []
    private var coarse: [Int: [[Int16]]] = [:]    // key -> [level2, level3, level4]
    private var missing = Set<Int>()

    static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Terrain")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func name(lat: Int, lon: Int) -> String {
        "\(lat >= 0 ? "N" : "S")\(String(format: "%02d", abs(lat)))\(lon < 0 ? "W" : "E")\(String(format: "%03d", abs(lon)))"
    }
    static func key(lat: Int, lon: Int) -> Int { (lat + 90) * 1000 + (lon + 180) }

    func invalidate() {
        lock.lock(); fine = [:]; fineOrder = []; coarse = [:]; missing = []; lock.unlock()
        for f in (try? FileManager.default.contentsOfDirectory(atPath: Self.dir.path)) ?? [] where f.hasSuffix(".pyr") {
            try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(f))
        }
    }

    /// Pick the coarsest level giving at least ~1 cell per screen pixel at this map zoom.
    static func level(forZoom z: Int) -> Int {
        let cellsPerDegree = Double(1 << z) * 256 / 360
        for l in stride(from: sizes.count - 1, through: 0, by: -1) where Double(sizes[l]) >= cellsPerDegree { return l }
        return 0
    }

    static func maxPool(_ g: [Int16], _ n: Int) -> [Int16] {
        let m = n / 2
        var out = [Int16](repeating: 0, count: m * m)
        for r in 0..<m {
            let a = 2 * r * n, b = (2 * r + 1) * n
            for c in 0..<m {
                out[r * m + c] = max(max(g[a + 2 * c], g[a + 2 * c + 1]), max(g[b + 2 * c], g[b + 2 * c + 1]))
            }
        }
        return out
    }

    /// Grid for a 1° tile at a pyramid level, or nil when the tile isn't on the phone.
    func grid(lat: Int, lon: Int, level: Int) -> [Int16]? {
        let k = Self.key(lat: lat, lon: lon)
        lock.lock()
        if missing.contains(k) { lock.unlock(); return nil }
        if level >= 2, let c = coarse[k] { lock.unlock(); return c[level - 2] }
        if level < 2, let f = fine[k] { lock.unlock(); return f[level] }
        lock.unlock()

        let name = Self.name(lat: lat, lon: lon)
        if level >= 2, let c = loadPyramid(name) {
            lock.lock(); coarse[k] = c; lock.unlock()
            return c[level - 2]
        }
        guard let full = decodeFull(name) else {
            lock.lock(); missing.insert(k); lock.unlock()
            return nil
        }
        var levels = [full]
        var n = Self.sizes[0]
        for _ in 1..<Self.sizes.count { levels.append(Self.maxPool(levels.last!, n)); n /= 2 }
        let c = Array(levels[2...])
        savePyramid(name, c)
        lock.lock()
        coarse[k] = c
        fine[k] = [levels[0], levels[1]]
        fineOrder.removeAll { $0 == k }
        fineOrder.append(k)
        if fineOrder.count > 6 { fine[fineOrder.removeFirst()] = nil }
        lock.unlock()
        return levels[level]
    }

    private func decodeFull(_ name: String) -> [Int16]? {
        let size = Self.sizes[0]
        guard let blob = try? Data(contentsOf: Self.dir.appendingPathComponent("\(name).ter")),
              let raw = try? (blob as NSData).decompressed(using: .zlib) as Data,
              raw.count == size * size * 2 else { return nil }
        var g = [Int16](repeating: 0, count: size * size)
        raw.withUnsafeBytes { p in
            for r in 0..<size {
                var acc: Int16 = 0
                for c in 0..<size {
                    let v = p.loadUnaligned(fromByteOffset: (r * size + c) * 2, as: Int16.self)
                    acc = c == 0 ? v : acc &+ v
                    g[r * size + c] = acc
                }
            }
        }
        return g
    }

    private func loadPyramid(_ name: String) -> [[Int16]]? {
        guard let d = try? Data(contentsOf: Self.dir.appendingPathComponent("\(name).pyr")) else { return nil }
        let counts = Self.sizes[2...].map { $0 * $0 }
        guard d.count == counts.reduce(0, +) * 2 else { return nil }
        var out: [[Int16]] = []
        var off = 0
        d.withUnsafeBytes { p in
            for n in counts {
                out.append((0..<n).map { p.loadUnaligned(fromByteOffset: off + $0 * 2, as: Int16.self) })
                off += n * 2
            }
        }
        return out
    }

    private func savePyramid(_ name: String, _ levels: [[Int16]]) {
        var d = Data()
        for l in levels { l.withUnsafeBufferPointer { d.append(Data(buffer: $0)) } }
        try? d.write(to: Self.dir.appendingPathComponent("\(name).pyr"), options: .atomic)
    }

    /// Elevation (m) at a point using the finest level (used for spot lookups).
    func elevation(lat: Double, lon: Double) -> Int16? {
        let la = Int(floor(lat)), lo = Int(floor(lon))
        guard let g = grid(lat: la, lon: lo, level: 0) else { return nil }
        let n = Self.sizes[0]
        let r = min(n - 1, max(0, Int((Double(la + 1) - lat) * Double(n))))
        let c = min(n - 1, max(0, Int((lon - Double(lo)) * Double(n))))
        return g[r * n + c]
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
        guard NetGate.allows(.terrain) else { status = NetGate.message(.terrain); return }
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
        let level = TerrainCache.level(forZoom: p.z)
        let cells = TerrainCache.sizes[level]
        // Precompute latitude per row and longitude per column (with a 1-pixel border for hillshade)
        let lats = (-1...n).map { py -> Double in
            let ty = (Double(p.y) + (Double(py) + 0.5) / Double(n)) / scale
            return atan(sinh(.pi * (1 - 2 * ty))) * 180 / .pi
        }
        let x0 = Double(p.x), nd = Double(n)
        let lons: [Double] = (-1...n).map { (px: Int) -> Double in
            let frac: Double = (Double(px) + 0.5) / nd
            let t: Double = (x0 + frac) / scale
            return t * 360.0 - 180.0
        }
        var e = [Double](repeating: .nan, count: (n + 2) * (n + 2))
        var any = false
        var lastKey = Int.min
        var grid: [Int16]?
        for (yi, lat) in lats.enumerated() {
            let la = Int(floor(lat))
            let rowF = (Double(la + 1) - lat) * Double(cells)
            let r = min(cells - 1, max(0, Int(rowF)))
            for (xi, lon) in lons.enumerated() {
                let lo = Int(floor(lon))
                let k = TerrainCache.key(lat: la, lon: lo)
                if k != lastKey {
                    grid = TerrainCache.shared.grid(lat: la, lon: lo, level: level)
                    lastKey = k
                }
                guard let g = grid else { continue }
                let c = min(cells - 1, max(0, Int((lon - Double(lo)) * Double(cells))))
                e[yi * (n + 2) + xi] = Double(g[r * cells + c])
                any = true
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
        for i32 in d.indices(minLat: se.latitude, maxLat: nw.latitude, minLon: nw.longitude, maxLon: se.longitude, tallOnly: minAGL >= 500) {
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
