import SwiftUI
import MapKit
import PDFKit

// MARK: - Chart layers (official FAA tile services, USGS topo, Apple base maps)

enum ChartLayer: String, CaseIterable, Identifiable {
    case vfr, tac, ifrLow, ifrHigh, topo, satellite, street
    var id: String { rawValue }

    var title: String {
        switch self {
        case .vfr: return "VFR"
        case .tac: return "TAC"
        case .ifrLow: return "IFR Low"
        case .ifrHigh: return "IFR High"
        case .topo: return "Topo"
        case .satellite: return "Satellite"
        case .street: return "Street"
        }
    }

    var icon: String {
        switch self {
        case .vfr: return "airplane"
        case .tac: return "scope"
        case .ifrLow: return "cloud"
        case .ifrHigh: return "cloud.fill"
        case .topo: return "mountain.2"
        case .satellite: return "globe.americas.fill"
        case .street: return "map"
        }
    }

    private static let faa = "https://tiles.arcgis.com/tiles/ssFJjBXIUyZDrSYZ/arcgis/rest/services"

    /// (URL template, highest native zoom). nil = Apple base map only.
    var tiles: (template: String, maxZ: Int)? {
        switch self {
        case .vfr: return ("\(Self.faa)/VFR_Sectional/MapServer/tile/{z}/{y}/{x}", 12)
        case .tac: return ("\(Self.faa)/VFR_Terminal/MapServer/tile/{z}/{y}/{x}", 12)
        case .ifrLow: return ("\(Self.faa)/IFR_AreaLow/MapServer/tile/{z}/{y}/{x}", 12)
        case .ifrHigh: return ("\(Self.faa)/IFR_High/MapServer/tile/{z}/{y}/{x}", 9)
        case .topo: return ("https://basemap.nationalmap.gov/arcgis/rest/services/USGSTopo/MapServer/tile/{z}/{y}/{x}", 16)
        case .satellite, .street: return nil
        }
    }
}

/// Tile overlay that keeps showing charts past the service's last zoom level by enlarging parent tiles.
/// Reads downloaded tiles from ChartTileStore first; falls back to the nearest saved coarser tile.
final class ChartTileOverlay: MKTileOverlay {
    let template: String
    let nativeMaxZ: Int
    let key: String?

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 30 << 20, diskCapacity: 300 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()

    /// Saved tiles only while the network is constrained.
    static func request(_ url: URL) -> URLRequest {
        URLRequest(url: url, cachePolicy: NetGate.allows(.chartTiles) ? .returnCacheDataElseLoad : .returnCacheDataDontLoad,
                   timeoutInterval: 30)
    }

    init(template: String, maxZ: Int, key: String? = nil) {
        self.template = template
        self.nativeMaxZ = maxZ
        self.key = key
        super.init(urlTemplate: nil)
        minimumZ = 0
        maximumZ = 19
    }

    override func url(forTilePath path: MKTileOverlayPath) -> URL {
        URL(string: template
            .replacingOccurrences(of: "{z}", with: "\(path.z)")
            .replacingOccurrences(of: "{x}", with: "\(path.x)")
            .replacingOccurrences(of: "{y}", with: "\(path.y)"))!
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        // Tiles beyond the service's zoom come from the parent at nativeMaxZ.
        var target = path
        if path.z > nativeMaxZ {
            let s = 1 << (path.z - nativeMaxZ)
            target.z = nativeMaxZ; target.x = path.x / s; target.y = path.y / s
        }
        fetch(target) { [self] data in
            if let data {
                result(target.z == path.z ? data : Self.crop(data, from: target, to: path), nil)
                return
            }
            // Missing (not saved / offline): enlarge the nearest saved coarser tile.
            if let key {
                var a = target
                for _ in 0..<5 where a.z > 0 {
                    a.z -= 1; a.x /= 2; a.y /= 2
                    if let hit = ChartTileStore.read(key, z: a.z, x: a.x, y: a.y) {
                        if hit.expired { ChartDownloadStore.noteExpiredServed(key) }
                        result(Self.crop(hit.data, from: a, to: path), nil); return
                    }
                }
            }
            result(nil, nil)
        }
    }

    /// Saved tile for this cycle → network (saved as you browse) → expired saved tile.
    private func fetch(_ p: MKTileOverlayPath, _ done: @escaping (Data?) -> Void) {
        let hit = key.flatMap { ChartTileStore.read($0, z: p.z, x: p.x, y: p.y) }
        if let hit, !hit.expired { done(hit.data); return }
        let key = self.key
        Self.session.dataTask(with: Self.request(url(forTilePath: p))) { data, resp, _ in
            if (resp as? HTTPURLResponse)?.statusCode == 200, let data {
                if let key { ChartTileStore.save(key, z: p.z, x: p.x, y: p.y, data: data) }
                done(data)
            } else if let hit, let key {
                ChartDownloadStore.noteExpiredServed(key)
                done(hit.data)
            } else {
                done(nil)
            }
        }.resume()
    }

    /// Cut the part of an ancestor tile that covers `to` and scale it to 256 px.
    static func crop(_ data: Data, from a: MKTileOverlayPath, to p: MKTileOverlayPath) -> Data? {
        guard let image = UIImage(data: data)?.cgImage else { return nil }
        let scale = 1 << (p.z - a.z)
        let subX = p.x - a.x * scale, subY = p.y - a.y * scale
        let w = CGFloat(image.width) / CGFloat(scale)
        let h = CGFloat(image.height) / CGFloat(scale)
        guard let piece = image.cropping(to: CGRect(x: CGFloat(subX) * w, y: CGFloat(subY) * h, width: w, height: h)) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: format).pngData { ctx in
            ctx.cgContext.interpolationQuality = .medium
            UIImage(cgImage: piece).draw(in: CGRect(x: 0, y: 0, width: 256, height: 256))
        }
    }
}

final class RadarOverlay: MKTileOverlay {}

/// A georeferenced approach-chart plan view placed on the map.
final class PlateOverlay: NSObject, MKOverlay {
    let page: CGPDFPage
    let rect: CGRect                 // plan view in PDF page space
    let pagePts: [CGPoint]           // three corners (page space)
    let mapPts: [MKMapPoint]         // same corners on the map
    let boundingMapRect: MKMapRect
    let coordinate: CLLocationCoordinate2D
    let lock = NSLock()

    init?(document: PDFDocument) {
        guard let pdfPage = document.page(at: 0), let cg = pdfPage.pageRef,
              let vp = GeoPDF.viewports(for: pdfPage).first else { return nil }
        page = cg
        rect = vp.controlRect
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
        let mps = corners.map { MKMapPoint(vp.coordinate(for: $0)) }
        pagePts = Array(corners.prefix(3))
        mapPts = Array(mps.prefix(3))
        let xs = mps.map(\.x), ys = mps.map(\.y)
        boundingMapRect = MKMapRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        coordinate = vp.coordinate(for: CGPoint(x: rect.midX, y: rect.midY))
    }
}

final class PlateRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in ctx: CGContext) {
        guard let o = overlay as? PlateOverlay else { return }
        let q = o.mapPts.map { point(for: $0) }
        guard let t = Self.affine(from: o.pagePts, to: q) else { return }
        ctx.saveGState()
        ctx.concatenate(t)
        ctx.clip(to: o.rect)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fill(o.rect)
        o.lock.lock()
        ctx.drawPDFPage(o.page)
        o.lock.unlock()
        ctx.restoreGState()
    }

    /// Affine transform mapping three points p[i] → q[i].
    static func affine(from p: [CGPoint], to q: [CGPoint]) -> CGAffineTransform? {
        func det3(_ m: [[Double]]) -> Double {
            m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1])
                - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
                + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
        }
        let m = p.map { [Double($0.x), Double($0.y), 1.0] }
        let d = det3(m)
        guard abs(d) > 1e-9 else { return nil }
        func solve(_ v: [Double]) -> [Double] {
            (0..<3).map { col in
                var mc = m
                for r in 0..<3 { mc[r][col] = v[r] }
                return det3(mc) / d
            }
        }
        let xs = solve(q.map { Double($0.x) })   // x' = a*x + c*y + tx
        let ys = solve(q.map { Double($0.y) })   // y' = b*x + d*y + ty
        return CGAffineTransform(a: xs[0], b: ys[0], c: xs[1], d: ys[1], tx: xs[2], ty: ys[2])
    }
}

final class OwnshipAnnotation: MKPointAnnotation {}

final class TrafficAnnotation: MKPointAnnotation {
    var target: GDL39.Target
    init(_ t: GDL39.Target) {
        target = t
        super.init()
        coordinate = CLLocationCoordinate2D(latitude: t.lat, longitude: t.lon)
    }
}

