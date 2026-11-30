import SwiftUI
import MapKit
import CoreLocation

// MARK: - Layer settings (Map → Map data)

@MainActor
final class AeroLayerSettings: ObservableObject {
    static let shared = AeroLayerSettings()
    private static let d = UserDefaults.standard
    private static func b(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) as? Bool ?? def }

    @Published var airports = b("aeroAirports", true) { didSet { save("aeroAirports", airports) } }
    @Published var privateAirports = b("aeroPrivate", false) { didSet { save("aeroPrivate", privateAirports) } }
    @Published var navaids = b("aeroNavaids", true) { didSet { save("aeroNavaids", navaids) } }
    @Published var fixes = b("aeroFixes", true) { didSet { save("aeroFixes", fixes) } }
    @Published var userWaypoints = b("aeroUser", true) { didSet { save("aeroUser", userWaypoints) } }
    @Published var artcc = b("aeroArtcc", true) { didSet { save("aeroArtcc", artcc) } }
    @Published var classB = b("aeroClassB", true) { didSet { save("aeroClassB", classB) } }
    @Published var classC = b("aeroClassC", true) { didSet { save("aeroClassC", classC) } }
    @Published var classD = b("aeroClassD", true) { didSet { save("aeroClassD", classD) } }
    @Published var classE = b("aeroClassE", false) { didSet { save("aeroClassE", classE) } }
    @Published var onCharts = b("aeroOnCharts", false) { didSet { save("aeroOnCharts", onCharts) } }
    @Published private(set) var version = 0

    private func save(_ k: String, _ v: Bool) { Self.d.set(v, forKey: k); version += 1 }

    /// Satellite, street and IFR charts always draw the data; VFR/TAC/Topo only when asked.
    func active(on layer: ChartLayer) -> Bool {
        [.satellite, .street, .ifrLow, .ifrHigh].contains(layer) || onCharts
    }

    var summary: String {
        var s: [String] = []
        if airports { s.append("APT") }
        if navaids { s.append("NAV") }
        if fixes { s.append("FIX") }
        if classB || classC || classD || classE { s.append("B/C/D") }
        if artcc { s.append("ARTCC") }
        return s.isEmpty ? "Off" : s.joined(separator: " ")
    }
}

// MARK: - Colors

enum AeroColor {
    static let cyan = UIColor(red: 0.15, green: 0.85, blue: 0.95, alpha: 1)
    static let magenta = UIColor(red: 0.93, green: 0.10, blue: 0.85, alpha: 1)
    static let towered = UIColor(red: 0.35, green: 0.75, blue: 1.00, alpha: 1)
    static let ndb = UIColor(red: 0.80, green: 0.50, blue: 0.95, alpha: 1)
    static let route = UIColor(red: 0.0, green: 0.9, blue: 1.0, alpha: 1)
    static let artcc = UIColor(red: 0.55, green: 0.85, blue: 0.75, alpha: 1)
    static let classB = UIColor(red: 0.45, green: 0.78, blue: 1.00, alpha: 1)    // light blue, solid
    static let classC = UIColor(red: 0.93, green: 0.10, blue: 0.85, alpha: 1)    // magenta, solid
    static let classD = UIColor(red: 1.00, green: 0.88, blue: 0.20, alpha: 1)    // yellow, dashed
    static let classE = UIColor(red: 0.93, green: 0.10, blue: 0.85, alpha: 0.8)  // magenta, dotted

    static func airspace(_ cls: String) -> UIColor {
        switch cls { case "B": return classB; case "C": return classC; case "D": return classD; default: return classE }
    }
}

// MARK: - Symbols

enum AeroSymbol {
    private static var cache: [String: UIImage] = [:]

    /// Symbol size multiplier for the current zoom (1× zoomed out … 2× zoomed in). Images are
    /// re-rendered at each step so they stay sharp.
    static var scale: CGFloat = 1

    static func image(_ key: String, size: CGFloat = 22, draw: (CGContext, CGRect) -> Void) -> UIImage {
        let s = scale
        let k = "\(key)@\(s)"
        if let i = cache[k] { return i }
        let f = UIGraphicsImageRendererFormat()
        f.scale = UIScreen.main.scale
        let img = UIGraphicsImageRenderer(size: CGSize(width: size * s, height: size * s), format: f).image { ctx in
            ctx.cgContext.scaleBy(x: s, y: s)
            draw(ctx.cgContext, CGRect(x: 0, y: 0, width: size, height: size))
        }
        cache[k] = img
        return img
    }

    /// 1.0 up to zoom 8.5 (sectional-wide view), +0.25 per zoom level, capped at 2.0.
    static func scale(forZoom z: Double) -> CGFloat {
        CGFloat((min(2, max(1, 1 + (z - 8.5) * 0.25)) * 4).rounded() / 4)
    }

