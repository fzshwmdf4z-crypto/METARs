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
    @Published var classE5 = b("aeroClassE5", false) { didSet { save("aeroClassE5", classE5) } }
    @Published var restricted = b("aeroRestricted", true) { didSet { save("aeroRestricted", restricted) } }
    @Published var moa = b("aeroMOA", true) { didSet { save("aeroMOA", moa) } }
    @Published var warning = b("aeroWarning", true) { didSet { save("aeroWarning", warning) } }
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
        if restricted || moa || warning { s.append("SUA") }
        return s.isEmpty ? "Off" : s.joined(separator: " ")
    }
}

// MARK: - Colors

enum AeroColor {
    static let cyan = UIColor(red: 0.15, green: 0.85, blue: 0.95, alpha: 1)
    static let magenta = UIColor(red: 0.93, green: 0.10, blue: 0.85, alpha: 1)
    static let towered = UIColor(red: 0.35, green: 0.75, blue: 1.00, alpha: 1)
    static let ndb = UIColor(red: 0.80, green: 0.50, blue: 0.95, alpha: 1)
    /// Off-white over satellite/street imagery; magenta over VFR/TAC/Topo/IFR charts (high contrast on both).
    static var route: UIColor { RouteColors.color(for: RouteLine.layer) }
    static var routeEdge: UIColor { RouteColors.edge(for: route) }
    static let artcc = UIColor(red: 0.55, green: 0.85, blue: 0.75, alpha: 1)
    static let classB = UIColor(red: 0.45, green: 0.78, blue: 1.00, alpha: 1)    // light blue, solid
    static let classC = UIColor(red: 0.93, green: 0.10, blue: 0.85, alpha: 1)    // magenta, solid
    static let classD = UIColor(red: 1.00, green: 0.88, blue: 0.20, alpha: 1)    // yellow, dashed
    static let classE = UIColor(red: 0.93, green: 0.10, blue: 0.85, alpha: 0.8)  // magenta, dotted