/// ADS-B/TIS-B target: arrow along track with relative altitude and callsign.
final class TrafficView: MKAnnotationView {
    private let arrow = UIImageView()
    private let label = UILabel()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 28, height: 28)
        arrow.frame = bounds
        addSubview(arrow)
        label.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        label.textAlignment = .center
        label.numberOfLines = 2
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowRadius = 1.5
        label.layer.shadowOpacity = 0.9
        label.layer.shadowOffset = .zero
        label.frame = CGRect(x: -26, y: 27, width: 80, height: 26)
        addSubview(label)
        canShowCallout = false
        displayPriority = .required
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ t: GDL39.Target, cameraHeading: Double) {
        let onGround = !t.airborne
        let color = TrafficIcon.color(altitude: Double(t.pressureAlt), onGround: onGround, groundSpeed: Double(t.groundSpeed))
        let hundreds = Int((t.relativeAlt / 100).rounded())
        let trend = t.verticalSpeed > 500 ? "↑" : (t.verticalSpeed < -500 ? "↓" : "")
        let text = onGround ? "GND" : String(format: "%@%02d%@", hundreds >= 0 ? "+" : "-", abs(hundreds), trend)
        configure(kind: t.emitterCategory == 7 ? .helicopter : .airplane, color: color,
                  alert: t.alert > 0, track: Double(t.track), cameraHeading: cameraHeading,
                  text: text + (t.callsign.isEmpty ? "" : "\n\(t.callsign)"))
    }

    func configure(_ a: NetAircraft, cameraHeading: Double) {
        let color = TrafficIcon.color(altitude: a.altBaro.map(Double.init), onGround: a.onGround, groundSpeed: a.gs)
        let trend = (a.verticalRate ?? 0) > 500 ? "↑" : ((a.verticalRate ?? 0) < -500 ? "↓" : "")
        let alt = a.onGround ? "GND" : a.altBaro.map { String(format: "%03d", max($0, 0) / 100) } ?? "---"
        let name = a.callsign.isEmpty ? a.registration : a.callsign
        configure(kind: TrafficIcon.kind(category: a.category, type: a.type, desc: a.desc), color: color, alert: false,
                  track: a.track ?? 0, cameraHeading: cameraHeading, text: alt + trend + (name.isEmpty ? "" : "\n\(name)"))
    }

    func configure(kind: TrafficIcon.Kind, color: UIColor, alert: Bool, track: Double, cameraHeading: Double, text: String) {
        arrow.image = TrafficIcon.image(kind, color: color, size: 28)
        arrow.transform = CGAffineTransform(rotationAngle: CGFloat((track - cameraHeading) * .pi / 180))
        arrow.layer.shadowColor = UIColor.systemYellow.cgColor
        arrow.layer.shadowRadius = alert ? 5 : 0
        arrow.layer.shadowOpacity = alert ? 1 : 0
        arrow.layer.shadowOffset = .zero
        label.textColor = color
        label.text = text
    }

}

final class AirportAnnotation: MKPointAnnotation {
    let entry: NASRIndexEntry
    let role: String
    init(entry: NASRIndexEntry, role: String) {
        self.entry = entry
        self.role = role
        super.init()
        coordinate = CLLocationCoordinate2D(latitude: entry.lat ?? 0, longitude: entry.lon ?? 0)
        title = entry.icao.isEmpty ? entry.id : entry.icao
        subtitle = entry.name.capitalized
    }
}

// MARK: - MKMapView wrapper