    /// Searched-for airport: the normal symbol on a white halo.
    static func focused(_ e: NASRIndexEntry) -> UIImage {
        let base = airport(e)
        return image("focus-\(e.id)-\(e.isTowered)-\(e.runwayHeading ?? -1)-\(e.use)-\(e.site)", size: 32) { _, r in
            let halo = UIBezierPath(ovalIn: r.insetBy(dx: 1.5, dy: 1.5))
            UIColor.white.withAlphaComponent(0.35).setFill(); halo.fill()
            UIColor.white.setStroke(); halo.lineWidth = 2; halo.stroke()
            let w = base.size.width / scale, h = base.size.height / scale
            base.draw(in: CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h))
        }
    }

    /// METAR flight-category dot that sits at the airport symbol's upper left.
    static func categoryDot(_ color: UIColor) -> UIImage {
        var rgb: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getRed(&rgb.0, green: &rgb.1, blue: &rgb.2, alpha: &rgb.3)
        return image(String(format: "cat-%.2f-%.2f-%.2f", rgb.0, rgb.1, rgb.2), size: 11) { _, r in
            let p = UIBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1))
            color.setFill(); p.fill()
            UIColor.black.withAlphaComponent(0.75).setStroke(); p.lineWidth = 1.2; p.stroke()
        }
    }

    static func hexagon(_ c: CGPoint, _ r: CGFloat) -> UIBezierPath {
        let p = UIBezierPath()
        for k in 0..<6 {
            let a = CGFloat(k) * .pi / 3
            let pt = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
            k == 0 ? p.move(to: pt) : p.addLine(to: pt)
        }
        p.close()
        return p
    }

    /// ForeFlight-style airport symbols: towered = light blue, non-towered = magenta.
    /// Public airports: a badge with four lugs and a white bar along the longest runway.
    /// Private airports: a disc with "R"; heliports "H"; seaplane bases "S".
    static func airport(_ e: NASRIndexEntry) -> UIImage {
        let towered = e.isTowered
        let color = towered ? AeroColor.towered : AeroColor.magenta
        let letter: String? = e.site == "H" ? "H" : e.site == "S" ? "S" : (e.use != "PU" ? "R" : nil)
        if let letter {
            return image("apt-\(letter)-\(towered)", size: 20) { _, r in
                let disc = UIBezierPath(ovalIn: r.insetBy(dx: 1.5, dy: 1.5))
                color.setFill(); disc.fill()
                UIColor.black.withAlphaComponent(0.6).setStroke(); disc.lineWidth = 1; disc.stroke()
                let ring = UIBezierPath(ovalIn: r.insetBy(dx: 3.5, dy: 3.5))
                UIColor.white.setStroke(); ring.lineWidth = 1.6; ring.stroke()
                let s = NSAttributedString(string: letter, attributes: [.font: UIFont.systemFont(ofSize: 9, weight: .black), .foregroundColor: UIColor.white])
                let sz = s.size()
                s.draw(at: CGPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2))
            }
        }
        let hdg = e.runwayHeading.map { (($0 + 5) / 10 * 10) % 180 }
        return image("apt-\(towered)-\(hdg ?? -1)", size: 24) { g, r in
            let c = CGPoint(x: r.midX, y: r.midY)
            // Badge: circle plus four square lugs on the diagonals.
            let badge = UIBezierPath(arcCenter: c, radius: 7.5, startAngle: 0, endAngle: .pi * 2, clockwise: true)
            for k in 0..<4 {
                let ang = CGFloat(k) * .pi / 2 + .pi / 4
                let lug = UIBezierPath(roundedRect: CGRect(x: -2.6, y: -2.6, width: 5.2, height: 5.2), cornerRadius: 1)
                lug.apply(CGAffineTransform(rotationAngle: ang))
                lug.apply(CGAffineTransform(translationX: c.x + 7.6 * cos(ang), y: c.y + 7.6 * sin(ang)))
                badge.append(lug)
            }
            g.setShadow(offset: .zero, blur: 1.5, color: UIColor.black.withAlphaComponent(0.8).cgColor)
            color.setFill(); badge.fill()
            g.setShadow(offset: .zero, blur: 0, color: nil)
            // Runway bar along the longest runway (true heading; north-up map).
            let bar = UIBezierPath(roundedRect: CGRect(x: -1.6, y: -6.5, width: 3.2, height: 13), cornerRadius: 1)
            bar.apply(CGAffineTransform(rotationAngle: CGFloat(hdg ?? 0) * .pi / 180))
            bar.apply(CGAffineTransform(translationX: c.x, y: c.y))
            if hdg != nil { UIColor.white.setFill(); bar.fill() }
            else { UIColor.white.setFill(); UIBezierPath(ovalIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5)).fill() }
        }
    }

    static func navaid(_ n: Navaid) -> UIImage {
        image("nav\(n.type)", size: 24) { g, r in
            let c = CGPoint(x: r.midX, y: r.midY)
            let color = n.isNDB ? AeroColor.ndb : AeroColor.cyan
            UIColor.black.withAlphaComponent(0.45).setFill()
            UIBezierPath(ovalIn: r.insetBy(dx: 3, dy: 3)).fill()
            color.setStroke(); color.setFill()
            switch n.type {
            case "NDB", "NDB/DME":
                for k in 0..<16 {
                    let a = CGFloat(k) * .pi / 8
                    UIBezierPath(ovalIn: CGRect(x: c.x + 8 * cos(a) - 1, y: c.y + 8 * sin(a) - 1, width: 2, height: 2)).fill()
                }
                UIBezierPath(ovalIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5)).fill()
                if n.type == "NDB/DME" {
                    let sq = UIBezierPath(rect: r.insetBy(dx: 2, dy: 2)); sq.lineWidth = 1.2; sq.stroke()
                }
            case "DME":
                let sq = UIBezierPath(rect: r.insetBy(dx: 5, dy: 5)); sq.lineWidth = 2; sq.stroke()
                UIBezierPath(ovalIn: CGRect(x: c.x - 1.5, y: c.y - 1.5, width: 3, height: 3)).fill()
            default:
                let hex = hexagon(c, 7)
                hex.lineWidth = 2; hex.stroke()
                UIBezierPath(ovalIn: CGRect(x: c.x - 1.5, y: c.y - 1.5, width: 3, height: 3)).fill()
                if n.type == "VOR/DME" {
                    let sq = UIBezierPath(rect: r.insetBy(dx: 3.5, dy: 3.5)); sq.lineWidth = 1.5; sq.stroke()
                }
                if n.type == "VORTAC" || n.type == "TACAN" {
                    for k in [0, 2, 4] {
                        let a = CGFloat(k) * .pi / 3 + .pi / 6
                        g.saveGState()
                        g.translateBy(x: c.x + 8.5 * cos(a), y: c.y + 8.5 * sin(a))
                        g.rotate(by: a + .pi / 2)
                        UIBezierPath(rect: CGRect(x: -3.5, y: -1.8, width: 7, height: 3.6)).fill()
                        g.restoreGState()
                    }
                }
            }
        }
    }

    static func fix(_ f: Fix) -> UIImage {
        if f.isVFR {
            return image("vfrwpt", size: 16) { _, r in
                let c = CGPoint(x: r.midX, y: r.midY)
                let p = UIBezierPath()
                for k in 0..<8 {
                    let a = CGFloat(k) * .pi / 4 - .pi / 2
                    let rr: CGFloat = k % 2 == 0 ? 7 : 2.5
                    let pt = CGPoint(x: c.x + rr * cos(a), y: c.y + rr * sin(a))
                    k == 0 ? p.move(to: pt) : p.addLine(to: pt)
                }
                p.close()
                AeroColor.magenta.setFill(); p.fill()
                UIColor.white.setStroke(); p.lineWidth = 0.8; p.stroke()
            }
        }
        // Solid cyan triangles, as on ForeFlight's maps.
        return image("fix-solid", size: 13) { _, r in
            let p = UIBezierPath()
            p.move(to: CGPoint(x: r.midX, y: 1.5)); p.addLine(to: CGPoint(x: r.maxX - 1.5, y: r.maxY - 2.5)); p.addLine(to: CGPoint(x: 1.5, y: r.maxY - 2.5)); p.close()
            AeroColor.cyan.setFill(); p.fill()
            UIColor.black.withAlphaComponent(0.55).setStroke(); p.lineWidth = 0.8; p.stroke()
        }
    }

    static func user() -> UIImage {
        image("user", size: 22) { _, r in
            let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
            UIImage(systemName: "flag.fill", withConfiguration: cfg)?.withTintColor(.systemOrange, renderingMode: .alwaysOriginal)
                .draw(in: r.insetBy(dx: 2, dy: 2))
        }
    }

    static func vertex() -> UIImage {
        image("vertex", size: 16) { _, r in
            let p = UIBezierPath(ovalIn: r.insetBy(dx: 2, dy: 2))
            UIColor.white.setFill(); p.fill()
            AeroColor.route.setStroke(); p.lineWidth = 3; p.stroke()
        }
    }
}

