import UIKit
import PDFKit

/// Top-down silhouette of a Piper PA-28 Warrior (low tapered wing, stabilator), nose up.
enum PlaneIcon {
    /// Top-down PA-28 Warrior silhouette in a unit square, y down, nose at the top.
    private static func unitPath() -> UIBezierPath {
        let p = UIBezierPath()
        // Fuselage: rounded cowling, cabin, tapering tail cone
        p.move(to: CGPoint(x: 0.50, y: 0.05))
        p.addCurve(to: CGPoint(x: 0.565, y: 0.17), controlPoint1: CGPoint(x: 0.545, y: 0.05), controlPoint2: CGPoint(x: 0.565, y: 0.10))
        p.addLine(to: CGPoint(x: 0.57, y: 0.42))
        p.addLine(to: CGPoint(x: 0.53, y: 0.90))
        p.addLine(to: CGPoint(x: 0.47, y: 0.90))
        p.addLine(to: CGPoint(x: 0.43, y: 0.42))
        p.addLine(to: CGPoint(x: 0.435, y: 0.17))
        p.addCurve(to: CGPoint(x: 0.50, y: 0.05), controlPoint1: CGPoint(x: 0.435, y: 0.10), controlPoint2: CGPoint(x: 0.455, y: 0.05))
        p.close()
        // Low wing: constant-chord inboard, tapered outboard panels, rounded tips
        p.move(to: CGPoint(x: 0.50, y: 0.28))
        p.addLine(to: CGPoint(x: 0.78, y: 0.28))
        p.addLine(to: CGPoint(x: 0.975, y: 0.305))
        p.addQuadCurve(to: CGPoint(x: 0.975, y: 0.395), controlPoint: CGPoint(x: 1.0, y: 0.35))
        p.addLine(to: CGPoint(x: 0.78, y: 0.42))
        p.addLine(to: CGPoint(x: 0.22, y: 0.42))
        p.addLine(to: CGPoint(x: 0.025, y: 0.395))
        p.addQuadCurve(to: CGPoint(x: 0.025, y: 0.305), controlPoint: CGPoint(x: 0.0, y: 0.35))
        p.addLine(to: CGPoint(x: 0.22, y: 0.28))
        p.close()
        // Stabilator
        p.move(to: CGPoint(x: 0.31, y: 0.82))
        p.addLine(to: CGPoint(x: 0.69, y: 0.82))
        p.addLine(to: CGPoint(x: 0.69, y: 0.90))
        p.addLine(to: CGPoint(x: 0.31, y: 0.90))
        p.close()
        // Propeller
        p.append(UIBezierPath(roundedRect: CGRect(x: 0.36, y: 0.02, width: 0.28, height: 0.025), cornerRadius: 0.01))
        return p
    }

    /// Flat single-colour silhouette with a thin dark outline (outline drawn first so overlaps stay clean).
    static func image(size: CGFloat, fill: UIColor = .systemBlue) -> UIImage {
        silhouette(unitPath(), size: size, fill: fill)
    }

    static func silhouette(_ unit: UIBezierPath, size: CGFloat, fill: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { _ in
            let path = unit.copy() as! UIBezierPath
            path.apply(CGAffineTransform(scaleX: size, y: size))
            path.lineJoinStyle = .round
            path.lineWidth = max(1.5, size / 14)
            UIColor.black.withAlphaComponent(0.75).setStroke()
            path.stroke()
            fill.setFill()
            path.fill()
        }
    }
}

/// Stylized traffic symbols coloured by altitude.
enum TrafficIcon {
    enum Kind: String { case airplane, helicopter }

    private static func airplanePath() -> UIBezierPath {
        let p = UIBezierPath()
        // fuselage
        p.move(to: CGPoint(x: 0.50, y: 0.03))
        p.addCurve(to: CGPoint(x: 0.545, y: 0.13), controlPoint1: CGPoint(x: 0.535, y: 0.04), controlPoint2: CGPoint(x: 0.545, y: 0.08))
        p.addLine(to: CGPoint(x: 0.545, y: 0.66))
        p.addLine(to: CGPoint(x: 0.515, y: 0.93))
        p.addLine(to: CGPoint(x: 0.485, y: 0.93))
        p.addLine(to: CGPoint(x: 0.455, y: 0.66))
        p.addLine(to: CGPoint(x: 0.455, y: 0.13))
        p.addCurve(to: CGPoint(x: 0.50, y: 0.03), controlPoint1: CGPoint(x: 0.455, y: 0.08), controlPoint2: CGPoint(x: 0.465, y: 0.04))
        p.close()
        // swept wings
        p.move(to: CGPoint(x: 0.50, y: 0.33))
        p.addLine(to: CGPoint(x: 0.97, y: 0.56))
        p.addLine(to: CGPoint(x: 0.97, y: 0.63))
        p.addLine(to: CGPoint(x: 0.50, y: 0.51))
        p.addLine(to: CGPoint(x: 0.03, y: 0.63))
        p.addLine(to: CGPoint(x: 0.03, y: 0.56))
        p.close()
        // tail
        p.move(to: CGPoint(x: 0.50, y: 0.79))
        p.addLine(to: CGPoint(x: 0.71, y: 0.91))
        p.addLine(to: CGPoint(x: 0.71, y: 0.96))
        p.addLine(to: CGPoint(x: 0.50, y: 0.91))
        p.addLine(to: CGPoint(x: 0.29, y: 0.96))
        p.addLine(to: CGPoint(x: 0.29, y: 0.91))
        p.close()
        return p
    }

