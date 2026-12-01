import Foundation
import PDFKit
import CoreLocation

/// Reads ISO 32000 geospatial viewports (/VP → /Measure /GEO with GPTS/LPTS) embedded in FAA d-TPP PDFs
/// and fits a lat/lon → page-space transform for each viewport.
struct GeoViewport {
    let bbox: CGRect
    /// Area spanned by the control points (the georeferenced plan view).
    let controlRect: CGRect
    private let ax: [Double]   // x = ax0*lon + ax1*lat + ax2
    private let ay: [Double]   // y = ay0*lon + ay1*lat + ay2

    init?(bbox: CGRect, geo: [(lat: Double, lon: Double)], page: [CGPoint]) {
        guard geo.count >= 3, geo.count == page.count,
              let ax = GeoViewport.fit(geo, page.map { Double($0.x) }),
              let ay = GeoViewport.fit(geo, page.map { Double($0.y) }) else { return nil }
        self.bbox = bbox
        let xs = page.map(\.x), ys = page.map(\.y)
        let span = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        self.controlRect = span.width > 20 && span.height > 20 ? span.intersection(bbox) : bbox
        self.ax = ax
        self.ay = ay
    }

    /// Page point → coordinate (inverse of the fitted transform).
    func coordinate(for p: CGPoint) -> CLLocationCoordinate2D {
        let a = ax[0], b = ax[1], d = ay[0], e = ay[1]
        let det = a * e - b * d
        let x = Double(p.x) - ax[2], y = Double(p.y) - ay[2]
        let lon = (e * x - b * y) / det
        let lat = (a * y - d * x) / det
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// Direction of true north on the page, radians counter-clockwise from +x (page y up).
    func northAngle(at c: CLLocationCoordinate2D) -> CGFloat {
        let p0 = point(for: c)
        let p1 = point(for: CLLocationCoordinate2D(latitude: c.latitude + 0.01, longitude: c.longitude))
        return atan2(p1.y - p0.y, p1.x - p0.x)
    }

    func point(for c: CLLocationCoordinate2D) -> CGPoint {
        CGPoint(x: ax[0] * c.longitude + ax[1] * c.latitude + ax[2],
                y: ay[0] * c.longitude + ay[1] * c.latitude + ay[2])
    }

    /// Least-squares fit of v = a*lon + b*lat + c.
    private static func fit(_ geo: [(lat: Double, lon: Double)], _ v: [Double]) -> [Double]? {
        var m = [[Double]](repeating: [0, 0, 0], count: 3)
        var r = [0.0, 0.0, 0.0]
        for (i, g) in geo.enumerated() {
            let row = [g.lon, g.lat, 1.0]
            for j in 0..<3 {
                for k in 0..<3 { m[j][k] += row[j] * row[k] }
                r[j] += row[j] * v[i]
            }
        }
        func det(_ a: [[Double]]) -> Double {
            a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1])
                - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
                + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
        }
        let d = det(m)
        guard abs(d) > 1e-18 else { return nil }
        return (0..<3).map { col in
            var mc = m
            for row in 0..<3 { mc[row][col] = r[row] }
            return det(mc) / d
        }
    }
}

enum GeoPDF {
    static func viewports(for page: PDFPage) -> [GeoViewport] {
        guard let dict = page.pageRef?.dictionary else { return [] }
        var vpArray: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict, "VP", &vpArray), let vpArray else { return [] }
        var out: [GeoViewport] = []
        for i in 0..<CGPDFArrayGetCount(vpArray) {
            var vp: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(vpArray, i, &vp), let vp,
                  let b = numbers(vp, "BBox"), b.count == 4 else { continue }
            var measure: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(vp, "Measure", &measure), let measure,
                  let gpts = numbers(measure, "GPTS"), let lpts = numbers(measure, "LPTS"),
                  gpts.count >= 6, gpts.count == lpts.count, gpts.count % 2 == 0 else { continue }
            let rect = CGRect(x: min(b[0], b[2]), y: min(b[1], b[3]),
                              width: abs(b[2] - b[0]), height: abs(b[3] - b[1]))
            var geo: [(lat: Double, lon: Double)] = []
            var pts: [CGPoint] = []
            for j in stride(from: 0, to: gpts.count, by: 2) {
                geo.append((lat: gpts[j], lon: gpts[j + 1]))
                pts.append(CGPoint(x: rect.minX + CGFloat(lpts[j]) * rect.width,
                                   y: rect.minY + CGFloat(lpts[j + 1]) * rect.height))
            }
            if let v = GeoViewport(bbox: rect, geo: geo, page: pts) { out.append(v) }
        }
        return out
    }

    private static func numbers(_ d: CGPDFDictionaryRef, _ key: String) -> [Double]? {
        var arr: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(d, key, &arr), let arr else { return nil }
        var out: [Double] = []
        for i in 0..<CGPDFArrayGetCount(arr) {
            var n: CGPDFReal = 0
            if CGPDFArrayGetNumber(arr, i, &n) { out.append(Double(n)) }
        }
        return out
    }
}

/// Shared GPS position source.
@MainActor
final class LocationTracker: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = LocationTracker()
    @Published var location: CLLocation?
    /// Phone compass heading, degrees true (falls back to magnetic).
    @Published var heading: CLLocationDirection?
    /// Phone compass heading, degrees magnetic (for the HSI).
    @Published var magneticHeading: CLLocationDirection?
    @Published var denied = false
    /// "iPhone" or "GDL 39"
    @Published var source = "iPhone"
    private var externalUntil = Date.distantPast
    private var externalActive: Bool { Date() < externalUntil }
    private let manager = CLLocationManager()

    /// Feed a position from an external GPS (e.g. GDL 39). nil reverts to the iPhone's GPS.
    func setExternal(_ loc: CLLocation?, track: Double?) {
        guard let loc else {
            externalUntil = .distantPast
            source = "iPhone"
            return
        }
        externalUntil = Date().addingTimeInterval(4)
        source = "GDL 39"
        location = loc
        // In motion, point the airplane along the GPS track rather than the phone compass.
        if let track, track >= 0, loc.speed > 2.5 { heading = track }
    }
    private var users = 0

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.headingFilter = 1          // 1° steps (the HSI shows whole degrees)
        manager.headingOrientation = .portrait
    }

    func start() {
        users += 1
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
    }

    func stop() {
        users = max(0, users - 1)
        if users == 0 {
            manager.stopUpdatingLocation()
            manager.stopUpdatingHeading()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let last = locations.last
        Task { @MainActor in if !self.externalActive { self.location = last } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let h = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        let m = newHeading.magneticHeading >= 0 ? newHeading.magneticHeading : nil
        Task { @MainActor in
            self.magneticHeading = m
            if !(self.externalActive && (self.location?.speed ?? 0) > 2.5) { self.heading = h }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.denied = (status == .denied || status == .restricted) }
    }
}