// MARK: - Annotations and overlays

final class AeroPointAnnotation: NSObject, MKAnnotation {
    enum Kind { case airport(NASRIndexEntry), navaid(Navaid), fix(Fix), user(UserWaypoint) }
    let key: String
    let kind: Kind
    let coordinate: CLLocationCoordinate2D
    init(key: String, kind: Kind, coordinate: CLLocationCoordinate2D) {
        self.key = key; self.kind = kind; self.coordinate = coordinate
    }
    var label: String {
        switch kind {
        case .airport(let e): return e.icao.isEmpty ? e.id : e.icao
        case .navaid(let n): return n.ident
        case .fix(let f): return f.ident
        case .user(let w): return w.name
        }
    }
    var entry: NASRIndexEntry {
        switch kind {
        case .airport(let e): return e
        case .navaid(let n): return .navaid(n)
        case .fix(let f): return .fix(f)
        case .user(let w): return .user(w)
        }
    }
}

/// A point on the active route (drawn as a cyan ring; tap for the menu, long-press-drag to move).
final class RouteVertexAnnotation: NSObject, MKAnnotation {
    let entry: NASRIndexEntry
    let index: Int
    let coordinate: CLLocationCoordinate2D
    init(entry: NASRIndexEntry, index: Int) {
        self.entry = entry; self.index = index
        coordinate = entry.coordinate ?? .init()
    }
}

final class AeroPointView: MKAnnotationView {
    private let label = UILabel()
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        label.font = .systemFont(ofSize: 10, weight: .bold)
        label.textColor = .white
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowOpacity = 1
        label.layer.shadowRadius = 1.5
        label.layer.shadowOffset = .zero
        label.textAlignment = .center
        addSubview(label)
        canShowCallout = false
        collisionMode = .circle
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(image: UIImage, text: String, priority: MKFeatureDisplayPriority, color: UIColor = .white) {
        self.image = image
        label.font = .systemFont(ofSize: 10 * AeroSymbol.scale, weight: .bold)
        label.text = text
        label.textColor = color
        label.sizeToFit()
        let w = max(image.size.width, label.bounds.width)
        label.frame = CGRect(x: (image.size.width - label.bounds.width) / 2, y: image.size.height - 1,
                             width: label.bounds.width, height: label.bounds.height)
        displayPriority = priority
        _ = w
    }
}

/// Ceiling over floor in hundreds of feet ("180 / 70", "40 / SFC"), drawn inside the airspace.
final class AirspaceLabelAnnotation: NSObject, MKAnnotation {
    let key: String
    let space: ClassAirspace
    let coordinate: CLLocationCoordinate2D
    init(key: String, space: ClassAirspace, coordinate: CLLocationCoordinate2D) {
        self.key = key; self.space = space; self.coordinate = coordinate
    }

    static func hundreds(_ v: String) -> String {
        if let n = Int(v.filter(\.isNumber)), !v.uppercased().contains("SFC") { return "\(n / 100)" }
        return v.uppercased().contains("SFC") ? "SFC" : v
    }

    static func image(_ s: ClassAirspace) -> UIImage {
        let top = hundreds(s.upper), bottom = hundreds(s.lower)
        let color = AeroColor.airspace(s.cls)
        return AeroSymbol.image("lbl-\(s.cls)-\(top)-\(bottom)", size: 40) { g, r in
            let font = UIFont.systemFont(ofSize: 13, weight: .heavy)
            g.setShadow(offset: .zero, blur: 2, color: UIColor.black.cgColor)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let t = NSAttributedString(string: top, attributes: attrs), b = NSAttributedString(string: bottom, attributes: attrs)
            let ts = t.size(), bs = b.size()
            t.draw(at: CGPoint(x: r.midX - ts.width / 2, y: r.midY - ts.height - 1))
            b.draw(at: CGPoint(x: r.midX - bs.width / 2, y: r.midY + 1))
            let w = max(ts.width, bs.width) + 4
            let line = UIBezierPath(rect: CGRect(x: r.midX - w / 2, y: r.midY - 0.8, width: w, height: 1.6))
            color.setFill(); line.fill()
        }
    }
}

/// The airport you searched for (drawn with our symbol plus a halo, not a map pin).
final class FocusAnnotation: NSObject, MKAnnotation {
    let entry: NASRIndexEntry
    let coordinate: CLLocationCoordinate2D
    init(entry: NASRIndexEntry) { self.entry = entry; coordinate = entry.coordinate ?? .init() }
}

final class RoutePolyline: MKGeodesicPolyline {}
final class RubberBandLine: MKPolyline {}
final class ArtccLine: MKPolyline { var boundary: ArtccBoundary? }
final class AirspacePolygon: MKPolygon { var space: ClassAirspace? }

extension AeroColor {
    /// Line width and dashes for airspace/ARTCC at the current zoom (up to 2× when zoomed in).
    static func styleWidth(_ v: MKOverlayPathRenderer, overlay: MKOverlay) {
        let s = AeroSymbol.scale
        var w: CGFloat = 1.5, dash: [CGFloat]? = nil
        if overlay is ArtccLine { w = 2.5; dash = [14, 4, 2, 4] }
        else if let p = overlay as? AirspacePolygon, let sp = p.space {
            switch sp.cls {
            case "B", "C": w = 2.5
            case "D": w = 2; dash = [7, 5]
            default: w = 1.5; dash = [2, 4]
            }
        }
        v.lineWidth = w * s
        v.lineDashPattern = dash?.map { NSNumber(value: Double($0 * s)) }
    }