struct AviationMapView: UIViewRepresentable {
    var layer: ChartLayer
    var radar: Bool
    var showUser: Bool
    var focus: NASRIndexEntry?
    var route: [NASRIndexEntry]
    var focusToken: Int
    var userToken: Int
    var heading: Double?
    var plate: MapPlate?
    var plateOpacity: Double
    var tfrs: [TFR]
    var wxVersion: Int
    var ownship: CLLocationCoordinate2D?
    var traffic: [GDL39.Target]
    var netTraffic: [NetAircraft] = []
    var onNet: (NetAircraft) -> Void = { _ in }
    var terrain: TerrainSettings? = nil
    var obstacles: ObstacleData? = nil
    var obstacleSettings: TerrainSettings = TerrainSettings(relative: false, referenceFt: 3500)
    var onObstacle: (ObstacleInfo) -> Void = { _ in }
    var onSelect: (NASRIndexEntry) -> Void
    var onTFR: (TFR) -> Void
    var onWx: (WxItem) -> Void
    var onRegion: (MKCoordinateRegion) -> Void
    var aeroVersion: Int = 0
    var onAero: (AeroTarget) -> Void = { _ in }
    var onAirspace: ([AirspaceItem]) -> Void = { _ in }
    var glideRing: [CLLocationCoordinate2D]? = nil
    var glideVersion: Int = 0
    /// Rotate the map so the direction of travel is up (false = north up).
    var trackUp: Bool = false
    /// Keep the ownship centered. Turned off (via onUserPan) when the user drags the map.
    var follow: Bool = false
    var onUserPan: () -> Void = {}
    /// GFA gridded weather image (GFAWeather.swift); redrawn when gfaVersion changes.
    var gfaImage: UIImage? = nil
    var gfaAlpha: Double = 0.65
    var gfaVersion: Int = 0
    /// LAMP station layer (LAMPWeather.swift); rebuilt when lampVersion changes. Tapping a dot calls onLAMP.
    var lampVersion: Int = 0
    var onLAMP: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect, onTFR: onTFR, onWx: onWx, onRegion: onRegion) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsCompass = true
        map.showsScale = true
        map.pointOfInterestFilter = .excludingAll
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.delegate = context.coordinator
        map.addGestureRecognizer(tap)
        let press = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPressed(_:)))
        press.minimumPressDuration = 0.35
        press.allowableMovement = 12
        press.delegate = context.coordinator
        map.addGestureRecognizer(press)
        map.setRegion(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 42.9, longitude: -73.9),
                                         span: MKCoordinateSpan(latitudeDelta: 2.5, longitudeDelta: 2.5)),
                      animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        c.onSelect = onSelect
        c.onTFR = onTFR
        c.onAero = onAero
        c.onAirspace = onAirspace
        c.onWx = onWx
        c.onRegion = onRegion

        if c.wxVersion != wxVersion {
            c.wxVersion = wxVersion
            let wx = WxStore.shared
            map.removeAnnotations(map.annotations.filter { $0 is WxAnnotation })
            map.removeOverlays(map.overlays.filter { $0 is WxPolygon || $0 is WxPolyline })
            for (_, shapes) in wx.shapes {
                for (coords, isPolygon, item) in shapes {
                    if isPolygon {
                        let poly = WxPolygon(coordinates: coords, count: coords.count)
                        poly.item = item
                        map.addOverlay(poly, level: .aboveLabels)
                    } else {
                        let line = WxPolyline(coordinates: coords, count: coords.count)
                        line.item = item
                        map.addOverlay(line, level: .aboveLabels)
                    }
                }
            }
            // Keep TFRs drawn above weather areas
            let tfrOverlays = map.overlays.filter { $0 is TFRPolygon }
            map.removeOverlays(tfrOverlays)
            map.addOverlays(tfrOverlays, level: .aboveLabels)
            var anns: [WxAnnotation] = []
            for (_, pts) in wx.points {
                for (coord, item) in pts {
                    let a = WxAnnotation()
                    a.coordinate = coord
                    a.item = item
                    a.title = item.title
                    a.subtitle = item.subtitle
                    anns.append(a)
                }
            }
            map.addAnnotations(anns)
        }

        let tfrKey = tfrs.map { "\($0.id)@\($0.modified)" }
        if c.tfrKey != tfrKey {
            c.tfrKey = tfrKey
            map.removeOverlays(map.overlays.filter { $0 is TFRPolygon })
            for t in tfrs {
                for ring in t.polygons {
                    let poly = TFRPolygon(coordinates: ring, count: ring.count)
                    poly.tfr = t
                    map.addOverlay(poly, level: .aboveLabels)
                }
            }
        }

        if c.layer != layer {
            c.layer = layer
            map.removeOverlays(map.overlays.filter { $0 is ChartTileOverlay })
            map.preferredConfiguration = layer == .satellite ? MKHybridMapConfiguration() : MKStandardMapConfiguration()
            if let t = layer.tiles {
                let overlay = ChartTileOverlay(template: t.template, maxZ: t.maxZ, key: layer.rawValue)
                map.insertOverlay(overlay, at: 0, level: .aboveLabels)
            }
        }

        if c.radar != radar {
            c.radar = radar
            map.removeOverlays(map.overlays.filter { $0 is RadarOverlay })
            if radar {
                let r = RadarOverlay(urlTemplate: "https://mesonet.agron.iastate.edu/cache/tile.py/1.0.0/nexrad-n0q-900913/{z}/{x}/{y}.png")
                r.maximumZ = 12
                map.addOverlay(r, level: .aboveLabels)
            }
        }

        if c.gfaVersion != gfaVersion {
            c.gfaVersion = gfaVersion
            map.removeOverlays(map.overlays.filter { $0 is GFAOverlay })
            if let img = gfaImage {
                let o = GFAOverlay(image: img, alpha: CGFloat(gfaAlpha))
                // Just above the chart tiles, below TFRs, weather areas and the route.
                if let chart = map.overlays.first(where: { $0 is ChartTileOverlay }) {
                    map.insertOverlay(o, above: chart)
                } else {
                    map.insertOverlay(o, at: 0, level: .aboveLabels)
                }
            }
        }

        c.onLAMP = onLAMP
        if c.lampVersion != lampVersion {
            c.lampVersion = lampVersion
            map.removeOverlays(map.overlays.filter { $0 is LAMPOverlay })
            let lamp = LAMPStore.shared
            if let p = lamp.product, !lamp.stations.isEmpty {
                map.addOverlay(LAMPOverlay(stations: lamp.stations, product: p, hour: lamp.hourIndex, shade: lamp.shade), level: .aboveLabels)
            }
        }

        // Own position: our own annotation so it can follow the iPhone GPS or the GDL 39.
        if map.showsUserLocation { map.showsUserLocation = false }
        if showUser, let own = ownship {
            if let a = c.ownAnn {
                UIView.animate(withDuration: 0.4) { a.coordinate = own }
            } else {
                let a = OwnshipAnnotation()
                a.coordinate = own
                c.ownAnn = a
                map.addAnnotation(a)
            }
        } else if let a = c.ownAnn {
            map.removeAnnotation(a)
            c.ownAnn = nil
        }
        c.heading = heading
        c.applyHeading(map)

        // ADS-B / TIS-B traffic
        var existing: [UInt32: TrafficAnnotation] = [:]
        for case let a as TrafficAnnotation in map.annotations { existing[a.target.id] = a }
        var keep = Set<UInt32>()
        for t in traffic {
            keep.insert(t.id)
            if let a = existing[t.id] {
                a.target = t
                UIView.animate(withDuration: 0.5) { a.coordinate = CLLocationCoordinate2D(latitude: t.lat, longitude: t.lon) }
                (map.view(for: a) as? TrafficView)?.configure(t, cameraHeading: map.camera.heading)
            } else {
                map.addAnnotation(TrafficAnnotation(t))
            }
        }
        let stale = existing.filter { !keep.contains($0.key) }.map(\.value)
        if !stale.isEmpty { map.removeAnnotations(stale) }

        // Terrain
        c.onObstacle = onObstacle
        let terrainOverlay = map.overlays.first { $0 is TerrainOverlay } as? TerrainOverlay
        if let t = terrain {
            if let ov = terrainOverlay {
                if ov.settings != t {
                    ov.settings = t
                    (map.renderer(for: ov) as? MKTileOverlayRenderer)?.reloadData()
                }
            } else {
                let ov = TerrainOverlay(settings: t)
                // above the chart tiles, below weather/TFR shapes
                let chartIndex = map.overlays.firstIndex { $0 is ChartTileOverlay }
                if let ci = chartIndex { map.insertOverlay(ov, at: ci + 1, level: .aboveLabels) }
                else { map.insertOverlay(ov, at: 0, level: .aboveLabels) }
            }
        } else if let ov = terrainOverlay {
            map.removeOverlay(ov)
        }
        // Obstacles
        let obstacleOverlay = map.overlays.first { $0 is ObstacleOverlay } as? ObstacleOverlay
        if let d = obstacles {
            if let ov = obstacleOverlay, ov.data === d {
                if ov.settings != obstacleSettings || ov.colorRelative != obstacleSettings.relative {
                    ov.settings = obstacleSettings
                    ov.colorRelative = obstacleSettings.relative
                    map.renderer(for: ov)?.setNeedsDisplay()
                }
            } else {
                if let ov = obstacleOverlay { map.removeOverlay(ov) }
                map.addOverlay(ObstacleOverlay(data: d, settings: obstacleSettings, colorRelative: obstacleSettings.relative), level: .aboveLabels)
            }
        } else if let ov = obstacleOverlay {
            map.removeOverlay(ov)
        }

        // Internet traffic (adsb.fi)
        c.onNet = onNet
        var netExisting: [String: NetTrafficAnnotation] = [:]
        for case let a as NetTrafficAnnotation in map.annotations { netExisting[a.aircraft.id] = a }
        var netKeep = Set<String>()
        for t in netTraffic {
            netKeep.insert(t.id)
            if let a = netExisting[t.id] {
                a.aircraft = t
                UIView.animate(withDuration: 0.8) { a.coordinate = CLLocationCoordinate2D(latitude: t.lat, longitude: t.lon) }
                (map.view(for: a) as? TrafficView)?.configure(t, cameraHeading: map.camera.heading)
            } else {
                map.addAnnotation(NetTrafficAnnotation(t))
            }
        }
        let netStale = netExisting.filter { !netKeep.contains($0.key) }.map(\.value)
        if !netStale.isEmpty { map.removeAnnotations(netStale) }

        if c.plateID != plate?.id {
            c.plateID = plate?.id
            map.removeOverlays(map.overlays.filter { $0 is PlateOverlay })
            c.plateRenderer = nil
            if let plate, let doc = PDFDocument(data: plate.data), let overlay = PlateOverlay(document: doc) {
                map.addOverlay(overlay, level: .aboveLabels)
                map.setVisibleMapRect(overlay.boundingMapRect,
                                      edgePadding: UIEdgeInsets(top: 60, left: 30, bottom: 60, right: 190), animated: true)
            }
        }
        if let r = c.plateRenderer, abs(Double(r.alpha) - plateOpacity) > 0.01 {
            r.alpha = CGFloat(plateOpacity)
            r.setNeedsDisplay()
        }

        // Airports and route
        // Route color follows the base map: off-white on imagery, magenta on charts. A change redraws the route.
        RouteLine.layer = layer
        if c.routeStyle != RouteLine.styleKey { c.routeStyle = RouteLine.styleKey; c.annotationIDs = [] }
        // Glide ring
        if c.glideVersion != glideVersion {
            c.glideVersion = glideVersion
            map.removeOverlays(map.overlays.filter { $0 is GlidePolygon })
            if let ring = glideRing, ring.count > 2 {
                map.addOverlay(GlidePolygon(coordinates: ring, count: ring.count), level: .aboveLabels)
            }
        }
        let ids = ([focus].compactMap { $0 } + route).map { "\($0.site)|\($0.id)|\($0.lat ?? 0)|\($0.lon ?? 0)" }
        var aeroChanged = c.aeroVersion != aeroVersion || c.aeroLayer != layer
        if c.annotationIDs != ids {
            c.annotationIDs = ids
            map.removeAnnotations(map.annotations.filter { $0 is AirportAnnotation || $0 is RouteVertexAnnotation || $0 is FocusAnnotation })
            // Remove every earlier route line (by identity, plus any stray geodesic lines from older builds).
            map.removeOverlays(map.overlays.filter { RouteLine.isRoute($0) || $0 is MKGeodesicPolyline })
            RouteLine.current = nil
            c.routeLine = nil
            for (i, e) in route.enumerated() where e.lat != nil {
                map.addAnnotation(RouteVertexAnnotation(entry: e, index: i))
            }
            if let f = focus, f.lat != nil, !route.contains(where: { $0.id == f.id }) {
                map.addAnnotation(FocusAnnotation(entry: f))
            }
            let coords = route.compactMap(\.coordinate)
            if coords.count >= 2 {
                let line = MKGeodesicPolyline(coordinates: coords, count: coords.count)
                RouteLine.current = line
                c.routeLine = line            // keeps it alive while drawn
                map.addOverlay(line, level: .aboveLabels)
            }
            aeroChanged = true
        }
        if aeroChanged {
            c.aeroVersion = aeroVersion
            c.aeroLayer = layer
            c.aero.update(map, layer: layer, routeIDs: Set(route.map(\.id) + [focus?.id].compactMap { $0 }))
        }

        var showingTarget = false
        if c.focusToken != focusToken {
            c.focusToken = focusToken
            // An explicit "show route / airport on map" (token > 0) wins over following the airplane.
            if focusToken > 0 && follow {
                showingTarget = true
                let cb = onUserPan
                DispatchQueue.main.async { cb() }
            }
            if let line = map.overlays.first(where: { RouteLine.isRoute($0) }) {
                map.setVisibleMapRect(line.boundingMapRect, edgePadding: UIEdgeInsets(top: 80, left: 50, bottom: 80, right: 200), animated: true)
            } else if let f = focus, let la = f.lat, let lo = f.lon {
                map.setRegion(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: la, longitude: lo),
                                                 span: MKCoordinateSpan(latitudeDelta: 0.35, longitudeDelta: 0.35)), animated: true)
            }
        }

        if c.userToken != userToken {
            c.userToken = userToken
            if let loc = map.userLocation.location?.coordinate ?? LocationTracker.shared.location?.coordinate {
                map.setRegion(MKCoordinateRegion(center: loc, span: MKCoordinateSpan(latitudeDelta: 0.35, longitudeDelta: 0.35)), animated: true)
            }
        }

        // Orientation and follow. Rotation is set by the North-up / Track-up button, not by two-finger twist.
        c.onUserPan = onUserPan
        if map.isRotateEnabled { map.isRotateEnabled = false }
        c.steerCamera(map, heading: trackUp ? (heading ?? map.camera.heading) : 0,
                      center: follow && !showingTarget ? ownship : nil)
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var onSelect: (NASRIndexEntry) -> Void
        var onTFR: (TFR) -> Void
        var onWx: (WxItem) -> Void
        var onRegion: (MKCoordinateRegion) -> Void
        var wxVersion = -1
        var tfrKey: [String] = []
        var layer: ChartLayer?
        var radar = false
        var annotationIDs: [String] = []
        var focusToken = -1
        var userToken = 0
        var heading: Double?
        var plateID: UUID?
        weak var plateRenderer: PlateRenderer?
        var plateOpacity: Double = 0.85
        private let planeImage = PlaneIcon.image(size: 38)

        var ownAnn: OwnshipAnnotation?
        var routeLine: MKPolyline?
        var glideVersion = -1
        var routeStyle = ""
        let aero = AeroLayerManager()
        var aeroVersion = -1
        var aeroLayer: ChartLayer?
        var onAero: (AeroTarget) -> Void = { _ in }
        var onAirspace: ([AirspaceItem]) -> Void = { _ in }
        private enum Drag { case insert(after: Int), move(index: Int) }
        private var drag: Drag?
        private var band: RubberBandLine?
        var onNet: (NetAircraft) -> Void = { _ in }
        var onObstacle: (ObstacleInfo) -> Void = { _ in }
        var onUserPan: () -> Void = {}
        var gfaVersion = -1
        var lampVersion = -1
        var onLAMP: (String) -> Void = { _ in }
        // Camera steering (follow / track-up) must never fight the user or flood the map with work:
        // - no steering while a finger is on the map, and for a moment after it lifts;
        // - at most 4 camera moves a second, and only for visible changes (> 1.5° or > 4 pt);
        // - the expensive region work (aero layer, chart prefetch, weather) runs at most every
        //   1.5 s for steering moves; user moves still get it right away.
        private var lastUserTouch = Date.distantPast
        private var lastSteer = Date.distantPast
        private var steering = false
        private var lastRegionWork = Date.distantPast
        private var pendingRegionWork: DispatchWorkItem?

        /// Point the camera at `heading` and, when following, center it on `center`.
        func steerCamera(_ map: MKMapView, heading: Double, center: CLLocationCoordinate2D?) {
            guard map.bounds.width > 0 else { return }
            if !userGestures(map).isEmpty { lastUserTouch = Date(); return }
            let now = Date()
            guard now.timeIntervalSince(lastUserTouch) > 1.0, now.timeIntervalSince(lastSteer) > 0.25 else { return }
            let cam = map.camera
            let turn = HeadingFilter.diff(cam.heading, heading)
            var offset: CGFloat = 0
            if let c = center {
                let p = map.convert(c, toPointTo: map)
                offset = hypot(p.x - map.bounds.midX, p.y - map.bounds.midY)
            }
            guard turn > 1.5 || offset > 4 else { return }
            let next = cam.copy() as! MKMapCamera
            next.heading = heading
            if let c = center { next.centerCoordinate = c }
            lastSteer = now
            steering = true
            // Small steady updates snap; big changes (switching modes, Follow back on) animate.
            map.setCamera(next, animated: turn > 20 || offset > 60)
        }

        private func userGestures(_ map: MKMapView) -> [UIGestureRecognizer] {
            ((map.gestureRecognizers ?? []) + (map.subviews.first?.gestureRecognizers ?? []))
                .filter { !($0 is UITapGestureRecognizer) && !($0 is UILongPressGestureRecognizer) }
                .filter { $0.state == .began || $0.state == .changed }
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            let active = userGestures(mapView)
            guard !active.isEmpty else { return }
            lastUserTouch = Date()
            steering = false
            // A one-finger drag means "let me look around": stop following. Pinch-zoom keeps following.
            if active.contains(where: { $0 is UIPanGestureRecognizer && $0.numberOfTouches == 1 }) {
                let cb = onUserPan
                DispatchQueue.main.async { cb() }
            }
        }

        private func regionWork(_ mapView: MKMapView) {
            lastRegionWork = Date()
            pendingRegionWork = nil
            onRegion(mapView.region)
            ChartAutoFill.shared.viewed(mapView, layer: layer)
            aero.update(mapView, layer: layer, routeIDs: Set(AppState.shared.route.map(\.id) + [AppState.shared.focus?.id].compactMap { $0 }))
        }

        func applyHeading(_ map: MKMapView) {
            for case let a as TrafficAnnotation in map.annotations {
                (map.view(for: a) as? TrafficView)?.configure(a.target, cameraHeading: map.camera.heading)
            }
            for case let a as NetTrafficAnnotation in map.annotations {
                (map.view(for: a) as? TrafficView)?.configure(a.aircraft, cameraHeading: map.camera.heading)
            }
            guard let own = ownAnn, let v = map.view(for: own) else { return }
            let deg = (heading ?? map.camera.heading) - map.camera.heading
            v.transform = CGAffineTransform(rotationAngle: CGFloat(deg * .pi / 180))
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            applyHeading(mapView)
            let programmatic = steering
            steering = false
            if !programmatic {
                // The user moved the map (or a one-off jump like "show route"): update right away.
                pendingRegionWork?.cancel()
                regionWork(mapView)
                return
            }
            // Follow / track-up nudges: throttle the heavy work.
            let wait = 1.5 - Date().timeIntervalSince(lastRegionWork)
            if wait <= 0 {
                pendingRegionWork?.cancel()
                regionWork(mapView)
            } else if pendingRegionWork == nil {
                let work = DispatchWorkItem { [weak self, weak mapView] in
                    guard let self, let mapView else { return }
                    self.regionWork(mapView)
                }
                pendingRegionWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
            }
        }

        init(onSelect: @escaping (NASRIndexEntry) -> Void, onTFR: @escaping (TFR) -> Void,
             onWx: @escaping (WxItem) -> Void, onRegion: @escaping (MKCoordinateRegion) -> Void) {
            self.onSelect = onSelect
            self.onTFR = onTFR
            self.onWx = onWx
            self.onRegion = onRegion
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let a = view.annotation as? AeroPointAnnotation {
                mapView.deselectAnnotation(a, animated: false)
                onAero(.from(a, point: mapView.convert(a.coordinate, toPointTo: mapView)))
                return
            }
            if let l = view.annotation as? AirspaceLabelAnnotation {
                mapView.deselectAnnotation(l, animated: false)
                onAirspace([.cls(l.space)])
                return
            }
            if let l = view.annotation as? SpecialLabelAnnotation {
                mapView.deselectAnnotation(l, animated: false)
                onAirspace(l.spaces.map { .sua($0) })
                return
            }
            if let f = view.annotation as? FocusAnnotation {
                mapView.deselectAnnotation(f, animated: false)
                let p = mapView.convert(f.coordinate, toPointTo: mapView)
                onAero(AeroTarget(entry: f.entry, navaid: nil, fix: nil, point: p, routeIndex: nil))
                return
            }
            if let v = view.annotation as? RouteVertexAnnotation {
                mapView.deselectAnnotation(v, animated: false)
                onAero(.vertex(v, point: mapView.convert(v.coordinate, toPointTo: mapView)))
                return
            }
            if let n = view.annotation as? NetTrafficAnnotation {
                mapView.deselectAnnotation(n, animated: false)
                onNet(n.aircraft)
                return
            }
            if let a = view.annotation as? WxAnnotation {
                mapView.deselectAnnotation(a, animated: false)
                onWx(a.item)
            }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            !(g is UILongPressGestureRecognizer)
        }

        // MARK: Route rubber-banding and long-press point menu

        private func screenPoints(_ map: MKMapView, _ route: [NASRIndexEntry]) -> [CGPoint?] {
            route.map { $0.coordinate.map { map.convert($0, toPointTo: map) } }
        }

        private static func segmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let dx = b.x - a.x, dy = b.y - a.y
            let len2 = dx * dx + dy * dy
            guard len2 > 0 else { return hypot(p.x - a.x, p.y - a.y) }
            let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
            return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
        }

        @objc func longPressed(_ g: UILongPressGestureRecognizer) {
            guard let map = g.view as? MKMapView else { return }
            let pt = g.location(in: map)
            let route = AppState.shared.route
            switch g.state {
            case .began:
                let sp = screenPoints(map, route)
                if let i = sp.indices.filter({ sp[$0] != nil }).min(by: { hypot(sp[$0]!.x - pt.x, sp[$0]!.y - pt.y) < hypot(sp[$1]!.x - pt.x, sp[$1]!.y - pt.y) }),
                   hypot(sp[i]!.x - pt.x, sp[i]!.y - pt.y) < 26, route[i].site != "GPS" {
                    drag = .move(index: i)
                } else if route.count >= 2,
                          let i = (0..<(route.count - 1)).filter({ sp[$0] != nil && sp[$0 + 1] != nil })
                            .min(by: { Self.segmentDistance(pt, sp[$0]!, sp[$0 + 1]!) < Self.segmentDistance(pt, sp[$1]!, sp[$1 + 1]!) }),
                          Self.segmentDistance(pt, sp[i]!, sp[i + 1]!) < 20 {
                    drag = .insert(after: i)
                } else {
                    // Long-press on open map: menu for that spot.
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onAero(.bare(map.convert(pt, toCoordinateFrom: map), point: pt))
                    return
                }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                map.isScrollEnabled = false
                updateBand(map, pt)
            case .changed:
                if drag != nil { updateBand(map, pt) }
            case .ended:
                if drag != nil { finishDrag(map, pt) }
                endDrag(map)
            default:
                endDrag(map)
            }
        }

        private func updateBand(_ map: MKMapView, _ pt: CGPoint) {
            guard let drag else { return }
            let route = AppState.shared.route
            let finger = map.convert(snapTarget(map, pt)?.coordinate ?? map.convert(pt, toCoordinateFrom: map), toPointTo: map)
            let fc = map.convert(finger, toCoordinateFrom: map)
            var cs: [CLLocationCoordinate2D] = []
            switch drag {
            case .insert(let i):
                if let a = route[safe: i]?.coordinate { cs.append(a) }
                cs.append(fc)
                if let b = route[safe: i + 1]?.coordinate { cs.append(b) }
            case .move(let i):
                if let a = route[safe: i - 1]?.coordinate { cs.append(a) }
                cs.append(fc)
                if let b = route[safe: i + 1]?.coordinate { cs.append(b) }
            }
            if let band { map.removeOverlay(band) }
            guard cs.count >= 2 else { band = nil; return }
            let b = RubberBandLine(coordinates: cs, count: cs.count)
            band = b
            map.addOverlay(b, level: .aboveLabels)
        }

        /// Nearest symbol within ~30 pt of the finger.
        private func snapTarget(_ map: MKMapView, _ pt: CGPoint) -> AeroPointAnnotation? {
            var best: (AeroPointAnnotation, CGFloat)?
            for case let a as AeroPointAnnotation in map.annotations {
                let p = map.convert(a.coordinate, toPointTo: map)
                let d = hypot(p.x - pt.x, p.y - pt.y)
                if d < 30, d < (best?.1 ?? .infinity) { best = (a, d) }
            }
            return best?.0
        }

        private func finishDrag(_ map: MKMapView, _ pt: CGPoint) {
            guard let drag else { return }
            let entry: NASRIndexEntry
            if let a = snapTarget(map, pt) {
                entry = a.entry
            } else {
                entry = .user(UserWaypointStore.shared.add(map.convert(pt, toCoordinateFrom: map)))
            }
            var route = AppState.shared.route
            switch drag {
            case .insert(let i): if i + 1 <= route.count { route.insert(entry, at: i + 1) }
            case .move(let i): if i < route.count { route[i] = entry }
            }
            AppState.shared.route = route
            UISelectionFeedbackGenerator().selectionChanged()
        }

        private func endDrag(_ map: MKMapView) {
            if let band { map.removeOverlay(band) }
            band = nil
            drag = nil
            map.isScrollEnabled = true
        }

        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let map = g.view as? MKMapView else { return }
            let pt = g.location(in: map)
            // Let airport pins handle their own taps.
            if let hit = map.hitTest(pt, with: nil), hit is MKAnnotationView || hit.superview is MKAnnotationView { return }
            let mp = MKMapPoint(map.convert(pt, toCoordinateFrom: map))
            if let ov = map.overlays.first(where: { $0 is ObstacleOverlay }) as? ObstacleOverlay {
                let zoom = log2(MKMapSize.world.width / map.visibleMapRect.width * Double(map.bounds.width) / 256)
                let minAGL = ObstacleOverlay.minAGL(zoom: zoom)
                let c = map.convert(pt, toCoordinateFrom: map)
                let d = ov.data
                var best: (Int, CGFloat)?
                for i32 in d.indices(minLat: c.latitude - 0.2, maxLat: c.latitude + 0.2, minLon: c.longitude - 0.2, maxLon: c.longitude + 0.2) {
                    let i = Int(i32)
                    guard d.agl[i] >= minAGL, zoom >= 7 else { continue }
                    let sp = map.convert(CLLocationCoordinate2D(latitude: Double(d.lat[i]), longitude: Double(d.lon[i])), toPointTo: map)
                    let dist = hypot(sp.x - pt.x, sp.y - pt.y + 6)
                    if dist < 22, dist < (best?.1 ?? .infinity) { best = (i, dist) }
                }
                if let (i, _) = best {
                    onObstacle(ObstacleInfo(id: i, type: d.typeName(i), agl: Int(d.agl[i]), amsl: Int(d.amsl[i]),
                                            lit: d.flags[i] & 1 != 0, verified: d.flags[i] & 2 != 0, marked: d.flags[i] & 4 != 0,
                                            lat: Double(d.lat[i]), lon: Double(d.lon[i])))
                    return
                }
            }
            // LAMP airport dots: tap one for its full forecast.
            if let lo = map.overlays.first(where: { $0 is LAMPOverlay }) as? LAMPOverlay {
                let radius = 22 * map.visibleMapRect.width / Double(max(map.bounds.width, 1))
                if let i = lo.nearest(to: mp, within: radius) {
                    onLAMP(lo.dots[i].id)
                    return
                }
            }
            // Airspace boundary lines (class, special use, ARTCC): tap the line for what it is.
            let tolerance = 18 * map.visibleMapRect.width / Double(max(map.bounds.width, 1))
            var hits: [AirspaceItem] = []
            for o in map.overlays {
                guard o is AirspacePolygon || o is SpecialPolygon || o is ArtccLine,
                      o.boundingMapRect.insetBy(dx: -tolerance, dy: -tolerance).contains(mp),
                      let r = map.renderer(for: o) as? MKOverlayPathRenderer, let path = r.path else { continue }
                let stroke = path.copy(strokingWithWidth: CGFloat(tolerance * 2), lineCap: .round, lineJoin: .round, miterLimit: 1)
                guard stroke.contains(r.point(for: mp)) else { continue }
                if let p = o as? AirspacePolygon, let s = p.space, !hits.contains(where: { $0.id == "c\(s.index)" }) { hits.append(.cls(s)) }
                if let p = o as? SpecialPolygon, let s = p.space, !hits.contains(where: { $0.id == "s\(s.index)" }) { hits.append(.sua(s)) }
                if let l = o as? ArtccLine, let b = l.boundary, !hits.contains(where: { $0.id == b.id }) { hits.append(.artcc(b)) }
            }
            if !hits.isEmpty { onAirspace(hits); return }
            for o in map.overlays.reversed() {
                guard let poly = o as? TFRPolygon, poly.boundingMapRect.contains(mp),
                      let r = map.renderer(for: poly) as? MKPolygonRenderer else { continue }
                if r.path?.contains(r.point(for: mp)) == true {
                    onTFR(poly.tfr)
                    return
                }
            }
            for o in map.overlays.reversed() {
                if let poly = o as? WxPolygon, poly.boundingMapRect.contains(mp),
                   let r = map.renderer(for: poly) as? MKPolygonRenderer,
                   r.path?.contains(r.point(for: mp)) == true {
                    onWx(poly.item)
                    return
                }
                if let line = o as? WxPolyline, let r = map.renderer(for: line) as? MKPolylineRenderer, let path = r.path {
                    // ~22 screen points of tap tolerance, expressed in map points
                    let tolerance = 22 * map.visibleMapRect.width / Double(max(map.bounds.width, 1))
                    let hit = path.copy(strokingWithWidth: CGFloat(tolerance), lineCap: .round, lineJoin: .round, miterLimit: 1)
                    if hit.contains(r.point(for: mp)) { onWx(line.item); return }
                }
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if overlay is GFAOverlay { return GFARenderer(overlay: overlay) }
            if overlay is LAMPOverlay { return LAMPRenderer(overlay: overlay) }
            if let r = AeroColor.renderer(for: overlay) { return r }
            if overlay is ObstacleOverlay { return ObstacleRenderer(overlay: overlay) }
            if let terrain = overlay as? TerrainOverlay { return MKTileOverlayRenderer(tileOverlay: terrain) }
            if let plate = overlay as? PlateOverlay {
                let r = PlateRenderer(overlay: plate)
                r.alpha = CGFloat(AppState.shared.plateOpacity)
                plateRenderer = r
                return r
            }
            if let tiles = overlay as? MKTileOverlay {
                let r = MKTileOverlayRenderer(tileOverlay: tiles)
                r.alpha = overlay is RadarOverlay ? 0.6 : 1
                return r
            }
            if let poly = overlay as? WxPolygon {
                let r = MKPolygonRenderer(polygon: poly)
                r.strokeColor = poly.item.color
                r.fillColor = poly.item.color.withAlphaComponent(0.12)
                r.lineWidth = 1.5
                return r
            }
            if let line = overlay as? WxPolyline {
                let r = MKPolylineRenderer(polyline: line)
                r.strokeColor = line.item.color
                r.lineWidth = 2
                r.lineDashPattern = [2, 4]
                return r
            }
            if let poly = overlay as? TFRPolygon {
                let r = MKPolygonRenderer(polygon: poly)
                r.strokeColor = poly.tfr.color
                r.fillColor = poly.tfr.color.withAlphaComponent(0.15)
                r.lineWidth = 2
                r.lineDashPattern = [6, 3]
                return r
            }
            if let line = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: line)
                r.strokeColor = UIColor.systemPink
                r.lineWidth = 4
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let v = AeroLayerManager.view(for: annotation, in: mapView) { return v }
            if let n = annotation as? NetTrafficAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "net") as? TrafficView
                    ?? TrafficView(annotation: n, reuseIdentifier: "net")
                v.annotation = n
                v.displayPriority = .defaultHigh
                v.configure(n.aircraft, cameraHeading: mapView.camera.heading)
                return v
            }
            if let t = annotation as? TrafficAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "tfc") as? TrafficView
                    ?? TrafficView(annotation: t, reuseIdentifier: "tfc")
                v.annotation = t
                v.configure(t.target, cameraHeading: mapView.camera.heading)
                return v
            }
            if annotation is MKUserLocation || annotation is OwnshipAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "me")
                    ?? MKAnnotationView(annotation: annotation, reuseIdentifier: "me")
                v.annotation = annotation
                v.image = planeImage
                v.canShowCallout = false
                v.displayPriority = .required
                v.zPriority = .max
                DispatchQueue.main.async { self.applyHeading(mapView) }
                return v
            }
            if let w = annotation as? WxAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "wx") as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: w, reuseIdentifier: "wx")
                v.annotation = w
                v.markerTintColor = w.item.color
                v.glyphText = w.item.glyph
                v.titleVisibility = .hidden
                v.subtitleVisibility = .hidden
                v.canShowCallout = false
                v.displayPriority = w.item.kind == .pirep ? .defaultHigh : .defaultLow
                v.clusteringIdentifier = w.item.kind.rawValue
                return v
            }
            if let cluster = annotation as? MKClusterAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "cluster") as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: cluster, reuseIdentifier: "cluster")
                v.annotation = cluster
                v.markerTintColor = (cluster.memberAnnotations.first as? WxAnnotation)?.item.color ?? .systemGray
                v.glyphText = "\(cluster.memberAnnotations.count)"
                return v
            }
            guard let a = annotation as? AirportAnnotation else { return nil }
            let v = mapView.dequeueReusableAnnotationView(withIdentifier: "apt") as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: a, reuseIdentifier: "apt")
            v.annotation = a
            v.canShowCallout = true
            v.glyphText = a.entry.id
            v.markerTintColor = a.role == "dep" ? .systemGreen : a.role == "arr" ? .systemRed : .systemBlue
            v.rightCalloutAccessoryView = UIButton(type: .detailDisclosure)
            v.displayPriority = .required
            return v
        }

        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView, calloutAccessoryControlTapped control: UIControl) {
            if let a = view.annotation as? AirportAnnotation { onSelect(a.entry) }
        }
    }
}

