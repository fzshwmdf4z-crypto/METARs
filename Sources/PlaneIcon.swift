import UIKit
import PDFKit

/// Top-down silhouette of a Piper PA-28 Warrior (low tapered wing, stabilator), nose up.
enum PlaneIcon {
    /// Path in a unit square, y down, nose at the top.
    private static func unitPath() -> UIBezierPath {
        let p = UIBezierPath()
        // Fuselage
        p.move(to: CGPoint(x: 0.50, y: 0.03))
        p.addCurve(to: CGPoint(x: 0.565, y: 0.20), controlPoint1: CGPoint(x: 0.545, y: 0.04), controlPoint2: CGPoint(x: 0.565, y: 0.10))
        p.addLine(to: CGPoint(x: 0.56, y: 0.55))
        p.addLine(to: CGPoint(x: 0.525, y: 0.93))
        p.addLine(to: CGPoint(x: 0.475, y: 0.93))
        p.addLine(to: CGPoint(x: 0.44, y: 0.55))
        p.addLine(to: CGPoint(x: 0.435, y: 0.20))
        p.addCurve(to: CGPoint(x: 0.50, y: 0.03), controlPoint1: CGPoint(x: 0.435, y: 0.10), controlPoint2: CGPoint(x: 0.455, y: 0.04))
        p.close()
        // Wing: constant-chord center section, tapered outer panels (Warrior "Tapered wing")
        p.move(to: CGPoint(x: 0.50, y: 0.30))
        p.addLine(to: CGPoint(x: 0.80, y: 0.30))
        p.addLine(to: CGPoint(x: 0.985, y: 0.335))
        p.addLine(to: CGPoint(x: 0.985, y: 0.40))
        p.addLine(to: CGPoint(x: 0.80, y: 0.425))
        p.addLine(to: CGPoint(x: 0.20, y: 0.425))
        p.addLine(to: CGPoint(x: 0.015, y: 0.40))
        p.addLine(to: CGPoint(x: 0.015, y: 0.335))
        p.addLine(to: CGPoint(x: 0.20, y: 0.30))
        p.close()
        // Stabilator
        p.move(to: CGPoint(x: 0.31, y: 0.83))
        p.addLine(to: CGPoint(x: 0.69, y: 0.83))
        p.addLine(to: CGPoint(x: 0.69, y: 0.90))
        p.addLine(to: CGPoint(x: 0.31, y: 0.90))
        p.close()
        // Propeller
        p.move(to: CGPoint(x: 0.36, y: 0.025))
        p.addLine(to: CGPoint(x: 0.64, y: 0.025))
        p.addLine(to: CGPoint(x: 0.64, y: 0.045))
        p.addLine(to: CGPoint(x: 0.36, y: 0.045))
        p.close()
        return p
    }

    static func image(size: CGFloat, fill: UIColor = .systemBlue) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        return renderer.image { ctx in
            let path = unitPath()
            path.apply(CGAffineTransform(scaleX: size, y: size))
            path.usesEvenOddFillRule = false
            ctx.cgContext.setShadow(offset: .zero, blur: 2, color: UIColor.black.withAlphaComponent(0.5).cgColor)
            fill.setFill()
            path.fill()
            ctx.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor.white.setStroke()
            path.lineWidth = max(1, size / 22)
            path.stroke()
        }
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