    static func renderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        if let r = overlay as? RoutePolyline {
            let v = MKPolylineRenderer(polyline: r)
            v.strokeColor = AeroColor.route
            v.lineWidth = 4
            return v
        }
        if let b = overlay as? RubberBandLine {
            let v = MKPolylineRenderer(polyline: b)
            v.strokeColor = AeroColor.route
            v.lineWidth = 3
            v.lineDashPattern = [8, 5]
            return v
        }
        if let a = overlay as? ArtccLine {
            let v = MKPolylineRenderer(polyline: a)
            v.strokeColor = AeroColor.artcc.withAlphaComponent(0.85)
            styleWidth(v, overlay: a)
            return v
        }
        if let p = overlay as? AirspacePolygon, let s = p.space {
            let v = MKPolygonRenderer(polygon: p)
            let color = AeroColor.airspace(s.cls)
            v.strokeColor = color
            switch s.cls {
            case "B": v.fillColor = color.withAlphaComponent(0.05)
            case "C": v.fillColor = color.withAlphaComponent(0.04)
            default: break
            }
            styleWidth(v, overlay: p)
            return v
        }
        return nil
    }
}

// MARK: - Keeps the visible aero symbols and shapes in sync with the map

@MainActor
final class AeroLayerManager {
    private var points: [String: AeroPointAnnotation] = [:]
    private var overlays: [String: MKOverlay] = [:]
    private var labelAnns: [String: AirspaceLabelAnnotation] = [:]

    func clear(_ map: MKMapView) {
        map.removeAnnotations(Array(points.values)); points = [:]
        map.removeAnnotations(Array(labelAnns.values)); labelAnns = [:]
        map.removeOverlays(Array(overlays.values)); overlays = [:]
    }

    /// Re-render visible symbols and re-stroke shapes when the zoom crosses a size step.
    private func applyScale(_ map: MKMapView) {
        guard map.bounds.width > 0, map.region.span.longitudeDelta > 0 else { return }
        let z = Foundation.log2(360 * Double(map.bounds.width) / 256 / map.region.span.longitudeDelta)
        let s = AeroSymbol.scale(forZoom: z)
        guard s != AeroSymbol.scale else { return }
        AeroSymbol.scale = s
        for a in map.annotations {
            if let v = map.view(for: a) { Self.apply(v, a) }
        }
        for o in map.overlays where o is AirspacePolygon || o is ArtccLine {
            if let r = map.renderer(for: o) as? MKOverlayPathRenderer {
                AeroColor.styleWidth(r, overlay: o)
                r.setNeedsDisplay()
            }
        }
    }