// MARK: - Map screen with collapsible side panel

struct MapScreen: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @ObservedObject private var tracker = LocationTracker.shared
    @ObservedObject private var tfrStore = TFRStore.shared
    @ObservedObject private var wx = WxStore.shared
    @ObservedObject private var gdl = GDL39Manager.shared
    @AppStorage("mapTraffic") private var showTraffic = true
    @ObservedObject private var live = LiveTrafficStore.shared
    @State private var selectedNet: NetAircraft?
    @ObservedObject private var obstacleStore = ObstacleStore.shared
    @ObservedObject private var terrainStore = TerrainStore.shared
    @AppStorage("mapTerrain") private var showTerrain = false
    @AppStorage("mapObstacles") private var showObstacles = false
    @AppStorage("terrainRelative") private var terrainRelative = true
    @AppStorage("terrainRefAlt") private var terrainRefAlt = 3500.0
    @AppStorage("terrainUseGPS") private var terrainUseGPS = false
    @AppStorage("panelTerrainOpen") private var terrainOpen = false
    @State private var selectedObstacle: ObstacleInfo?

    private var referenceFt: Double {
        if terrainUseGPS, let loc = tracker.location, loc.verticalAccuracy >= 0 {
            return (loc.altitude * 3.28084 / 250).rounded() * 250
        }
        return terrainRefAlt
    }
    private var terrainSettings: TerrainSettings { TerrainSettings(relative: terrainRelative, referenceFt: referenceFt) }
    @AppStorage("mapWxLayers") private var wxRaw = "metar"
    @AppStorage("panelWxOpen") private var wxOpen = false
    @State private var selectedWx: WxItem?
    @State private var region: MKCoordinateRegion?
    @State private var wxTask: Task<Void, Never>?
    @AppStorage("mapTFRs") private var showTFRs = true
    @State private var selectedTFR: TFR?
    @AppStorage("mapLayer") private var layerRaw = ChartLayer.vfr.rawValue
    @AppStorage("mapRadar") private var radar = false
    @ObservedObject private var netMode = NetworkModeStore.shared
    @ObservedObject private var chartDL = ChartDownloadStore.shared
    @ObservedObject private var aeroSettings = AeroLayerSettings.shared
    @ObservedObject private var aeroStore = AeroStore.shared
    @ObservedObject private var userWpts = UserWaypointStore.shared
    @AppStorage("panelAeroOpen") private var aeroOpen = false
    @State private var radial: AeroTarget?
    @ObservedObject private var glide = GlideRingStore.shared
    @State private var showNearest = false
    @State private var aeroSheet: AeroSheet?
    @State private var namingWaypoint: AeroTarget?
    @State private var waypointName = ""
    @AppStorage("mapShowUser") private var showUser = false
    @AppStorage("mapTrackUp") private var trackUp = true
    @ObservedObject private var gfa = GFAStore.shared
    @ObservedObject private var lamp = LAMPStore.shared
    @State private var lampStation: StationID?
    @AppStorage("panelLAMPOpen") private var lampOpen = false
    @AppStorage("panelGFAOpen") private var gfaOpen = false
    @AppStorage("mapFollow") private var follow = true
    @State private var followHold = false      // follow's own LocationTracker.start(), balanced on stop
    @State private var panelOpen = false   // ☰ menu starts closed; tap ☰ to open
    @State private var query = ""
    @State private var message: String?
    @State private var userToken = 0
    @State private var selected: NASRIndexEntry?
    @AppStorage("mapShowHSI") private var showHSI = false
    @AppStorage("mapShowAI") private var showAI = false
    @State private var showWeb = false
    @State private var plateLoading = false

    private var layer: ChartLayer { ChartLayer(rawValue: layerRaw) ?? .vfr }

    private var aeroKey: Int { aeroSettings.version &+ aeroStore.version &* 7919 &+ userWpts.waypoints.count &* 104_729 }

    enum AeroSheet: Identifiable {
        case info(AeroTarget), airspace(AeroTarget), weather(AeroTarget), editRoute, items([AirspaceItem])
        var id: String {
            switch self {
            case .items(let i): return "x" + i.map(\.id).joined(separator: ",")
            case .info(let t): return "i\(t.id)"
            case .airspace(let t): return "a\(t.id)"
            case .weather(let t): return "w\(t.id)"
            case .editRoute: return "route"
            }
        }
    }

    /// A bare map point becomes a user waypoint when it has to go into the route.
    private func routable(_ t: AeroTarget) -> NASRIndexEntry {
        t.isBarePoint ? .user(userWpts.add(t.coordinate)) : t.entry
    }

    private func handleRadial(_ a: RadialAction, _ t: AeroTarget) {
        radial = nil
        switch a {
        case .direct: app.directTo(routable(t), from: region?.center)
        case .info:
            if t.entry.isAirport { selected = t.entry } else { aeroSheet = .info(t) }
        case .airspace: aeroSheet = .airspace(t)
        case .weather: aeroSheet = .weather(t)
        case .route:
            if let i = t.routeIndex, i < app.route.count { app.route.remove(at: i) } else { app.addToRoute(routable(t)) }
        case .waypoint:
            waypointName = userWpts.nextName()
            namingWaypoint = t
        }
    }

    var body: some View {
        VStack(spacing: 0) {
        ZStack(alignment: .topTrailing) {
            AviationMapView(layer: layer, radar: radar && !netMode.active, showUser: showUser || follow,
                            focus: app.focus, route: app.route,
                            focusToken: app.mapFocusToken, userToken: userToken,
                            heading: tracker.travelHeading, plate: app.mapPlate, plateOpacity: app.plateOpacity,
                            tfrs: showTFRs ? tfrStore.tfrs : [],
                            wxVersion: wx.version,
                            ownship: tracker.location?.coordinate,
                            traffic: (showTraffic && gdl.useTraffic && gdl.status.isConnected) ? gdl.targets : [],
                            netTraffic: (live.enabled && !(showTraffic && gdl.useTraffic && gdl.status.isConnected)) ? live.aircraft : [],
                            onNet: { selectedNet = $0 },
                            terrain: showTerrain ? terrainSettings : nil,
                            obstacles: showObstacles ? obstacleStore.data : nil,
                            obstacleSettings: terrainSettings,
                            onObstacle: { selectedObstacle = $0 },
                            onSelect: { selected = $0 }, onTFR: { selectedTFR = $0 },
                            onWx: { selectedWx = $0 },
                            onRegion: { r in region = r; scheduleWx(); glide.mapCenter = r.center
                                if glide.enabled && !glide.useGPSAltitude && tracker.location == nil { glide.update(nil, force: true) } },
                            aeroVersion: aeroKey,
                            onAero: { radial = $0 },
                            onAirspace: { aeroSheet = .items($0) },
                            glideRing: glide.enabled ? glide.ring : nil,
                            glideVersion: glide.enabled ? glide.version : -2,
                            trackUp: trackUp, follow: follow,
                            onUserPan: { if follow { follow = false } },
                            gfaImage: gfa.image, gfaAlpha: gfa.opacity, gfaVersion: gfa.version,
                            lampVersion: lamp.version, onLAMP: { lampStation = StationID(id: $0) })
                .ignoresSafeArea(edges: .top)

            // Top-left: nearest suitable airport and the glide ring (opposite the ☰ menu).
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Button { showNearest = true } label: {
                        VStack(spacing: 0) {
                            Image(systemName: "airplane.arrival").font(.system(size: 16, weight: .bold))
                            Text("NRST").font(.system(size: 8, weight: .heavy))
                        }
                        .frame(width: 46, height: 46)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                    Button { withAnimation { showAI.toggle() } } label: {
                        VStack(spacing: 0) {
                            Image(systemName: "gyroscope").font(.system(size: 17, weight: .bold))
                            Text("AI").font(.system(size: 8, weight: .heavy))
                        }
                        .frame(width: 46, height: 46)
                        .foregroundStyle(showAI ? Color.white : Color.primary)
                        .background(showAI ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.ultraThinMaterial),
                                    in: RoundedRectangle(cornerRadius: 10))
                    }
                    Button { withAnimation { showHSI.toggle() } } label: {
                        VStack(spacing: 0) {
                            Image(systemName: "safari").font(.system(size: 17, weight: .bold))
                            Text("HSI").font(.system(size: 8, weight: .heavy))
                        }
                        .frame(width: 46, height: 46)
                        .foregroundStyle(showHSI ? Color.white : Color.primary)
                        .background(showHSI ? AnyShapeStyle(Color(uiColor: AeroColor.magenta)) : AnyShapeStyle(.ultraThinMaterial),
                                    in: RoundedRectangle(cornerRadius: 10))
                    }
                    Button {
                        glide.enabled.toggle()
                        if glide.enabled { tracker.start(); glide.update(tracker.location, force: true) }
                    } label: {
                        VStack(spacing: 0) {
                            Image(systemName: "circle.dashed").font(.system(size: 18, weight: .bold))
                            Text("GLIDE").font(.system(size: 8, weight: .heavy))
                        }
                        .frame(width: 46, height: 46)
                        .foregroundStyle(glide.enabled ? Color.white : Color.primary)
                        .background(glide.enabled ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.ultraThinMaterial),
                                    in: RoundedRectangle(cornerRadius: 10))
                    }
                    Button { follow.toggle() } label: {
                        VStack(spacing: 0) {
                            Image(systemName: follow ? "location.fill" : "location").font(.system(size: 17, weight: .bold))
                            Text("FOLLOW").font(.system(size: 8, weight: .heavy))
                        }
                        .frame(width: 46, height: 46)
                        .foregroundStyle(follow ? Color.white : Color.primary)
                        .background(follow ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.ultraThinMaterial),
                                    in: RoundedRectangle(cornerRadius: 10))
                    }
                    .accessibilityLabel(follow ? "Following my airplane" : "Follow my airplane")
                    Button { trackUp.toggle() } label: {
                        VStack(spacing: 0) {
                            Image(systemName: trackUp ? "location.north.line.fill" : "location.north.fill")
                                .font(.system(size: 17, weight: .bold))
                            Text(trackUp ? "TRK UP" : "N UP").font(.system(size: 8, weight: .heavy))
                        }
                        .frame(width: 46, height: 46)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .accessibilityLabel(trackUp ? "Map: track up. Tap for north up" : "Map: north up. Tap for track up")
                }
                if glide.enabled {
                    HStack(spacing: 6) {
                        Button { terrainUseGPS.toggle() } label: {
                            Text(terrainUseGPS ? "GPS ALT" : "SET ALT").font(.system(size: 10, weight: .heavy))
                                .frame(width: 52, height: 30)
                                .background(terrainUseGPS ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color.orange.opacity(0.85)),
                                            in: RoundedRectangle(cornerRadius: 7))
                        }
                        if !terrainUseGPS {
                            Button { terrainRefAlt = max(500, terrainRefAlt - 500) } label: {
                                Image(systemName: "minus").frame(width: 30, height: 30).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 7))
                            }
                            Text("\(Int(terrainRefAlt).formatted()) ft").font(.caption.monospacedDigit().bold())
                                .frame(minWidth: 62).padding(.vertical, 6).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 7))
                            Button { terrainRefAlt = min(17_500, terrainRefAlt + 500) } label: {
                                Image(systemName: "plus").frame(width: 30, height: 30).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 7))
                            }
                        }
                    }
                }
                if glide.enabled, let info = glide.info {
                    Text(info).font(.caption2).padding(6)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                        .frame(maxWidth: 230, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            GeometryReader { geo in
                panel(maxHeight: geo.size.height - 16)
                    .frame(maxWidth: .infinity, alignment: .topTrailing)
                    .padding(.top, 8)
                    .padding(.trailing, 8)
            }

            if let t = radial {
                GeometryReader { geo in
                    ZStack {
                        Color.black.opacity(0.001)
                            .contentShape(Rectangle())
                            .onTapGesture { radial = nil }
                        RadialMenu(target: t, onAction: { act in handleRadial(act, t) }, onSwitch: { radial = $0 })
                            .position(x: min(max(t.point.x, 116), geo.size.width - 116),
                                      y: min(max(t.point.y, 116), geo.size.height - 116))
                    }
                }
                .ignoresSafeArea(edges: .top)
                .transition(.opacity)
            }
        }
        // AI and HSI together take the whole screen (AI on top); either one alone shares it with the map.
        .frame(maxHeight: showAI && showHSI ? 0 : .infinity)
        .opacity(showAI && showHSI ? 0 : 1)
        .allowsHitTesting(!(showAI && showHSI))
            if showAI {
                AttitudeIndicatorView(showPanelToggles: showHSI)
                    .frame(maxHeight: .infinity)
                    .transition(.move(edge: .bottom))
            }
            if showHSI {
                HSIView()
                    .frame(maxHeight: .infinity)
                    .transition(.move(edge: .bottom))
            }
        }
        .onChange(of: showHSI) { on in if on { tracker.start() } else { tracker.stop() } }
        .onAppear { if showHSI { tracker.start() } }
        .sheet(item: $aeroSheet) { s in
            NavigationStack {
                Group {
                    switch s {
                    case .info(let t): AeroInfoView(target: t)
                    case .airspace(let t): AirspaceAtPointView(coordinate: t.coordinate, title: t.isBarePoint ? "Point" : t.entry.id, airportEntry: t.entry.isAirport && !t.isBarePoint ? t.entry : nil)
                    case .weather(let t): StationWxView(entry: t.entry)
                    case .editRoute: RouteEditorView()
                    case .items(let i): AirspaceItemsView(items: i)
                    }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { aeroSheet = nil } } }
            }
        }
        .alert("New waypoint", isPresented: Binding(get: { namingWaypoint != nil }, set: { if !$0 { namingWaypoint = nil } })) {
            TextField("Name", text: $waypointName).textInputAutocapitalization(.characters)
            Button("Save") {
                if let t = namingWaypoint { userWpts.add(t.coordinate, name: waypointName) }
                namingWaypoint = nil
            }
            Button("Save & add to route") {
                if let t = namingWaypoint { app.addToRoute(.user(userWpts.add(t.coordinate, name: waypointName))) }
                namingWaypoint = nil
            }
            Button("Cancel", role: .cancel) { namingWaypoint = nil }
        } message: {
            Text(namingWaypoint.map { String(format: "%.4f, %.4f", $0.coordinate.latitude, $0.coordinate.longitude) } ?? "")
        }
        .overlay(alignment: .bottomLeading) {
            VStack(alignment: .leading, spacing: 4) {
                if chartDL.expiredInUse.contains(layer.rawValue) {
                    Label("Some \(layer.title) tiles are from an expired chart cycle", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Color.orange, in: RoundedRectangle(cornerRadius: 5))
                        .onTapGesture { chartDL.clearExpiredInUse() }
                }
                Text(layer.tiles != nil && layer != .topo ? "Charts: FAA AIS" : layer == .topo ? "Topo: USGS" : "")
                    .font(.caption2)
                    .padding(4)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 4))
                    .opacity(layer.tiles == nil ? 0 : 1)
            }
            .padding(6)
        }
        .sheet(item: $selected) { entry in
            NavigationStack {
                AirportInfoView(entry: entry, nasr: nasr, tpp: tpp)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { selected = nil } }
                    }
            }
        }
        .sheet(isPresented: $showWeb) {
            NavigationStack {
                WebChartView(title: "1800wxBrief", url: URL(string: "https://www.1800wxbrief.com/Website/interactiveMap")!)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { showWeb = false } }
                    }
            }
        }
        .sheet(item: $selectedWx) { item in
            NavigationStack {
                WxDetailView(item: item)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { selectedWx = nil } }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        .task {
            // National products (SIGMET / G-AIRMET) refresh every 5 minutes
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300 * 1_000_000_000)
                if let region { await wx.update(enabled: wxEnabled, region: region, force: true) }
            }
        }
        .sheet(item: $selectedObstacle) { o in
            NavigationStack {
                ObstacleDetailView(o: o)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { selectedObstacle = nil } } }
            }
            .presentationDetents([.medium])
        }
        .task(id: showObstacles) { if showObstacles { await obstacleStore.loadIfNeeded() } }
        .sheet(item: $selectedNet) { a in
            NavigationStack {
                NetAircraftView(a: a)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { selectedNet = nil } } }
            }
            .presentationDetents([.medium, .large])
        }
        .task(id: live.enabled) {
            guard live.enabled else { return }
            while !Task.isCancelled && live.enabled {
                if let r = region {
                    let halfDiag = CLLocation(latitude: r.center.latitude, longitude: r.center.longitude)
                        .distance(from: CLLocation(latitude: r.center.latitude + r.span.latitudeDelta / 2,
                                                   longitude: r.center.longitude + r.span.longitudeDelta / 2)) / 1852
                    await live.fetch(center: r.center, radius: min(halfDiag, live.radiusNM))
                }
                try? await Task.sleep(nanoseconds: UInt64(max(live.interval, 5) * 1_000_000_000))
            }
        }
        .sheet(item: $selectedTFR) { t in
            NavigationStack {
                TFRDetailView(tfr: t)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { selectedTFR = nil } }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        .task(id: showTFRs) {
            guard showTFRs else { return }
            while !Task.isCancelled {
                await tfrStore.refreshIfStale()
                try? await Task.sleep(nanoseconds: 600 * 1_000_000_000)
            }
        }
        .onAppear { if showUser || glide.enabled { tracker.start() } }
        .onReceive(tracker.$location) { glide.update($0) }
        // Same altitude setting as Terrain → "Use GPS altitude" / reference altitude.
        .onChange(of: terrainUseGPS) { _ in glide.settingsChanged() }
        .onChange(of: terrainRefAlt) { _ in glide.settingsChanged() }
        .sheet(isPresented: $showNearest) {
            NavigationStack {
                NearestAirportsView(from: tracker.location?.coordinate ?? region?.center ?? CLLocationCoordinate2D(latitude: 43.05, longitude: -73.86),
                                    usingGPS: tracker.location != nil)
            }
        }
        .onDisappear {
            if showUser { tracker.stop() }
            if followHold { tracker.stop(); followHold = false }
        }
        .onAppear { if follow && !followHold { tracker.start(); followHold = true } }
        .onAppear { if gfa.product != nil && gfa.image == nil { gfa.reload() } }
        .task { if lamp.product != nil { await lamp.refreshIfNeeded() } }
        .sheet(item: $lampStation) { s in
            NavigationStack {
                Group {
                    if let st = lamp.stations.first(where: { $0.id == s.id }) { LAMPStationView(station: st) }
                    else { Text("No LAMP forecast for \(s.id)") }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { lampStation = nil } } }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: follow) { on in
            if on && !followHold { tracker.start(); followHold = true }
            if !on && followHold { tracker.stop(); followHold = false }
        }
    }

    @AppStorage("panelChartOpen") private var chartOpen = false
    @AppStorage("panelShowOpen") private var showOpen = false
    @AppStorage("panelRouteOpen") private var routeOpen = true
    @AppStorage("panelApproachOpen") private var approachOpen = false
    @AppStorage("panelMoreOpen") private var moreOpen = false

    @ViewBuilder private func panel(maxHeight: CGFloat) -> some View {
        if panelOpen {
            VStack(alignment: .leading, spacing: 0) {
                // Header with minimize button
                HStack {
                    Text("Map").font(.headline)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { panelOpen = false }
                    } label: {
                        Image(systemName: "chevron.right.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.hierarchical)
                    }
                    .accessibilityLabel("Minimize menu")
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 6)

                ViewThatFits(in: .vertical) {
                    menuContent
                    ScrollView { menuContent }
                }
            }
            .frame(width: 180)
            .frame(maxHeight: maxHeight, alignment: .top)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .transition(.move(edge: .trailing).combined(with: .opacity))
        } else {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { panelOpen = true }
            } label: {
                Image(systemName: "line.3.horizontal")
                    .font(.headline)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }
            .accessibilityLabel("Show map menu")
        }
    }

    @ViewBuilder private var menuContent: some View {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Airport", text: $query)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit(goToAirport)
                }
                .padding(8)
                .background(Color(.systemBackground).opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
                if let message { Text(message).font(.caption2).foregroundStyle(.red) }

                PanelSection(title: "Chart", summary: layer.title, expanded: $chartOpen) {
                    ForEach(ChartLayer.allCases) { l in
                        Button {
                            layerRaw = l.rawValue
                            withAnimation { chartOpen = false }
                        } label: {
                            Label(l.title, systemImage: l.icon)
                                .font(.subheadline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 5).padding(.horizontal, 8)
                                .background(layer == l ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                .foregroundStyle(layer == l ? .white : .primary)
                        }
                    }
                }

                AeroPanelSection(layer: layer, expanded: $aeroOpen)

                PanelSection(title: "Terrain", summary: terrainSummary, expanded: $terrainOpen) {
                    Toggle(isOn: $showTerrain) { Label("Terrain", systemImage: "mountain.2.fill") }.font(.subheadline)
                    Toggle(isOn: $showObstacles) { Label("Obstacles", systemImage: "antenna.radiowaves.left.and.right") }.font(.subheadline)
                    if showTerrain && terrainStore.downloaded.isEmpty {
                        Text("Download terrain in About first.").font(.caption2).foregroundStyle(.orange)
                    }
                    if showObstacles && obstacleStore.meta == nil {
                        Text("Download obstacles in About first.").font(.caption2).foregroundStyle(.orange)
                    } else if showObstacles && obstacleStore.isExpired {
                        Text("Obstacle data expired; re-pull in About.").font(.caption2).foregroundStyle(.red)
                    }
                    Picker("Colors", selection: $terrainRelative) {
                        Text("Relief").tag(false)
                        Text("Clearance").tag(true)
                    }
                    .pickerStyle(.segmented)
                    if terrainRelative {
                        Toggle("Use GPS altitude", isOn: $terrainUseGPS).font(.caption)
                        if !terrainUseGPS {
                            Stepper(value: $terrainRefAlt, in: 500...17_500, step: 500) {
                                Text("\(Int(terrainRefAlt).formatted()) ft").font(.caption.monospacedDigit())
                            }
                        } else {
                            Text("GPS: \(Int(referenceFt).formatted()) ft").font(.caption2).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.red.opacity(0.7)).frame(width: 10, height: 10)
                            Text("< 100 ft below").font(.caption2)
                        }
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.yellow.opacity(0.7)).frame(width: 10, height: 10)
                            Text("< 1,000 ft below").font(.caption2)
                        }
                    }
                }

                PanelSection(title: "Weather", summary: wxSummary, expanded: $wxOpen) {
                    ForEach(WxKind.allCases) { k in
                        VStack(alignment: .leading, spacing: 1) {
                            Toggle(isOn: wxBinding(k)) { Label(k.title, systemImage: k.icon) }
                                .font(.subheadline)
                            if wxEnabled.contains(k), let st = wx.status[k] {
                                Text(st).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button {
                        if let region { Task { await wx.update(enabled: wxEnabled, region: region, force: true) } }
                    } label: {
                        Label(wx.loading ? "Loading…" : "Refresh weather", systemImage: "arrow.clockwise")
                    }
                    .font(.subheadline)
                    .disabled(wx.loading)
                }

                PanelSection(title: "Weather maps (GFA)", summary: gfa.product?.title ?? "Off", expanded: $gfaOpen) {
                    GFAPanelContent()
                }

                PanelSection(title: "LAMP (experimental)", summary: lamp.product?.title ?? "Off", expanded: $lampOpen) {
                    LAMPPanelContent()
                }

                PanelSection(title: "Show", summary: showSummary, expanded: $showOpen) {
                    Toggle(isOn: $radar) { Label("Radar", systemImage: "cloud.rain") }
                        .font(.subheadline)
                    Toggle(isOn: $showTFRs) { Label("TFRs", systemImage: "exclamationmark.octagon") }
                        .font(.subheadline)
                    Toggle(isOn: $live.enabled) { Label("Live traffic (adsb.fi)", systemImage: "airplane.departure") }
                        .font(.subheadline)
                    if live.enabled {
                        Text(live.status ?? "\(live.aircraft.count) aircraft · \(live.updated?.formatted(date: .omitted, time: .standard) ?? "loading")")
                            .font(.caption2).foregroundStyle(live.status == nil ? Color.secondary : Color.orange)
                    }
                    if live.enabled || (gdl.status.isConnected && showTraffic) {
                        TrafficLegend()
                    }
                    if gdl.status.isConnected {
                        Toggle(isOn: $showTraffic) { Label("ADS-B traffic", systemImage: "airplane.circle") }
                            .font(.subheadline)
                        Text("GDL 39 · \(gdl.targets.count) targets · GPS: \(tracker.source)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if showTFRs {
                        HStack {
                            if tfrStore.loading { ProgressView().controlSize(.mini) }
                            Text(tfrStatus).font(.caption2).foregroundStyle(tfrStore.error == nil ? Color.secondary : Color.red)
                            Spacer()
                            Button { Task { await tfrStore.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                                .font(.caption)
                                .disabled(tfrStore.loading)
                        }
                    }
                    Toggle(isOn: Binding(get: { showUser }, set: { v in
                        showUser = v
                        if v { tracker.start(); userToken += 1 } else { tracker.stop() }
                    })) { Label("My position", systemImage: "location") }
                        .font(.subheadline)
                    if showUser {
                        Button { userToken += 1 } label: { Label("Center on me", systemImage: "location.viewfinder") }
                            .font(.subheadline)
                    }
                }

                if !app.route.isEmpty {
                    PanelSection(title: "Route", summary: app.route.map(\.id).joined(separator: "→"), expanded: $routeOpen) {
                        Text(app.route.map(\.id).joined(separator: " → ")).font(.subheadline.monospaced())
                            .foregroundStyle(Color(uiColor: AeroColor.route))
                        Text(RouteMath.summary(app.route)).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Fit") { app.mapFocusToken += 1 }
                            Spacer()
                            Button("Edit") { aeroSheet = .editRoute }
                            Spacer()
                            Button("Clear", role: .destructive) { app.route = [] }
                        }
                        .font(.subheadline)
                    }
                }

                if app.mapPlate != nil || !focusApproaches.isEmpty {
                    PanelSection(title: "Approach",
                                 summary: app.mapPlate == nil ? "\(focusApproaches.count)" : "On",
                                 expanded: $approachOpen) {
                        plateControls
                    }
                }

                PanelSection(title: "More", summary: nil, expanded: $moreOpen) {
                    if let f = app.focus {
                        Button { selected = f } label: { Label("\(f.id) info", systemImage: "info.circle") }
                            .font(.subheadline)
                    }
                    Button { showWeb = true } label: { Label("1800wxBrief", systemImage: "safari") }
                        .font(.subheadline)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
    }

    private var terrainSummary: String {
        let parts = [showTerrain ? "Terrain" : nil, showObstacles ? "Obst" : nil].compactMap { $0 }
        return parts.isEmpty ? "Off" : parts.joined(separator: "·")
    }

    private var wxEnabled: Set<WxKind> {
        Set(wxRaw.split(separator: ",").compactMap { WxKind(rawValue: String($0)) })
    }

    private func wxBinding(_ k: WxKind) -> Binding<Bool> {
        Binding(get: { wxEnabled.contains(k) }, set: { on in
            var s = wxEnabled
            if on { s.insert(k) } else { s.remove(k) }
            wxRaw = WxKind.allCases.filter { s.contains($0) }.map(\.rawValue).joined(separator: ",")
            if !on { wx.clear(k) }
            scheduleWx(delay: 0)
        })
    }

    private var wxSummary: String {
        let n = wxEnabled.count
        return n == 0 ? "Off" : "\(n) on"
    }

    /// Debounced fetch after the map stops moving.
    private func scheduleWx(delay: Double = 1.2) {
        wxTask?.cancel()
        let enabled = wxEnabled
        wxTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let region else { return }
            await wx.update(enabled: enabled, region: region)
        }
    }

    private var tfrStatus: String {
        if let e = tfrStore.error { return e }
        guard let t = tfrStore.lastUpdated else { return "Loading TFRs…" }
        return "\(tfrStore.tfrs.count) active · \(t.formatted(date: .omitted, time: .shortened))"
    }

    private var showSummary: String {
        let parts = [showTFRs ? "TFR" : nil, radar ? "Radar" : nil, showUser ? "Me" : nil].compactMap { $0 }
        return parts.isEmpty ? "Off" : parts.joined(separator: "·")
    }

    private var focusApproaches: [TPPChart] {
        guard let f = app.focus else { return [] }
        let t = tpp.airports.first { $0.ident == f.id && $0.state == f.state }
            ?? tpp.airports.first { $0.ident == f.id }
            ?? OfflineStore.shared.packages[f.id]?.tpp
        return (t?.charts ?? []).filter { $0.code == "IAP" }
    }

    @ViewBuilder private var plateControls: some View {
        if let plate = app.mapPlate {
            Text(plate.title).font(.caption).lineLimit(2)
            Slider(value: $app.plateOpacity, in: 0.3...1)
            Button("Remove plate", role: .destructive) { app.mapPlate = nil }
                .font(.subheadline)
        }
        if let f = app.focus, !focusApproaches.isEmpty {
            Menu {
                ForEach(focusApproaches) { chart in
                    Button(chart.name.capitalized) { Task { await overlay(chart, airport: f) } }
                }
            } label: {
                Label(plateLoading ? "Loading…" : "\(f.id) approaches", systemImage: "square.2.layers.3d")
                    .font(.subheadline)
            }
            .disabled(plateLoading)
        }
    }

    private func overlay(_ chart: TPPChart, airport: NASRIndexEntry) async {
        plateLoading = true
        defer { plateLoading = false }
        let cycle = tpp.cycle ?? OfflineStore.shared.packages[airport.id]?.cycle ?? TPPCycle.current()
        var data: Data?
        if let ref = OfflineStore.shared.ref(airport.id, pdf: chart.pdf), !ref.isExpired {
            data = try? Data(contentsOf: ref.file)
        }
        if data == nil {
            data = try? await PDFFetcher.fetch(TPPCycle.chartURL(cycle: cycle, pdf: chart.pdf), aopa: false)
        }
        if data == nil, let ref = OfflineStore.shared.ref(airport.id, pdf: chart.pdf) {
            data = try? Data(contentsOf: ref.file)
        }
        guard let data, let doc = PDFDocument(data: data), let page = doc.page(at: 0),
              !GeoPDF.viewports(for: page).isEmpty else {
            message = "That chart couldn't be loaded or isn't georeferenced."
            return
        }
        message = nil
        app.mapPlate = MapPlate(title: "\(airport.id) \(chart.name.capitalized)", data: data)
    }

    private func goToAirport() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        if let e = nasr.resolve(q) ?? nasr.search(q).first {
            message = nil
            query = ""
            app.setFocus(e)
            app.mapFocusToken += 1
        } else {
            message = nasr.index.isEmpty ? "Airport database still loading." : "No airport \"\(q.uppercased())\"."
        }
    }
}

/// Collapsible menu group with a hamburger header.
struct PanelSection<Content: View>: View {
    let title: String
    let summary: String?
    @Binding var expanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal")
                    Text(title).bold()
                    Spacer(minLength: 4)
                    if !expanded, let summary {
                        Text(summary).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                }
                .font(.subheadline)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                content()
                    .padding(.leading, 4)
            }
            Divider()
        }
    }
}

/// Altitude colour key for traffic symbols.
struct TrafficLegend: View {
    private let rows: [(String, UIColor)] = [("GND", TrafficIcon.groundColor)]
        + [0.0, 5_000, 10_000, 15_000, 20_000, 25_000, 30_000, 35_000, 40_000, 45_000].map { a in
            (a == 0 ? "0" : "\(Int(a / 1000))k", TrafficIcon.color(altitude: a, onGround: false, groundSpeed: nil))
        }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("ALTITUDE").font(.caption2.bold()).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], alignment: .leading, spacing: 3) {
                ForEach(rows, id: \.0) { label, color in
                    HStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(color))
                            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.black.opacity(0.4), lineWidth: 0.5))
                            .frame(width: 10, height: 10)
                        Text(label).font(.caption2.monospacedDigit())
                    }
                }
            }
            HStack(spacing: 8) {
                Image(uiImage: TrafficIcon.image(.airplane, color: .label, size: 14))
                Text("plane").font(.caption2)
                Image(uiImage: TrafficIcon.image(.helicopter, color: .label, size: 14))
                Text("helo").font(.caption2)
            }
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