    static func special(_ type: String) -> UIColor {
        switch type {
        case "P", "D": return UIColor(red: 1.0, green: 0.15, blue: 0.15, alpha: 1)
        case "R": return UIColor(red: 1.0, green: 0.40, blue: 0.20, alpha: 1)
        case "W": return UIColor(red: 1.0, green: 0.62, blue: 0.10, alpha: 1)
        case "A": return UIColor(red: 1.0, green: 0.85, blue: 0.25, alpha: 1)
        default: return UIColor(red: 0.72, green: 0.45, blue: 1.0, alpha: 1)    // MOA
        }
    }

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
            return image("apt2-\(letter)-\(towered)", size: 23) { _, r in
                let disc = UIBezierPath(ovalIn: r.insetBy(dx: 1.5, dy: 1.5))
                color.setFill(); disc.fill()
                UIColor.black.withAlphaComponent(0.6).setStroke(); disc.lineWidth = 1; disc.stroke()
                let ring = UIBezierPath(ovalIn: r.insetBy(dx: 4, dy: 4))
                UIColor.white.setStroke(); ring.lineWidth = 1.6; ring.stroke()
                let s = NSAttributedString(string: letter, attributes: [.font: UIFont.systemFont(ofSize: 9, weight: .black), .foregroundColor: UIColor.white])
                let sz = s.size()
                s.draw(at: CGPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2))
            }
        }
        let hdgs = (e.runwayHeadings ?? []).prefix(4).map { (($0 + 5) / 10 * 10) % 180 }
        return image("apt2-\(towered)-\(hdgs.map(String.init).joined(separator: ","))", size: 27) { g, r in
            let c = CGPoint(x: r.midX, y: r.midY)
            // Badge: circle plus four square lugs on the diagonals.
            // Badge 15% larger than before; the runway bars below keep their size.
            let badge = UIBezierPath(arcCenter: c, radius: 8.6, startAngle: 0, endAngle: .pi * 2, clockwise: true)
            for k in 0..<4 {
                let ang = CGFloat(k) * .pi / 2 + .pi / 4
                let lug = UIBezierPath(roundedRect: CGRect(x: -3, y: -3, width: 6, height: 6), cornerRadius: 1.1)
                lug.apply(CGAffineTransform(rotationAngle: ang))
                lug.apply(CGAffineTransform(translationX: c.x + 8.7 * cos(ang), y: c.y + 8.7 * sin(ang)))
                badge.append(lug)
            }
            g.setShadow(offset: .zero, blur: 1.5, color: UIColor.black.withAlphaComponent(0.8).cgColor)
            color.setFill(); badge.fill()
            g.setShadow(offset: .zero, blur: 0, color: nil)
            // One white bar per runway (up to 4, true headings, north-up). Parallel runways sit side by side.
            UIColor.white.setFill()
            if hdgs.isEmpty {
                UIBezierPath(ovalIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5)).fill()
            }
            var groups: [Int: Int] = [:]
            for h in hdgs { groups[h, default: 0] += 1 }
            let thin = hdgs.count > 2
            for (h, n) in groups {
                let w: CGFloat = thin || n > 1 ? 2.2 : 3.0
                for k in 0..<n {
                    let off = (CGFloat(k) - CGFloat(n - 1) / 2) * 3.4
                    let bar = UIBezierPath(roundedRect: CGRect(x: off - w / 2, y: -6.5, width: w, height: 13), cornerRadius: 0.8)
                    bar.apply(CGAffineTransform(rotationAngle: CGFloat(h) * .pi / 180))
                    bar.apply(CGAffineTransform(translationX: c.x, y: c.y))
                    bar.fill()
                }
            }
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

    /// The point's own symbol with an open ring around it (route membership), nothing covering it.
    @MainActor static func routeMark(_ e: NASRIndexEntry) -> UIImage {
        let base: UIImage?
        switch e.site {
        case "NAV": base = AeroStore.shared.navaid(e.id, near: e.coordinate).map(navaid)
        case "FIX": base = AeroStore.shared.fix(e.id, near: e.coordinate).map(fix)
        case "USR": base = user()
        case "GPS", "PT": base = nil
        default: base = airport(e)
        }
        let key = "rte\(RouteLine.styleKey)-\(e.site)-\(e.id)-\(e.isTowered)-\((e.runwayHeadings ?? []).map(String.init).joined(separator: ","))"
        return image(key, size: 38) { _, r in
            let c = CGPoint(x: r.midX, y: r.midY)
            if let base {
                let w = base.size.width / scale, h = base.size.height / scale
                base.draw(in: CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h))
            } else {
                AeroColor.route.setFill()
                UIBezierPath(ovalIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)).fill()
            }
            let ring = UIBezierPath(arcCenter: c, radius: 16.5, startAngle: 0, endAngle: .pi * 2, clockwise: true)
            AeroColor.routeEdge.withAlphaComponent(0.8).setStroke(); ring.lineWidth = 4.5; ring.stroke()
            AeroColor.route.setStroke(); ring.lineWidth = 2.5; ring.stroke()
        }
    }

    static func vertex() -> UIImage {
        image("vertex", size: 16) { _, r in
            let p = UIBezierPath(ovalIn: r.insetBy(dx: 2, dy: 2))
            AeroColor.route.setFill(); p.fill()
            AeroColor.routeEdge.setStroke(); p.lineWidth = 2.5; p.stroke()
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

    /// Chart style: MSL in hundreds of feet ("70"), flight levels as is ("FL180"), AGL spelled out ("500 AGL").
    static func hundreds(_ v: String) -> String {
        let u = v.uppercased()
        if u.contains("SFC") { return "SFC" }
        if u.hasPrefix("FL") || u.hasPrefix("UNL") { return u }
        guard let n = Int(u.filter(\.isNumber)) else { return v }
        if u.contains("AGL") { return "\(n) AGL" }
        return "\(n / 100)"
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

final class SpecialPolygon: MKPolygon { var space: SpecialAirspace? }

/// Name and altitudes of a prohibited/restricted/warning/alert area or MOA.
final class SpecialLabelAnnotation: NSObject, MKAnnotation {
    let key: String
    /// Areas sharing one outline (e.g. a restricted area's low and high parts) get one stacked label.
    let spaces: [SpecialAirspace]
    let coordinate: CLLocationCoordinate2D
    init(key: String, spaces: [SpecialAirspace], coordinate: CLLocationCoordinate2D) {
        self.key = key; self.spaces = spaces; self.coordinate = coordinate
    }

    static func name(_ s: SpecialAirspace) -> String {
        // Always say what it is: "TUPPER SOUTH MOA", "R-5201 RESTRICTED".
        let upperName = s.name.uppercased()
        let typeWord = s.typeName.uppercased()
        return upperName.contains(typeWord) || (s.type == "MOA" && upperName.hasSuffix("MOA")) ? upperName : "\(upperName) \(typeWord)"
    }

    /// One block per area, stacked top (highest) to bottom: name, then ceiling over floor.
    static func image(_ list: [SpecialAirspace]) -> UIImage {
        let nameFont = UIFont.systemFont(ofSize: 10, weight: .heavy)
        let altFont = UIFont.systemFont(ofSize: 13, weight: .heavy)
        let blocks = list.map { s -> (String, String, String, UIColor) in
            (name(s), AirspaceLabelAnnotation.hundreds(s.upper), AirspaceLabelAnnotation.hundreds(s.lower), AeroColor.special(s.type))
        }
        let blockH = nameFont.lineHeight + altFont.lineHeight * 2 + 6
        let w = blocks.map { b in
            max((b.0 as NSString).size(withAttributes: [.font: nameFont]).width,
                (b.1 as NSString).size(withAttributes: [.font: altFont]).width,
                (b.2 as NSString).size(withAttributes: [.font: altFont]).width)
        }.max().map { $0 + 8 } ?? 56
        let side = max(max(w, 56), blockH * CGFloat(blocks.count) + 4)
        let key = "sua3-" + blocks.map { "\($0.0)|\($0.1)|\($0.2)" }.joined(separator: "/")
        return AeroSymbol.image(key, size: side) { g, r in
            g.setShadow(offset: .zero, blur: 2, color: UIColor.black.cgColor)
            var y = r.midY - blockH * CGFloat(blocks.count) / 2
            for (nm, top, bottom, color) in blocks {
                let na = NSAttributedString(string: nm, attributes: [.font: nameFont, .foregroundColor: color])
                let ta = NSAttributedString(string: top, attributes: [.font: altFont, .foregroundColor: color])
                let ba = NSAttributedString(string: bottom, attributes: [.font: altFont, .foregroundColor: color])
                na.draw(at: CGPoint(x: r.midX - na.size().width / 2, y: y))
                let mid = y + na.size().height + 2 + ta.size().height
                ta.draw(at: CGPoint(x: r.midX - ta.size().width / 2, y: mid - ta.size().height - 1))
                ba.draw(at: CGPoint(x: r.midX - ba.size().width / 2, y: mid + 1))
                let lw = max(ta.size().width, ba.size().width) + 4
                color.setFill()
                UIBezierPath(rect: CGRect(x: r.midX - lw / 2, y: mid - 0.8, width: lw, height: 1.6)).fill()
                y += blockH
            }
        }
    }
}

/// The drawn route. MKGeodesicPolyline's initializer returns its own class (not a subclass), so the
/// route line is tracked by identity in `current` rather than by type.
enum RouteLine {
    static weak var current: MKPolyline?
    static func isRoute(_ o: MKOverlay) -> Bool { current != nil && (o as AnyObject) === current }
}
final class RubberBandLine: MKPolyline {}
final class ArtccLine: MKPolyline { var boundary: ArtccBoundary? }
final class AirspacePolygon: MKPolygon { var space: ClassAirspace? }

extension AeroColor {
    /// Line width and dashes for airspace/ARTCC at the current zoom (up to 2× when zoomed in).
    static func styleWidth(_ v: MKOverlayPathRenderer, overlay: MKOverlay) {
        let s = AeroSymbol.scale
        var w: CGFloat = 1.5, dash: [CGFloat]? = nil
        if overlay is ArtccLine { w = 2.5; dash = [14, 4, 2, 4] }
        else if let p = overlay as? SpecialPolygon, let sp = p.space {
            switch sp.type {
            case "P", "R", "D": w = 2
            case "MOA": w = 1.8; dash = [10, 5]
            default: w = 1.8; dash = [4, 4]
            }
        }
        else if let p = overlay as? AirspacePolygon, let sp = p.space {
            switch sp.cls {
            case "B", "C": w = 2.5
            case "D": w = 2; dash = [7, 5]
            default:
                w = sp.isE5 ? 1.2 : 1.5
                dash = sp.isE5 ? [1, 5] : [2, 4]
            }
        }
        v.lineWidth = w * s
        v.lineDashPattern = dash?.map { NSNumber(value: Double($0 * s)) }
    }

    static func renderer(for overlay: MKOverlay) -> MKOverlayRenderer? {
        if RouteLine.isRoute(overlay), let r = overlay as? MKPolyline {
            let v = CasedPolylineRenderer(polyline: r)
            v.strokeColor = AeroColor.route
            v.casingColor = AeroColor.routeEdge
            v.casingExtra = RouteLine.onChart ? 3 : 2
            v.lineWidth = 4
            return v
        }
        if let g = overlay as? GlidePolygon {
            let v = MKPolygonRenderer(polygon: g)
            v.strokeColor = UIColor.systemOrange
            v.fillColor = UIColor.systemOrange.withAlphaComponent(0.08)
            v.lineWidth = 3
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
        if let p = overlay as? SpecialPolygon, let s = p.space {
            let v = MKPolygonRenderer(polygon: p)
            let color = AeroColor.special(s.type)
            v.strokeColor = color
            v.fillColor = color.withAlphaComponent(s.type == "P" ? 0.14 : s.type == "R" ? 0.09 : 0.05)
            styleWidth(v, overlay: p)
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
    private var suaAnns: [String: SpecialLabelAnnotation] = [:]

    func clear(_ map: MKMapView) {
        map.removeAnnotations(Array(points.values)); points = [:]
        map.removeAnnotations(Array(labelAnns.values)); labelAnns = [:]
        map.removeAnnotations(Array(suaAnns.values)); suaAnns = [:]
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
        for o in map.overlays where o is AirspacePolygon || o is ArtccLine || o is SpecialPolygon {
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
        var airportSpots: [CLLocationCoordinate2D] = []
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
                if e.use == "PU", let c = e.coordinate { airportSpots.append(c) }
            }
        }
        // Airports win over on-field navaids (ALB, BOS…): the navaid is reachable from the airport's menu.
        if let f = AppState.shared.focus?.coordinate { airportSpots.append(f) }
        func onField(_ c: CLLocationCoordinate2D) -> Bool {
            airportSpots.contains { abs($0.latitude - c.latitude) < 0.016 && abs($0.longitude - c.longitude) < 0.016 / max(cos(c.latitude * .pi / 180), 0.3) }
        }
        if s.navaids, span < 10 {
            for n in store.navGrid.query(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon).prefix(250)
            where inBox(n.coordinate) && !routeIDs.contains(n.ident) && !onField(n.coordinate) {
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
        var suaLabels: [String: () -> SpecialLabelAnnotation] = [:]
        var suaSpots: [String: (CLLocationCoordinate2D, [SpecialAirspace])] = [:]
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
                default: on = a.isE5 ? (s.classE5 && span < 2.5) : (s.classE && span < 3)
                }
                guard on else { continue }
                let labelSpan: Double = a.cls == "B" || a.cls == "C" ? 2.5 : a.cls == "D" ? 2 : 0
                if span < labelSpan {
                    for (li, c) in store.labelPoints(a).enumerated() where inBox(c) {
                        let k = "l|\(a.index)|\(li)"
                        labels[k] = { AirspaceLabelAnnotation(key: k, space: a, coordinate: c) }
                    }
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
        if span < 14 {
            for a in store.special where a.bbox.intersects(view) {
                let on: Bool
                switch a.type {
                case "P", "R", "D": on = s.restricted
                case "MOA": on = s.moa
                default: on = s.warning
                }
                guard on else { continue }
                for (ri, ring) in a.rings.enumerated() {
                    let k = "u|\(a.index)|\(ri)"
                    wantO[k] = {
                        let p = SpecialPolygon(coordinates: ring, count: ring.count)
                        p.space = a
                        return p
                    }
                }
                if span < 3 {
                    for c in store.labelPoints(a) where inBox(c) {
                        // Same spot (≈100 m) → same label; identical name/altitudes listed once.
                        let spot = String(format: "%.3f,%.3f", c.latitude, c.longitude)
                        var entry = suaSpots[spot] ?? (c, [])
                        if !entry.1.contains(where: { $0.name == a.name && $0.upper == a.upper && $0.lower == a.lower }) { entry.1.append(a) }
                        suaSpots[spot] = entry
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
        for (spot, v) in suaSpots {
            let list = v.1.sorted { (Int($0.upper.filter(\.isNumber)) ?? 0, $0.name) > (Int($1.upper.filter(\.isNumber)) ?? 0, $1.name) }
            let k = "ul|\(spot)|" + list.map { String($0.index) }.joined(separator: ",")
            suaLabels[k] = { SpecialLabelAnnotation(key: k, spaces: list, coordinate: v.0) }
        }
        let staleS = suaAnns.filter { suaLabels[$0.key] == nil }
        if !staleS.isEmpty {
            map.removeAnnotations(Array(staleS.values))
            for k in staleS.keys { suaAnns[k] = nil }
        }
        var addS: [SpecialLabelAnnotation] = []
        for (k, make) in suaLabels where suaAnns[k] == nil { let a = make(); suaAnns[k] = a; addS.append(a) }
        if !addS.isEmpty { map.addAnnotations(addS) }

        let below = map.overlays.first { RouteLine.isRoute($0) }
        for (k, make) in wantO where overlays[k] == nil {
            let o = make()
            overlays[k] = o
            if let below { map.insertOverlay(o, below: below) } else { map.addOverlay(o, level: .aboveLabels) }
        }
    }

    static func view(for annotation: MKAnnotation, in map: MKMapView) -> MKAnnotationView? {
        let id: String
        switch annotation {
        case is AirspaceLabelAnnotation, is SpecialLabelAnnotation: id = "aslbl"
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
            v.isEnabled = true           // tap for details
            v.displayPriority = .required        // every section keeps its floor/ceiling
            v.collisionMode = .none
            v.centerOffset = .zero
            return
        }
        if let l = annotation as? SpecialLabelAnnotation {
            v.image = SpecialLabelAnnotation.image(l.spaces)
            v.canShowCallout = false
            v.isEnabled = true
            v.displayPriority = .required        // floor and ceiling always visible
            v.collisionMode = .none
            v.centerOffset = .zero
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
            view.configure(image: AeroSymbol.routeMark(r.entry), text: r.entry.icao.isEmpty || !r.entry.isAirport ? r.entry.id : r.entry.icao,
                           priority: .required, color: AeroColor.route)
            view.zPriority = .defaultSelected
            return
        }
        guard let a = annotation as? AeroPointAnnotation else { return }
        switch a.kind {
        case .airport(let e):
            view.configure(image: AeroSymbol.airport(e), text: a.label, priority: e.isTowered ? MKFeatureDisplayPriority(rawValue: 900) : (e.use == "PU" ? MKFeatureDisplayPriority(rawValue: 700) : .defaultLow))
            view.zPriority = MKAnnotationViewZPriority(rawValue: 600)
        case .navaid(let n):
            view.configure(image: AeroSymbol.navaid(n), text: n.ident, priority: MKFeatureDisplayPriority(rawValue: 650), color: n.isNDB ? AeroColor.ndb : AeroColor.cyan)
            view.zPriority = MKAnnotationViewZPriority(rawValue: 400)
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
    var onSwitch: (AeroTarget) -> Void = { _ in }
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

    private var nearby: [AeroTarget] {
        let c = target.coordinate, store = AeroStore.shared
        let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
        func close(_ p: CLLocationCoordinate2D) -> Bool { here.distance(from: CLLocation(latitude: p.latitude, longitude: p.longitude)) < 2800 }
        var out: [AeroTarget] = []
        for n in store.navGrid.query(minLat: c.latitude - 0.05, maxLat: c.latitude + 0.05, minLon: c.longitude - 0.07, maxLon: c.longitude + 0.07)
        where close(n.coordinate) && n.id != target.navaid?.id {
            out.append(AeroTarget(entry: .navaid(n), navaid: n, fix: nil, point: target.point, routeIndex: nil))
        }
        if !target.entry.isAirport || target.navaid != nil || target.isBarePoint {
            for e in store.airports(minLat: c.latitude - 0.05, maxLat: c.latitude + 0.05, minLon: c.longitude - 0.07, maxLon: c.longitude + 0.07)
            where e.use == "PU" && e.coordinate.map(close) == true && e.id != target.entry.id {
                out.append(AeroTarget(entry: e, navaid: nil, fix: nil, point: target.point, routeIndex: nil))
            }
        }
        return Array(out.prefix(3))
    }

    static func symbol(for t: AeroTarget) -> UIImage? {
        if let n = t.navaid { return AeroSymbol.navaid(n) }
        if t.entry.isAirport { return AeroSymbol.airport(t.entry) }
        return nil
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
                    // Follows the white ring (outer radius inner-2, dark disc radius inner-16): centred on its midline.
                    ArcText(text: d, radius: inner - 9, fontSize: 8.5)
                }
            }
            .frame(width: inner * 2 - 4, height: inner * 2 - 4)

            // Other things at the same spot (e.g. the VORTAC on an airport): tap to switch the menu.
            if !nearby.isEmpty {
                HStack(spacing: 6) {
                    ForEach(nearby) { t in
                        Button { onSwitch(t) } label: {
                            HStack(spacing: 4) {
                                if let img = Self.symbol(for: t) { Image(uiImage: img).resizable().scaledToFit().frame(width: 16, height: 16) }
                                Text(t.navaid.map { "\($0.ident) \($0.type)" } ?? t.entry.id).font(.caption.weight(.bold))
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Color.black.opacity(0.85), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.4)))
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .offset(y: outer + 18)
            }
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

/// Text laid along the top of a circle, each character rotated to the arc, centred at 12 o'clock.
struct ArcText: View {
    let text: String
    let radius: CGFloat
    var fontSize: CGFloat = 8.5

    private var font: UIFont { .monospacedDigitSystemFont(ofSize: fontSize, weight: .heavy) }

    /// Angle (radians) taken by each character at this radius, plus small letter spacing.
    private var glyphs: [(Character, CGFloat)] {
        text.map { ch in
            let w = (String(ch) as NSString).size(withAttributes: [.font: font]).width + 0.4
            return (ch, w / radius)
        }
    }

    var body: some View {
        let g = glyphs
        let total = g.reduce(0) { $0 + $1.1 }
        // If it would wrap past the sides, the caller's text is too long; clamp to the top 200°.
        let scale: CGFloat = total > .pi * 1.1 ? (.pi * 1.1) / total : 1
        ZStack {
            ForEach(Array(g.enumerated()), id: \.offset) { i, item in
                let before = g.prefix(i).reduce(0) { $0 + $1.1 } * scale
                let angle = -total * scale / 2 + before + item.1 * scale / 2
                Text(String(item.0))
                    .font(Font(font))
                    .foregroundStyle(.black)
                    .rotationEffect(.radians(Double(angle)))
                    .offset(x: sin(angle) * radius, y: -cos(angle) * radius)
            }
        }
        .allowsHitTesting(false)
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

/// Something tapped on the map: a label or a boundary line.
enum AirspaceItem: Identifiable {
    case cls(ClassAirspace), sua(SpecialAirspace), artcc(ArtccBoundary)
    var id: String {
        switch self {
        case .cls(let a): return "c\(a.index)"
        case .sua(let a): return "s\(a.index)"
        case .artcc(let a): return a.id
        }
    }
}

/// The controlling center's nearest radio sites and frequencies, so nobody has to look them up.
struct CenterContactRows: View {
    let agency: String?
    let at: CLLocationCoordinate2D
    var high = false
    var body: some View {
        if let id = AeroStore.shared.artccID(forAgency: agency) {
            let list = AeroStore.shared.centerContacts(id, near: at, high: high)
            ForEach(list) { c in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.center).font(.subheadline)
                        Text(String(format: "%@ site · %.0f NM", c.site, c.nm)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(c.freqs).font(.headline.monospacedDigit()).multilineTextAlignment(.trailing)
                }
            }
        } else if let a = agency, !a.isEmpty, a.uppercased() != "NONE GIVEN" {
            Text("Contact \(a.capitalized) through ATC; frequency isn't in the FAA data.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct AirspaceItemsView: View {
    let items: [AirspaceItem]
    var body: some View {
        List {
            ForEach(items) { item in
                switch item {
                case .cls(let a):
                    Section {
                        row("Floor", a.lower)
                        row("Ceiling", a.upper)
                        if let h = a.hours, !h.isEmpty { row("Hours", h) }
                        if !a.ident.isEmpty { row("Airport", a.ident) }
                        Text(explain(a)).font(.caption).foregroundStyle(.secondary)
                    } header: {
                        Text("\(a.title) · \(a.name.capitalized)").foregroundStyle(Color(uiColor: AeroColor.airspace(a.cls)))
                    }
                case .sua(let u):
                    Section {
                        row("Floor", u.lower)
                        row("Ceiling", u.upper)
                        if let t = u.times, !t.isEmpty { row("Times of use", t) }
                        if let a = u.agency, !a.isEmpty { row("Controlling agency", a.capitalized) }
                        if let c = u.comm, !c.isEmpty { row("Contact", c.capitalized) }
                        CenterContactRows(agency: u.agency, at: AeroStore.shared.labelPoints(u).first ?? u.rings[0][0],
                                          high: u.lower.hasPrefix("FL"))
                        if let r = u.remarks, !r.isEmpty { Text(r).font(.caption) }
                        Text(explain(u)).font(.caption).foregroundStyle(.secondary)
                    } header: {
                        Text("\(u.typeName) · \(u.name)").foregroundStyle(Color(uiColor: AeroColor.special(u.type)))
                    }
                case .artcc(let c):
                    Section {
                        row("Center", "\(c.ident) – \(c.name.capitalized)")
                        row("Stratum", c.altitude.capitalized)
                        CenterContactRows(agency: c.ident, at: c.coords[c.coords.count / 2], high: c.altitude == "HIGH")
                        Text("Boundary between air route traffic control centers. Flight following hands you to the next center here.")
                            .font(.caption).foregroundStyle(.secondary)
                    } header: { Text("ARTCC boundary") }
                }
            }
            Section {} footer: {
                Text("Altitudes are MSL unless marked AGL. Shapes simplified slightly. Not for navigation; check the chart.")
            }
        }
        .navigationTitle(items.count == 1 ? "Airspace" : "\(items.count) airspaces")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func explain(_ a: ClassAirspace) -> String {
        switch a.cls {
        case "B": return "Class B: ATC clearance required (\"cleared into the Class B\"); Mode C within 30 NM."
        case "C": return "Class C: two-way radio contact with approach before entering; Mode C required."
        case "D": return "Class D: two-way radio contact with the tower before entering."
        default: return a.isE5 ? "Class E begins at the floor shown (often 700 ft AGL); Class G below." : "Class E to the surface: weather minimums for controlled airspace apply at the surface."
        }
    }

    private func explain(_ u: SpecialAirspace) -> String {
        switch u.type {
        case "P": return "Prohibited: flight is not allowed."
        case "R": return "Restricted: entry needs permission from the controlling agency when active."
        case "MOA": return "Military operations area: VFR flight allowed but use caution when active; ask ATC."
        case "W": return "Warning area: hazardous activity, usually offshore."
        case "A": return "Alert area: high volume of pilot training or unusual activity."
        default: return ""
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) { Text(k); Spacer(); Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
    }
}

struct AirspaceAtPointView: View {
    let coordinate: CLLocationCoordinate2D
    let title: String
    var airportEntry: NASRIndexEntry? = nil
    @ObservedObject private var tfr = TFRStore.shared
    @State private var airport: NASRAirport?

    private func size(_ s: String) -> Int { Int(s.filter(\.isNumber)) ?? 0 }

    var body: some View {
        let spaces = AeroStore.shared.airspaces(at: coordinate)
        let suas = AeroStore.shared.specials(at: coordinate)
        let centers = AeroStore.shared.centers(at: coordinate)
        let tfrs = tfr.tfrs.filter { t in AeroStore.inside(coordinate, rings: t.polygons) }
        let surface = spaces.filter { $0.lower == "SFC" && !$0.isE5 }.sorted { $0.cls < $1.cls }.first
        let e5 = spaces.filter(\.isE5).sorted { size($0.lower) < size($1.lower) }.first
        List {
            Section {
                HStack {
                    Text("At the surface")
                    Spacer()
                    Text(surface.map { $0.title + " (to \($0.upper))" } ?? "Class G")
                        .bold().foregroundStyle(surface.map { Color(uiColor: AeroColor.airspace($0.cls)) } ?? .primary)
                }
                if surface == nil || surface?.cls == "E" {
                    HStack {
                        Text("Class E begins")
                        Spacer()
                        Text(surface?.cls == "E" ? "Surface" : e5.map { $0.lower } ?? "1,200 AGL (no 700-ft area)").bold()
                    }
                }
                ForEach(spaces.filter { $0.cls != "E" || !$0.isE5 }.filter { $0.id != surface?.id }) { s in
                    HStack {
                        Text("Above: \(s.title)").foregroundStyle(Color(uiColor: AeroColor.airspace(s.cls)))
                        Spacer()
                        Text("\(s.lower) – \(s.upper)").monospacedDigit()
                    }
                }
            } header: { Text("Airspace here (ft MSL unless AGL)") } footer: {
                if let s = surface { Text(s.name.capitalized + (s.hours.map { " · \($0)" } ?? "")) }
            }

            if let apt = airport { atcSections(apt) }

            if !suas.isEmpty {
                Section("Special use airspace") {
                    ForEach(suas) { u in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("\(u.typeName) \(u.name)").font(.headline).foregroundStyle(Color(uiColor: AeroColor.special(u.type)))
                                Spacer()
                                Text("\(u.lower) – \(u.upper)").font(.subheadline.monospacedDigit())
                            }
                            if let t = u.times, !t.isEmpty { Text("Active: \(t)").font(.caption) }
                            if let a = u.agency, !a.isEmpty { Text("Controlling agency: \(a.capitalized)").font(.caption).foregroundStyle(.secondary) }
                            CenterContactRows(agency: u.agency, at: coordinate, high: u.lower.hasPrefix("FL"))
                            if let r = u.remarks, !r.isEmpty { Text(r).font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            if !tfrs.isEmpty {
                Section("TFRs") {
                    ForEach(tfrs) { t in Text("\(t.id) · \(t.type.capitalized)").font(.subheadline) }
                }
            }
            Section {
                if let a = airport?.artcc { Text(a.capitalized) }
                ForEach(centers.filter { $0.type == "ARTCC" && $0.altitude == "LOW" }) { c in
                    HStack { Text("\(c.ident) – \(c.name.capitalized)"); Spacer(); Text("Low").foregroundStyle(.secondary) }
                    CenterContactRows(agency: c.ident, at: coordinate, high: false)
                }
            } header: { Text("ARTCC (center)") } footer: {
                Text("Nearest center radio sites and frequencies (FAA NASR). Use the sector frequency on the chart or from ATC when you have it.")
            }
            Section {
                Text(String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude)).font(.caption.monospaced())
            } footer: {
                Text("FAA NASR class airspace (cycle \(AeroStore.shared.meta?.effective ?? "?")), FAA AIS special use airspace, NASR frequencies. Shapes simplified to within ~5–20 m. Not for navigation; check the chart.")
            }
        }
        .navigationTitle("Airspace · \(title)")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let e = airportEntry { airport = try? await NASRStore.shared.airport(e.id, state: e.state) }
        }
    }

    /// VHF only, grouped by job, so the pilot doesn't have to dig.
    @ViewBuilder private func atcSections(_ apt: NASRAirport) -> some View {
        let all = (apt.freqs ?? []).filter { f in (Double(f.freq ?? "") ?? 999) < 137 }
        let pick = { (keys: [String]) in all.filter { f in keys.contains { (f.use ?? "").uppercased().contains($0) } } }
        let approach = pick(["APCH", "DEP", "CLASS B", "CLASS C", "TRSA"])
        let tower = pick(["LCL"]), ground = pick(["GND"]), clearance = pick(["CD/", "CLNC", "GCO"])
        let ctaf = pick(["CTAF", "UNICOM"])
        Section {
            if let name = apt.atc?.approach {
                HStack { Text("Approach / departure"); Spacer(); Text(name.capitalized).bold() }
            }
            ForEach(Array(approach.enumerated()), id: \.offset) { _, f in freqRow(f) }
            if approach.isEmpty && apt.atc?.approach == nil { Text("No approach control listed").foregroundStyle(.secondary) }
        } header: { Text("Approach control") }
        if !tower.isEmpty || !ground.isEmpty || !clearance.isEmpty || !ctaf.isEmpty {
            Section {
                ForEach(Array((tower + ground + clearance + ctaf).enumerated()), id: \.offset) { _, f in freqRow(f) }
                if let h = apt.atc?.towerHours { Text("Tower hours: \(h)").font(.caption).foregroundStyle(.secondary) }
            } header: { Text(apt.tower?.hasPrefix("ATCT") == true ? "Tower" : "Non-towered (CTAF)") }
        }
    }

    private func freqRow(_ f: NASRFreq) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(AirspaceAtPointView.useName(f.use ?? "")).font(.subheadline)
                Spacer()
                Text(f.freq ?? "").font(.headline.monospacedDigit())
            }
            let extra = [f.call.map { "\($0.capitalized)" }, f.sector.map { "Sector \($0)" }, f.rmk].compactMap { $0 }
            if !extra.isEmpty { Text(extra.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
        }
    }

    static func useName(_ u: String) -> String {
        let s = u.uppercased()
        if s.contains("APCH") && s.contains("DEP") { return "Approach/Departure" + (s.contains("/S") ? " (secondary)" : "") }
        if s.contains("APCH") { return "Approach" }
        if s.contains("DEP") { return "Departure" }
        if s.contains("CLASS C") { return "Class C" }
        if s.contains("CLASS B") { return "Class B" }
        if s.contains("LCL") { return "Tower" }
        if s.contains("GND") { return "Ground" }
        if s.contains("CD/") || s.contains("CLNC") { return "Clearance delivery" }
        if s.contains("GCO") { return "Clearance (GCO)" }
        if s.contains("CTAF") { return "CTAF" }
        if s.contains("UNICOM") { return "UNICOM" }
        if s.contains("ATIS") { return s.contains("D-ATIS") ? "D-ATIS" : "ATIS" }
        if s.contains("AWOS") || s.contains("ASOS") { return u.components(separatedBy: " ").last ?? u }
        return u.capitalized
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
    @ObservedObject private var datisStore = DATISStore.shared
    @State private var airport: NASRAirport?
    @State private var metar: Metar?
    @State private var nearby: [(Metar, Double, Double)] = []
    @State private var taf: String?
    @State private var datis: [DATISEntry] = []
    @State private var loading = true
    @State private var error: String?

    private var id: String { NASRStore.metarID(entry) }

    var body: some View {
        List {
            if loading { ProgressView() }
            if let m = metar {
                Section("METAR · \(m.icaoId)") { MetarRow(metar: m) }
            } else if !loading {
                Section {
                    if nearby.isEmpty { Text(error ?? "No METARs within about 50 NM.").foregroundStyle(.secondary) }
                    ForEach(Array(nearby.enumerated()), id: \.offset) { _, n in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(format: "%@ · %.0f NM %03.0f°", n.0.icaoId, n.1, n.2)).font(.caption.weight(.bold)).foregroundStyle(.secondary)
                            MetarRow(metar: n.0)
                        }
                    }
                } header: { Text("\(entry.id) has no METAR · nearest reports") }
            }
            if !datis.isEmpty {
                Section("D-ATIS") {
                    ForEach(datis) { d in
                        VStack(alignment: .leading, spacing: 4) {
                            Text([d.type?.capitalized, d.code.map { "Info \($0)" }].compactMap { $0 }.joined(separator: " · ")).font(.caption.weight(.bold))
                            Text(d.datis ?? "").font(.caption.monospaced())
                        }
                    }
                }
            }
            if let taf, !taf.isEmpty {
                Section("TAF") { Text(taf).font(.caption.monospaced()) }
            }
            if let apt = airport { radioSection(apt) }
        }
        .navigationTitle("Weather · \(entry.icao.isEmpty ? entry.id : entry.icao)")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    @ViewBuilder private func radioSection(_ apt: NASRAirport) -> some View {
        let freqs = (apt.freqs ?? []).filter { f in
            (f.type == "ASOS_AWOS" || (f.use ?? "").uppercased().contains("ATIS")) && (Double(f.freq ?? "") ?? 999) < 137
        }
        Section {
            ForEach(Array(freqs.enumerated()), id: \.offset) { _, f in
                HStack {
                    Text(AirspaceAtPointView.useName(f.use ?? "")).font(.subheadline)
                    Spacer()
                    Text(f.freq ?? "").font(.headline.monospacedDigit())
                }
            }
            ForEach(Array((apt.wx ?? []).enumerated()), id: \.offset) { _, w in
                ForEach([w.phone, w.phone2].compactMap { $0 }.filter { !$0.isEmpty }, id: \.self) { ph in
                    phoneRow("\(w.type ?? "Weather") by phone", ph)
                }
            }
            ForEach(Array((apt.atc?.atis ?? []).enumerated()), id: \.offset) { _, a in
                if let ph = a.phone, !ph.isEmpty { phoneRow("\(a.desc ?? "ATIS") by phone", ph) }
            }
            phoneRow("Flight service (\(apt.fss?.capitalized ?? "FSS"))", apt.fssPhone ?? "1-800-WX-BRIEF")
            if freqs.isEmpty && (apt.wx ?? []).isEmpty {
                Text("No AWOS, ASOS or ATIS listed for \(entry.id).").foregroundStyle(.secondary)
            }
        } header: { Text("Listen or call") }
    }

    private func phoneRow(_ label: String, _ number: String) -> some View {
        let digits = number.uppercased().map { c -> String in
            switch c {
            case "A", "B", "C": return "2"; case "D", "E", "F": return "3"; case "G", "H", "I": return "4"
            case "J", "K", "L": return "5"; case "M", "N", "O": return "6"; case "P", "Q", "R", "S": return "7"
            case "T", "U", "V": return "8"; case "W", "X", "Y", "Z": return "9"
            default: return c.isNumber ? String(c) : ""
            }
        }.joined()
        return HStack {
            Text(label).font(.subheadline)
            Spacer()
            if let url = URL(string: "tel://\(digits)") {
                Link(destination: url) { Label(number, systemImage: "phone.fill").font(.subheadline.monospacedDigit()) }
            }
        }
    }

    private func load() async {
        airport = try? await NASRStore.shared.airport(entry.id, state: entry.state)
        do {
            metar = try await MetarService.fetch([id]).first
            if metar == nil, let c = entry.coordinate {
                let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
                let mv = Double(AeroStore.shared.magVar(near: c) ?? 0)
                nearby = try await MetarService.fetch(near: (c.latitude, c.longitude)).compactMap { m -> (Metar, Double, Double)? in
                    guard let la = m.lat, let lo = m.lon else { return nil }
                    let nm = here.distance(from: CLLocation(latitude: la, longitude: lo)) / 1852
                    let tc = RouteMath.trueCourse(entry, .gps(.init(latitude: la, longitude: lo))) ?? 0
                    return (m, nm, (tc + mv + 360).truncatingRemainder(dividingBy: 360))
                }
                .sorted { $0.1 < $1.1 }
                .prefix(3).map { $0 }
            }
        } catch { self.error = error.localizedDescription }
        if datisStore.has(id) || datisStore.has(entry.id) {
            datis = (try? await DATISStore.fetch(id)) ?? []
        }
        if NetGate.allows(.metar), let url = URL(string: "https://aviationweather.gov/api/data/taf?ids=\(id)&format=raw"),
           let (d, r) = try? await URLSession.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200 {
            taf = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        loading = false
    }
}

// MARK: - Route editor (Route tab and map)

struct RouteEditorView: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var aero = AeroStore.shared
    @State private var query = ""
    @State private var approachFor: NASRIndexEntry?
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
            Section {
                Picker("Flight rules", selection: $app.flightRules) { Text("VFR").tag("VFR"); Text("IFR").tag("IFR") }
                    .pickerStyle(.segmented)
                if let dest = app.route.last, app.route.count >= 2, dest.isAirport {
                    NavigationLink {
                        ApproachPickerView(airport: dest)
                    } label: {
                        Label(app.approach.map { "\($0.name)\($0.transition.map { " via \($0)" } ?? "")" } ?? "Approach at \(dest.icao.isEmpty ? dest.id : dest.icao)…",
                              systemImage: "airplane.arrival")
                    }
                    if let dep = app.route.first, dep.isAirport {
                        let n = AeroStore.shared.preferredRoutes(from: dep, to: dest).count
                        if n > 0 {
                            NavigationLink { PreferredRoutesView(dep: dep, dest: dest) } label: {
                                Label("FAA preferred routes (\(n))", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                            }
                        }
                    }
                }
            }
            Section { DepartureTimeRow() } header: { Text("Departure time") }
            // One list: drag any point anywhere (first = departure, last = destination).
            Section {
                ForEach(Array(app.route.enumerated()), id: \.offset) { i, e in row(e, index: i) }
                    .onMove { app.route.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { app.route.remove(atOffsets: $0) }
            } header: {
                Text(app.route.isEmpty ? "Route" : "Departure → Destination (drag to reorder)")
            }
            Section {
                HStack {
                    Image(systemName: "plus.circle.fill").foregroundStyle(.green)
                    TextField(app.route.isEmpty ? "Add departure (airport, navaid, fix)" : app.route.count == 1 ? "Add destination" : "Add enroute waypoint",
                              text: $query)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onSubmit { addTyped() }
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
            } footer: {
                Text("Type one point, or a whole route like 5B2 CAM KBED. New points go before the destination.")
            }
            if !app.route.isEmpty {
                Section {
                    Button("Reverse route") { app.route.reverse() }
                    Button("Show on map") { app.showRouteOnMap(); dismiss() }
                    Button("Clear route", role: .destructive) { app.route = [] }
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationDestination(isPresented: Binding(get: { approachFor != nil }, set: { if !$0 { approachFor = nil } })) {
            if let a = approachFor { ApproachPickerView(airport: a) }
        }
        .navigationTitle(app.route.count >= 2 ? "\(app.route.first!.id) → \(app.route.last!.id)" : "Route")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Several tokens → parse as a route and append; one token → add.
    private func addTyped() {
        let parts = query.uppercased().split(whereSeparator: { " ,>".contains($0) }).map(String.init)
        if parts.count > 1 {
            let entries = aero.resolveRoute(parts, near: near)
            query = ""
            if app.route.count < 2 { app.route += entries } else { app.route.insert(contentsOf: entries, at: app.route.count - 1) }
        } else if let e = aero.resolveAny(query, near: near) {
            add(e)
        }
    }

    private func add(_ e: NASRIndexEntry) {
        query = ""
        if app.route.count < 2 { app.route.append(e) } else { app.route.insert(e, at: app.route.count - 1) }
    }

    private func row(_ e: NASRIndexEntry, index: Int) -> some View {
        HStack {
            Image(systemName: e.kindIcon).foregroundStyle(e.isAirport ? .blue : Color(uiColor: AeroColor.cyan)).frame(width: 26)
            VStack(alignment: .leading) {
                HStack(spacing: 6) {
                    Text(e.isAirport && !e.icao.isEmpty ? e.icao : e.id).font(.body.monospaced().bold())
                    if index == 0 { tag("DEP", .green) } else if index == app.route.count - 1 { tag("DEST", .red) }
                }
                Text(e.name.capitalized).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if index > 0, index < app.route.count, let d = RouteMath.distanceNM(app.route[index - 1], e) {
                Text("\(Int(d.rounded())) nm").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if index == app.route.count - 1, index > 0, e.isAirport, !AeroStore.shared.approaches(for: e).isEmpty {
                Button { approachFor = e } label: {
                    Label("Approaches", systemImage: "airplane.arrival").labelStyle(.iconOnly).font(.title3)
                }
                .buttonStyle(.borderless)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if index == app.route.count - 1, index > 0, e.isAirport { approachFor = e }
        }
    }

    private func tag(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption2.weight(.heavy)).padding(.horizontal, 5).padding(.vertical, 1)
            .background(c.opacity(0.2), in: Capsule()).foregroundStyle(c)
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
                Button("Download navaids & airspace (6.3 MB)") { Task { await aero.download() } }.font(.subheadline)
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
                Toggle(isOn: $s.classE5) { Label("Class E 700/1,200 ft", systemImage: "circle.dotted") }
                Toggle(isOn: $s.restricted) { Label("Prohibited / Restricted", systemImage: "exclamationmark.octagon") }
                Toggle(isOn: $s.moa) { Label("MOAs", systemImage: "airplane.departure") }
                Toggle(isOn: $s.warning) { Label("Warning / Alert", systemImage: "exclamationmark.triangle") }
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
            Button(aero.meta == nil ? "Download (6.3 MB)" : "Re-pull") { Task { await aero.download() } }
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