    func update(_ map: MKMapView, layer: ChartLayer?, routeIDs: Set<String>) {
        applyScale(map)
        let s = AeroLayerSettings.shared, store = AeroStore.shared
        guard let layer, s.active(on: layer), map.bounds.width > 0 else { clear(map); return }
        let r = map.region
        let span = r.span.longitudeDelta
        let pad = 0.2
        let minLat = r.center.latitude - r.span.latitudeDelta * (0.5 + pad), maxLat = r.center.latitude + r.span.latitudeDelta * (0.5 + pad)
        let minLon = r.center.longitude - span * (0.5 + pad), maxLon = r.center.longitude + span * (0.5 + pad)
        let inBox = { (c: CLLocationCoordinate2D) in c.latitude >= minLat && c.latitude <= maxLat && c.longitude >= minLon && c.longitude <= maxLon }

        // Points
        var want: [String: () -> AeroPointAnnotation] = [:]
        if s.airports, span < 5 {
            let showPrivate = s.privateAirports && span < 1.2
            let list = store.airports(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
                .filter { e in
                    guard !routeIDs.contains(e.id), let la = e.lat, let lo = e.lon, inBox(.init(latitude: la, longitude: lo)) else { return false }
                    if e.use != "PU" && !showPrivate { return false }
                    if e.site != "A" && span > 0.8 { return false }      // heliports etc. only close in
                    return true
                }
                .sorted { ($0.isTowered ? 0 : 1, $0.use == "PU" ? 0 : 1, $0.id) < ($1.isTowered ? 0 : 1, $1.use == "PU" ? 0 : 1, $1.id) }
                .prefix(300)
            for e in list {
                let k = "a|\(e.id)"
                want[k] = { AeroPointAnnotation(key: k, kind: .airport(e), coordinate: e.coordinate!) }
            }
        }
        if s.navaids, span < 10 {
            for n in store.navGrid.query(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon).prefix(250)
            where inBox(n.coordinate) && !routeIDs.contains(n.ident) {
                want[n.id] = { AeroPointAnnotation(key: n.id, kind: .navaid(n), coordinate: n.coordinate) }
            }
        }
        if s.fixes, span < 1.6 {
            let mask: Int
            switch layer {
            case .ifrHigh: mask = 2
            case .ifrLow: mask = 1 | 16 | (span < 0.5 ? 4 : 0)
            default: mask = 1 | 8 | (span < 0.4 ? 4 : 0)
            }
            for f in store.fixGrid.query(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
            where f.flags & mask != 0 && inBox(f.coordinate) && !routeIDs.contains(f.ident) {
                want[f.id] = { AeroPointAnnotation(key: f.id, kind: .fix(f), coordinate: f.coordinate) }
                if want.count > 700 { break }
            }
        }
        if s.userWaypoints {
            for w in UserWaypointStore.shared.waypoints where !routeIDs.contains(w.name) {
                let k = "u|\(w.id)"
                want[k] = { AeroPointAnnotation(key: k, kind: .user(w), coordinate: w.coordinate) }
            }
        }
        let stale = points.filter { want[$0.key] == nil }
        if !stale.isEmpty {
            map.removeAnnotations(Array(stale.values))
            for k in stale.keys { points[k] = nil }
        }
        var add: [AeroPointAnnotation] = []
        for (k, make) in want where points[k] == nil {
            let a = make(); points[k] = a; add.append(a)
        }
        if !add.isEmpty { map.addAnnotations(add) }

        // Shapes (labels are collected here and synced after)
        var wantO: [String: () -> MKOverlay] = [:]
        var labels: [String: () -> AirspaceLabelAnnotation] = [:]
        let view = MKMapRect(origin: MKMapPoint(.init(latitude: maxLat, longitude: minLon)),
                             size: MKMapSize(width: MKMapPoint(.init(latitude: maxLat, longitude: maxLon)).x - MKMapPoint(.init(latitude: maxLat, longitude: minLon)).x,
                                             height: MKMapPoint(.init(latitude: minLat, longitude: minLon)).y - MKMapPoint(.init(latitude: maxLat, longitude: minLon)).y))
        if span < 12 {
            for a in store.airspace where a.bbox.intersects(view) {
                let on: Bool
                switch a.cls {
                case "B": on = s.classB
                case "C": on = s.classC
                case "D": on = s.classD && span < 6
                default: on = s.classE && span < 3
                }
                guard on else { continue }
                let labelSpan: Double = a.cls == "B" || a.cls == "C" ? 2.5 : 1.2
                if span < labelSpan, let c = store.labelPoint(a), inBox(c) {
                    let k = "l|\(a.index)"
                    labels[k] = { AirspaceLabelAnnotation(key: k, space: a, coordinate: c) }
                }
                for (ri, ring) in a.rings.enumerated() {
                    let k = "s|\(a.index)|\(ri)"
                    wantO[k] = {
                        let p = AirspacePolygon(coordinates: ring, count: ring.count)
                        p.space = a
                        return p
                    }
                }
            }
        }
        if s.artcc {
            let alt = layer == .ifrHigh ? "HIGH" : "LOW"
            for b in store.artcc where b.type == "ARTCC" && b.altitude == alt && b.bbox.intersects(view) {
                wantO[b.id] = {
                    var cs = b.coords + [b.coords[0]]
                    let l = ArtccLine(coordinates: &cs, count: cs.count)
                    l.boundary = b
                    return l
                }
            }
        }
        let staleO = overlays.filter { wantO[$0.key] == nil }
        if !staleO.isEmpty {
            map.removeOverlays(Array(staleO.values))
            for k in staleO.keys { overlays[k] = nil }
        }
        let staleL = labelAnns.filter { labels[$0.key] == nil }
        if !staleL.isEmpty {
            map.removeAnnotations(Array(staleL.values))
            for k in staleL.keys { labelAnns[k] = nil }
        }
        var addL: [AirspaceLabelAnnotation] = []
        for (k, make) in labels where labelAnns[k] == nil { let a = make(); labelAnns[k] = a; addL.append(a) }
        if !addL.isEmpty { map.addAnnotations(addL) }

        let below = map.overlays.first { $0 is RoutePolyline }
        for (k, make) in wantO where overlays[k] == nil {
            let o = make()
            overlays[k] = o
            if let below { map.insertOverlay(o, below: below) } else { map.addOverlay(o, level: .aboveLabels) }
        }
    }

    static func view(for annotation: MKAnnotation, in map: MKMapView) -> MKAnnotationView? {
        let id: String
        switch annotation {
        case is AirspaceLabelAnnotation: id = "aslbl"
        case is RouteVertexAnnotation: id = "vertex"
        case is AeroPointAnnotation, is FocusAnnotation: id = "aero"
        case let w as WxAnnotation where w.item.kind == .metar: id = "metardot"
        default: return nil
        }
        let v = map.dequeueReusableAnnotationView(withIdentifier: id)
            ?? (id == "aslbl" || id == "metardot" ? MKAnnotationView(annotation: annotation, reuseIdentifier: id)
                                                  : AeroPointView(annotation: annotation, reuseIdentifier: id))
        v.annotation = annotation
        apply(v, annotation)
        return v
    }

    /// Image, label and priority for one of our annotations at the current symbol scale.
    static func apply(_ v: MKAnnotationView, _ annotation: MKAnnotation) {
        let s = AeroSymbol.scale
        if let l = annotation as? AirspaceLabelAnnotation {
            v.image = AirspaceLabelAnnotation.image(l.space)
            v.canShowCallout = false
            v.isEnabled = false          // taps go through to the map
            v.displayPriority = l.space.cls == "B" || l.space.cls == "C" ? MKFeatureDisplayPriority(rawValue: 450) : MKFeatureDisplayPriority(rawValue: 350)
            v.collisionMode = .rectangle
            return
        }
        if let w = annotation as? WxAnnotation, w.item.kind == .metar {
            v.image = AeroSymbol.categoryDot(w.item.color)
            v.canShowCallout = false
            v.centerOffset = CGPoint(x: -11 * s, y: -11 * s)
            v.displayPriority = .defaultHigh
            v.collisionMode = .none
            v.clusteringIdentifier = nil
            v.zPriority = .max
            return
        }
        guard let view = v as? AeroPointView else { return }
        if let f = annotation as? FocusAnnotation {
            view.configure(image: AeroSymbol.focused(f.entry), text: f.entry.icao.isEmpty ? f.entry.id : f.entry.icao,
                           priority: .required)
            view.zPriority = .defaultSelected
            return
        }
        if let r = annotation as? RouteVertexAnnotation {
            view.configure(image: AeroSymbol.vertex(), text: r.entry.icao.isEmpty || !r.entry.isAirport ? r.entry.id : r.entry.icao,
                           priority: .required, color: AeroColor.route)
            view.zPriority = .defaultSelected
            return
        }
        guard let a = annotation as? AeroPointAnnotation else { return }
        switch a.kind {
        case .airport(let e):
            view.configure(image: AeroSymbol.airport(e), text: a.label, priority: e.isTowered ? .defaultHigh : (e.use == "PU" ? MKFeatureDisplayPriority(rawValue: 600) : .defaultLow))
        case .navaid(let n):
            view.configure(image: AeroSymbol.navaid(n), text: n.ident, priority: .defaultHigh, color: n.isNDB ? AeroColor.ndb : AeroColor.cyan)
        case .fix(let f):
            view.configure(image: AeroSymbol.fix(f), text: f.ident, priority: MKFeatureDisplayPriority(rawValue: f.flags & 16 != 0 ? 500 : 300),
                           color: f.isVFR ? AeroColor.magenta : .white)
        case .user(let w):
            view.configure(image: AeroSymbol.user(), text: w.name, priority: .defaultHigh, color: .systemOrange)
        }
    }
}

// MARK: - Radial menu target

struct AeroTarget: Identifiable {
    let id = UUID()
    let entry: NASRIndexEntry
    let navaid: Navaid?
    let fix: Fix?
    let point: CGPoint
    let routeIndex: Int?

    var coordinate: CLLocationCoordinate2D { entry.coordinate ?? .init() }
    var isBarePoint: Bool { entry.site == "PT" }

    static func from(_ a: AeroPointAnnotation, point: CGPoint) -> AeroTarget {
        switch a.kind {
        case .navaid(let n): return AeroTarget(entry: .navaid(n), navaid: n, fix: nil, point: point, routeIndex: nil)
        case .fix(let f): return AeroTarget(entry: .fix(f), navaid: nil, fix: f, point: point, routeIndex: nil)
        default: return AeroTarget(entry: a.entry, navaid: nil, fix: nil, point: point, routeIndex: nil)
        }
    }
    @MainActor static func vertex(_ v: RouteVertexAnnotation, point: CGPoint) -> AeroTarget {
        let e = v.entry
        let n = e.site == "NAV" ? AeroStore.shared.navaid(e.id, near: e.coordinate) : nil
        let f = e.site == "FIX" ? AeroStore.shared.fix(e.id, near: e.coordinate) : nil
        return AeroTarget(entry: e, navaid: n, fix: f, point: point, routeIndex: v.index)
    }
    static func bare(_ c: CLLocationCoordinate2D, point: CGPoint) -> AeroTarget {
        let name = String(format: "%.3f%@ %.3f%@", abs(c.latitude), c.latitude >= 0 ? "N" : "S", abs(c.longitude), c.longitude >= 0 ? "E" : "W")
        return AeroTarget(entry: NASRIndexEntry(id: "PT", name: name, lat: c.latitude, lon: c.longitude, site: "PT"),
                          navaid: nil, fix: nil, point: point, routeIndex: nil)
    }
}

enum RadialAction { case direct, info, airspace, weather, route, waypoint }

struct RadialMenu: View {
    let target: AeroTarget
    let onAction: (RadialAction) -> Void
    @ObservedObject private var tracker = LocationTracker.shared
    @State private var category: String?

    private let outer: CGFloat = 112, inner: CGFloat = 44

    private struct Item: Identifiable {
        let action: RadialAction
        let icon: String
        let label: String?
        let enabled: Bool
        let start: Double, end: Double      // degrees clockwise from north
        var tint: Color = .white
        var image: UIImage? = nil
        var id: Int { Int(start) }
        var mid: Angle { .degrees((start + (end < start ? end + 360 : end)) / 2) }
    }

    /// Same layout as ForeFlight: D→ upper-left, info upper-right, airspace right,
    /// weather bottom, add-to-route lower-left, waypoint flag left.
    private var items: [Item] {
        let isAirport = target.entry.isAirport && !target.isBarePoint
        let inRoute = target.routeIndex != nil
        return [
            Item(action: .direct, icon: "", label: "D→", enabled: true, start: 298, end: 352),
            Item(action: .info, icon: isAirport ? "airplane.circle" : "info.circle", label: nil, enabled: !target.isBarePoint,
                 start: 352, end: 62, image: symbol),
            Item(action: .airspace, icon: "cylinder.split.1x2", label: nil, enabled: true, start: 62, end: 140),
            Item(action: .weather, icon: "", label: category ?? "WX", enabled: isAirport, start: 140, end: 220),
            Item(action: .route, icon: inRoute ? "minus.circle" : "point.3.connected.trianglepath.dotted", label: nil, enabled: true,
                 start: 220, end: 260, tint: Color(uiColor: AeroColor.magenta)),
            Item(action: .waypoint, icon: "flag", label: nil, enabled: target.entry.site != "USR", start: 260, end: 298)
        ]
    }

    private var symbol: UIImage? {
        if target.isBarePoint { return nil }
        if let n = target.navaid { return AeroSymbol.navaid(n) }
        if let f = target.fix { return AeroSymbol.fix(f) }
        if target.entry.site == "USR" { return AeroSymbol.user() }
        if target.entry.isAirport { return AeroSymbol.airport(target.entry) }
        return nil
    }

    var body: some View {
        ZStack {
            ForEach(items) { item in
                let s = Angle.degrees(item.start + 1), e = Angle.degrees((item.end < item.start ? item.end + 360 : item.end) - 1)
                let r = (inner + outer) / 2 + 4
                Button { onAction(item.action) } label: {
                    ZStack {
                        Sector(start: s, end: e, inner: inner, outer: outer).fill(Color.black.opacity(0.85))
                        Sector(start: s, end: e, inner: inner, outer: outer).stroke(Color.white.opacity(0.3), lineWidth: 1)
                        Group {
                            if item.action == .weather {
                                VStack(spacing: 2) {
                                    Text("WX").font(.caption2.weight(.heavy))
                                    Text(category ?? "—").font(.caption2.weight(.heavy))
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(categoryColor, in: Capsule())
                                }
                            } else if let img = item.image {
                                Image(uiImage: img).resizable().scaledToFit().frame(width: 30, height: 30)
                            } else if let label = item.label {
                                Text(label).font(.title3.weight(.heavy))
                            } else {
                                Image(systemName: item.icon).font(.system(size: 22, weight: .semibold)).foregroundStyle(item.tint)
                            }
                        }
                        .foregroundStyle(.white)
                        .opacity(item.enabled ? 1 : 0.3)
                        .offset(x: CGFloat(sin(item.mid.radians)) * r, y: -CGFloat(cos(item.mid.radians)) * r)
                    }
                    .contentShape(Sector(start: s, end: e, inner: inner, outer: outer))
                }
                .buttonStyle(.plain)
                .disabled(!item.enabled)
            }
            // Center: distance/bearing above, the symbol, ident below.
            ZStack {
                Circle().fill(Color(white: 0.92))
                Circle().stroke(Color.white, lineWidth: 2)
                Circle().fill(Color(white: 0.15)).padding(14)
                VStack(spacing: 0) {
                    if let sym = symbol { Image(uiImage: sym).resizable().scaledToFit().frame(width: 26, height: 26) }
                    Text(target.isBarePoint ? "POINT" : target.entry.id).font(.system(size: 10, weight: .heavy).monospaced())
                        .foregroundStyle(.white)
                }
                if let d = distanceText {
                    Text(d).font(.system(size: 9, weight: .heavy).monospacedDigit())
                        .foregroundStyle(.black)
                        .offset(y: -inner + 8)
                }
            }
            .frame(width: inner * 2 - 4, height: inner * 2 - 4)
        }
        .frame(width: outer * 2, height: outer * 2)
        .task(id: target.id) { await loadCategory() }
    }

    private var categoryColor: Color {
        switch category {
        case "VFR": return .green
        case "MVFR": return .blue
        case "IFR": return .red
        case "LIFR": return .purple
        default: return .clear
        }
    }

    private var distanceText: String? {
        guard let me = tracker.location?.coordinate else { return nil }
        let a = CLLocation(latitude: me.latitude, longitude: me.longitude)
        let b = CLLocation(latitude: target.coordinate.latitude, longitude: target.coordinate.longitude)
        let nm = a.distance(from: b) / 1852
        let from = NASRIndexEntry.gps(me), to = target.entry
        guard let tc = RouteMath.trueCourse(from, to) else { return nil }
        let mv = AeroStore.shared.magVar(near: target.coordinate) ?? 0
        let mc = (tc + Double(mv) + 360).truncatingRemainder(dividingBy: 360)
        return String(format: nm < 100 ? "%.1fNM %03.0f°" : "%.0fNM %03.0f°", nm, mc) + (mv == 0 ? "T" : "M")
    }

    private func loadCategory() async {
        guard target.entry.isAirport, !target.isBarePoint, NetGate.allows(.metar) else { return }
        if let m = try? await MetarService.fetch([NASRStore.metarID(target.entry)]).first {
            category = m.flightCategory
        }
    }
}

struct Sector: Shape {
    let start: Angle, end: Angle, inner: CGFloat, outer: CGFloat
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        // SwiftUI angles: 0 = east; ours: 0 = north, clockwise.
        let s = Angle.degrees(start.degrees - 90), e = Angle.degrees(end.degrees - 90)
        p.addArc(center: c, radius: outer, startAngle: s, endAngle: e, clockwise: false)
        p.addArc(center: c, radius: inner, startAngle: e, endAngle: s, clockwise: true)
        p.closeSubpath()
        return p
    }
}

extension UIColor { var swiftUI: Color { Color(uiColor: self) } }

// MARK: - Sheets

struct AirspaceAtPointView: View {
    let coordinate: CLLocationCoordinate2D
    let title: String
    @ObservedObject private var tfr = TFRStore.shared