    private static func helicopterPath() -> UIBezierPath {
        let p = UIBezierPath()
        // main rotor (two crossed blades)
        for angle in [CGFloat.pi / 4, -CGFloat.pi / 4] {
            let blade = UIBezierPath(roundedRect: CGRect(x: -0.47, y: -0.03, width: 0.94, height: 0.06), cornerRadius: 0.03)
            blade.apply(CGAffineTransform(rotationAngle: angle))
            blade.apply(CGAffineTransform(translationX: 0.5, y: 0.36))
            p.append(blade)
        }
        // cabin
        p.append(UIBezierPath(ovalIn: CGRect(x: 0.37, y: 0.16, width: 0.26, height: 0.42)))
        // tail boom
        p.append(UIBezierPath(rect: CGRect(x: 0.475, y: 0.52, width: 0.05, height: 0.38)))
        // tail rotor / fin
        p.append(UIBezierPath(roundedRect: CGRect(x: 0.40, y: 0.86, width: 0.20, height: 0.05), cornerRadius: 0.02))
        return p
    }

    private static var cache: [String: UIImage] = [:]

    static func image(_ kind: Kind, color: UIColor, size: CGFloat = 28) -> UIImage {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let key = "\(kind.rawValue)-\(Int(r * 255))-\(Int(g * 255))-\(Int(b * 255))-\(Int(size))"
        if let img = cache[key] { return img }
        let img = PlaneIcon.silhouette(kind == .helicopter ? helicopterPath() : airplanePath(), size: size, fill: color)
        cache[key] = img
        return img
    }

    static let groundColor = UIColor.white
    static let unknownColor = UIColor(white: 0.62, alpha: 1)

    /// Altitude colour scale (ft MSL), matching the common traffic legend.
    static let stops: [(alt: Double, color: UIColor)] = [
        (0, UIColor(red: 0.30, green: 0.90, blue: 0.25, alpha: 1)),
        (5_000, UIColor(red: 0.42, green: 0.78, blue: 0.24, alpha: 1)),
        (10_000, UIColor(red: 0.78, green: 0.74, blue: 0.24, alpha: 1)),
        (15_000, UIColor(red: 0.82, green: 0.64, blue: 0.47, alpha: 1)),
        (20_000, UIColor(red: 0.90, green: 0.27, blue: 0.48, alpha: 1)),
        (25_000, UIColor(red: 0.84, green: 0.23, blue: 0.78, alpha: 1)),
        (30_000, UIColor(red: 0.62, green: 0.26, blue: 0.85, alpha: 1)),
        (35_000, UIColor(red: 0.38, green: 0.33, blue: 0.90, alpha: 1)),
        (40_000, UIColor(red: 0.20, green: 0.50, blue: 0.92, alpha: 1)),
        (45_000, UIColor(red: 0.30, green: 0.72, blue: 0.96, alpha: 1))
    ]

    static func color(altitude: Double?, onGround: Bool, groundSpeed: Double?) -> UIColor {
        if onGround || ((groundSpeed ?? 99) < 35 && (altitude ?? 0) < 2_000 && groundSpeed != nil) { return groundColor }
        guard let a = altitude else { return unknownColor }
        if a <= stops[0].alt { return stops[0].color }
        for i in 1..<stops.count where a <= stops[i].alt {
            let (a0, c0) = stops[i - 1], (a1, c1) = stops[i]
            let f = CGFloat((a - a0) / (a1 - a0))
            var r0: CGFloat = 0, g0: CGFloat = 0, b0: CGFloat = 0, x: CGFloat = 0
            var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0
            c0.getRed(&r0, green: &g0, blue: &b0, alpha: &x)
            c1.getRed(&r1, green: &g1, blue: &b1, alpha: &x)
            // quantize to 500 ft so the icon cache stays small
            let q = (f * 10).rounded() / 10
            return UIColor(red: r0 + (r1 - r0) * q, green: g0 + (g1 - g0) * q, blue: b0 + (b1 - b0) * q, alpha: 1)
        }
        return stops.last!.color
    }

    static let helicopterTypes: Set<String> = ["R22", "R44", "R66", "EC20", "EC30", "EC35", "EC45", "EC55", "EC75", "AS50", "AS55",
                                               "AS65", "B06", "B407", "B412", "B429", "B505", "H60", "S76", "S92", "A109", "A119",
                                               "A139", "A169", "AS32", "H125", "H130", "H135", "H145", "H160", "BK17", "MD52", "MD60",
                                               "H500", "UH1", "CH47", "EH10"]

    static func kind(category: String?, type: String?, desc: String?) -> Kind {
        if category?.uppercased() == "A7" { return .helicopter }
        if let t = type?.uppercased(), helicopterTypes.contains(t) { return .helicopter }
        if let d = desc?.uppercased(), d.contains("HELICOPTER") || d.contains("ROBINSON R") { return .helicopter }
        return .airplane
    }
}

/// Plane marker drawn on a PDF chart page. `angle` is counter-clockwise radians in page space (y up), 0 = nose to page top.
final class PlaneAnnotation: PDFAnnotation {
    var angle: CGFloat = 0
    private static let cg = PlaneIcon.image(size: 96).cgImage

    init(center: CGPoint, size: CGFloat, angle: CGFloat) {
        let box = size * 1.5
        super.init(bounds: CGRect(x: center.x - box / 2, y: center.y - box / 2, width: box, height: box),
                   forType: .ink, withProperties: nil)
        self.angle = angle
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let img = Self.cg else { return }
        let s = bounds.width / 1.5
        context.saveGState()
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: angle)
        context.draw(img, in: CGRect(x: -s / 2, y: -s / 2, width: s, height: s))
        context.restoreGState()
    }
}