    var body: some View {
        let spaces = AeroStore.shared.airspaces(at: coordinate)
        let centers = AeroStore.shared.centers(at: coordinate)
        let tfrs = tfr.tfrs.filter { t in t.polygons.contains { AeroStore.inside(coordinate, $0) } }
        List {
            Section {
                if spaces.isEmpty {
                    Text("Class E or G (no B, C or D airspace here)").foregroundStyle(.secondary)
                }
                ForEach(spaces) { s in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(s.title).font(.headline).foregroundStyle(Color(uiColor: AeroColor.airspace(s.cls)))
                            Spacer()
                            Text("\(s.lower) – \(s.upper)").font(.headline.monospacedDigit())
                        }
                        Text(s.name.capitalized).font(.subheadline)
                        if let h = s.hours, !h.isEmpty { Text(h).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            } header: { Text("Class airspace (floor – ceiling, ft MSL)") }
            if !tfrs.isEmpty {
                Section("TFRs") {
                    ForEach(tfrs) { t in Text("\(t.id) · \(t.type.capitalized)").font(.subheadline) }
                }
            }
            Section("ARTCC") {
                if centers.isEmpty { Text("None found").foregroundStyle(.secondary) }
                ForEach(centers) { c in
                    HStack { Text("\(c.ident) – \(c.name.capitalized)"); Spacer(); Text(c.altitude.capitalized + " " + c.type).foregroundStyle(.secondary) }
                }
            }
            Section {
                Text(String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude)).font(.caption.monospaced())
            } footer: {
                Text("From the FAA NASR class airspace shapefile and ARTCC boundaries (cycle \(AeroStore.shared.meta?.effective ?? "?")), simplified to within ~5 m. Not for navigation; check the chart.")
            }
        }
        .navigationTitle("Airspace · \(title)")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AeroInfoView: View {
    let target: AeroTarget
    var body: some View {
        List {
            if let n = target.navaid {
                Section(n.type) {
                    row("Ident", n.ident)
                    row("Name", n.name.capitalized)
                    if !n.freqText.isEmpty { row("Frequency", n.freqText) }
                    if !n.chan.isEmpty { row("Channel", n.chan) }
                    if let e = n.elev { row("Elevation", "\(Int(e)) ft") }
                    if let v = n.magVar { row("Mag variation", "\(abs(v))°\(v >= 0 ? "W" : "E")") }
                    if !n.ndbClass.isEmpty { row("Class", n.ndbClass) }
                    row("Status", n.status.capitalized)
                    if !n.artcc.isEmpty { row("ARTCC", n.artcc) }
                }
            } else if let f = target.fix {
                Section(f.isVFR ? "VFR waypoint" : "Fix") {
                    row("Ident", f.ident)
                    row("Charted on", f.usage)
                    if let m = f.mra, m > 0 { row("Min reception alt", "\(m) ft") }
                }
            } else {
                Section(target.entry.name) {
                    row("Name", target.entry.id)
                }
            }
            Section {
                row("Position", String(format: "%.5f, %.5f", target.coordinate.latitude, target.coordinate.longitude))
            }
        }
        .navigationTitle(target.entry.id)
        .navigationBarTitleDisplayMode(.inline)
    }
    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
    }
}

struct StationWxView: View {
    let entry: NASRIndexEntry
    @State private var metars: [Metar] = []
    @State private var taf: String?
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        List {
            if loading { ProgressView() }
            if let error { Text(error).foregroundStyle(.secondary) }
            ForEach(metars, id: \.icaoId) { MetarRow(metar: $0) }
            if let taf, !taf.isEmpty {
                Section("TAF") { Text(taf).font(.caption.monospaced()) }
            }
        }
        .navigationTitle("Weather · \(NASRStore.metarID(entry))")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let id = NASRStore.metarID(entry)
            do {
                metars = try await MetarService.fetch([id])
                if metars.isEmpty { error = "\(id) doesn't report METARs." }
            } catch { self.error = error.localizedDescription }
            if NetGate.allows(.metar), let url = URL(string: "https://aviationweather.gov/api/data/taf?ids=\(id)&format=raw"),
               let (d, r) = try? await URLSession.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200 {
                taf = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            loading = false
        }
    }
}

// MARK: - Route editor (Route tab and map)

struct RouteEditorView: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var aero = AeroStore.shared
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var near: CLLocationCoordinate2D? { app.route.last?.coordinate ?? LocationTracker.shared.location?.coordinate }

    var body: some View {
        List {
            if app.route.count >= 2 {
                Section {
                    Text(app.route.map(\.id).joined(separator: " ")).font(.subheadline.monospaced())
                    Text(RouteMath.summary(app.route)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let dep = app.route.first {
                Section("Departure") { row(dep, index: 0) }
            }
            Section {
                ForEach(Array(enroute.enumerated()), id: \.offset) { i, e in row(e, index: i + 1) }
                    .onMove { from, to in
                        var mid = enroute
                        mid.move(fromOffsets: from, toOffset: to)
                        app.route = [app.route.first!] + mid + [app.route.last!]
                    }
                    .onDelete { set in
                        var mid = enroute
                        mid.remove(atOffsets: set)
                        app.route = [app.route.first!] + mid + [app.route.last!]
                    }
                HStack {
                    Image(systemName: "plus.circle.fill").foregroundStyle(.green)
                    TextField(app.route.isEmpty ? "Add departure (airport, navaid, fix)" : "Add enroute waypoint", text: $query)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onSubmit { if let e = aero.resolveAny(query, near: near) { add(e) } }
                }
                ForEach(Array(aero.search(query, near: near).prefix(20).enumerated()), id: \.offset) { _, e in
                    Button { add(e) } label: {
                        HStack {
                            Image(systemName: e.kindIcon).foregroundStyle(e.isAirport ? .blue : Color(uiColor: AeroColor.cyan))
                            Text(e.id).font(.body.monospaced().bold())
                            Text(e.name.capitalized).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            } header: { Text("Enroute") }
            if app.route.count >= 2, let dest = app.route.last {
                Section("Destination") { row(dest, index: app.route.count - 1) }
            }
            if !app.route.isEmpty {
                Section {
                    Button("Reverse route") { app.route.reverse() }
                    Button("Show on map") { app.showRouteOnMap(); dismiss() }
                    Button("Clear route", role: .destructive) { app.route = [] }
                }
            }
        }
        .navigationTitle(app.route.count >= 2 ? "\(app.route.first!.id) → \(app.route.last!.id)" : "Route")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
    }

    private var enroute: [NASRIndexEntry] { app.route.count > 2 ? Array(app.route[1..<(app.route.count - 1)]) : [] }

    private func add(_ e: NASRIndexEntry) {
        query = ""
        if app.route.count < 2 { app.route.append(e) } else { app.route.insert(e, at: app.route.count - 1) }
    }

    private func row(_ e: NASRIndexEntry, index: Int) -> some View {
        HStack {
            Image(systemName: e.kindIcon).foregroundStyle(e.isAirport ? .blue : Color(uiColor: AeroColor.cyan)).frame(width: 26)
            VStack(alignment: .leading) {
                Text(e.id).font(.body.monospaced().bold())
                Text(e.name.capitalized).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if index > 0, index < app.route.count, let d = RouteMath.distanceNM(app.route[index - 1], e) {
                Text("\(Int(d.rounded())) nm").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .swipeActions {
            Button("Remove", role: .destructive) { if index < app.route.count { app.route.remove(at: index) } }
        }
    }
}

// MARK: - Map panel section

struct AeroPanelSection: View {
    let layer: ChartLayer
    @ObservedObject private var s = AeroLayerSettings.shared
    @ObservedObject private var aero = AeroStore.shared
    @Binding var expanded: Bool

    var body: some View {
        PanelSection(title: "Map data", summary: s.active(on: layer) ? s.summary : "Off on this chart", expanded: $expanded) {
            if aero.meta == nil {
                if aero.loading { ProgressView().controlSize(.small) }
                Button("Download navaids & airspace (2.3 MB)") { Task { await aero.download() } }.font(.subheadline)
                if let st = aero.status { Text(st).font(.caption2).foregroundStyle(.secondary) }
            }
            Group {
                Toggle(isOn: $s.airports) { Label("Airports", systemImage: "airplane.circle") }
                if s.airports { Toggle("Private airports", isOn: $s.privateAirports).padding(.leading, 20) }
                Toggle(isOn: $s.navaids) { Label("Navaids", systemImage: "hexagon") }
                Toggle(isOn: $s.fixes) { Label("Fixes", systemImage: "triangle") }
                Toggle(isOn: $s.userWaypoints) { Label("My waypoints", systemImage: "flag") }
                Toggle(isOn: $s.artcc) { Label("ARTCC boundaries", systemImage: "square.dashed") }
                Toggle(isOn: $s.classB) { Label("Class B", systemImage: "circle.circle") }
                Toggle(isOn: $s.classC) { Label("Class C", systemImage: "circle.circle") }
                Toggle(isOn: $s.classD) { Label("Class D", systemImage: "circle.dashed") }
                Toggle(isOn: $s.classE) { Label("Class E surface", systemImage: "circle.dotted") }
                Toggle(isOn: $s.onCharts) { Label("Also on VFR/TAC/Topo", systemImage: "map") }
            }
            .font(.subheadline)
            .tint(Color(uiColor: AeroColor.route))
            Text("Tap a symbol for the menu. Long-press the map for a point menu; long-press and drag the cyan route to insert or move a waypoint.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

// MARK: - About section

struct AeroDataSection: View {
    @ObservedObject private var aero = AeroStore.shared
    @ObservedObject private var wpts = UserWaypointStore.shared

    var body: some View {
        Section {
            if let m = aero.meta {
                row("Effective", m.effective)
                if let e = aero.expires {
                    HStack {
                        Text("Expires")
                        Spacer()
                        Text(e.formatted(date: .abbreviated, time: .omitted) + (aero.isExpired ? " · EXPIRED" : ""))
                            .foregroundStyle(aero.isExpired ? .red : .secondary)
                    }
                }
                row("Navaids", "\(aero.navaids.count)")
                row("Fixes", "\(aero.fixes.count)")
                row("Class B/C/D/E areas", "\(aero.airspace.count)")
                if let src = m.airspaceSource { row("Airspace source", src.replacingOccurrences(of: "NASR class_airspace_shape_files", with: "NASR shapefile")) }
                row("ARTCC boundaries", "\(aero.artcc.count)")
                row("On phone", ByteCountFormatter.string(fromByteCount: Int64(aero.bytesOnPhone), countStyle: .file))
            } else {
                Text("Not downloaded").foregroundStyle(.secondary)
            }
            if let s = aero.status { Text(s).font(.caption).foregroundStyle(.secondary) }
            Button(aero.meta == nil ? "Download (2.3 MB)" : "Re-pull") { Task { await aero.download() } }
                .disabled(aero.loading)
            if aero.meta != nil { Button("Delete", role: .destructive) { aero.delete() } }
            if !wpts.waypoints.isEmpty {
                NavigationLink("My waypoints (\(wpts.waypoints.count))") { UserWaypointsView() }
            }
        } header: {
            Text("Navaids, fixes & airspace")
        } footer: {
            Text("FAA NASR 28-day subscription: navaids, fixes, ARTCC boundaries and the class B/C/D/E airspace shapefile (simplified to within ~5 m). Updates automatically when a new cycle is published.")
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary) }
    }
}

struct UserWaypointsView: View {
    @ObservedObject private var wpts = UserWaypointStore.shared
    var body: some View {
        List {
            ForEach(wpts.waypoints) { w in
                VStack(alignment: .leading) {
                    Text(w.name).font(.body.monospaced().bold())
                    Text(String(format: "%.4f, %.4f", w.lat, w.lon)).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            .onDelete { wpts.waypoints.remove(atOffsets: $0) }
        }
        .navigationTitle("My waypoints")
        .toolbar { EditButton() }
    }
}
