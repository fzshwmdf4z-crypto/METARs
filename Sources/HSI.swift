import SwiftUI
import CoreLocation

/// Active leg and course deviation for the HSI. Sequences to the next fix as you pass each one.
@MainActor
final class HSINav: ObservableObject {
    static let shared = HSINav()
    /// Index in the route of the fix you're flying TO.
    @Published var activeTo = 1
    private var routeKey = ""

    enum Phase: String { case enroute = "ENR", terminal = "TERM", approach = "APR" }

    struct State {
        let from: NASRIndexEntry, to: NASRIndexEntry
        let distNM: Double              // to the active fix
        let bearingMag: Double          // to the active fix
        let dtkMag: Double              // desired track of the leg
        let xtkNM: Double               // + right of course, - left
        let toFlag: Bool
        let fullScale: Double           // 2-dot deflection, NM
        var phase: Phase { fullScale < 0.99 ? .approach : fullScale < 1.99 ? .terminal : .enroute }
        var dots: Double { max(-2.4, min(2.4, xtkNM / fullScale * 2)) }
    }

    static let earthNM = 3440.065

    /// Cross-track (+ right) and along-track distance of p from the great circle a→b, NM.
    nonisolated static func trackDistances(_ p: CLLocationCoordinate2D, _ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> (xtk: Double, along: Double, length: Double) {
        let d13 = RouteGeometry.nm(a, p) / earthNM
        let t13 = RoutePlanner.bearing(a, p) * .pi / 180, t12 = RoutePlanner.bearing(a, b) * .pi / 180
        let xt = asin(max(-1, min(1, sin(d13) * sin(t13 - t12))))
        let at = acos(max(-1, min(1, cos(d13) / max(cos(xt), 1e-9))))
        let sign: Double = cos(t13 - t12) < 0 ? -1 : 1
        return (xt * earthNM, sign * at * earthNM, RouteGeometry.nm(a, b))
    }

    /// Picks up the route (closest leg ahead of you) and sequences past fixes.
    func update(_ loc: CLLocation?, route: [NASRIndexEntry]) {
        let pts = route.map(\.coordinate)
        guard route.count >= 2, pts.allSatisfy({ $0 != nil }) else { return }
        let key = route.map(\.id).joined(separator: ",")
        guard let p = loc?.coordinate else {
            if key != routeKey { routeKey = key; activeTo = 1 }
            return
        }
        if key != routeKey {
            routeKey = key
            var best = (1, Double.infinity)
            for i in 1..<route.count {
                let t = Self.trackDistances(p, pts[i - 1]!, pts[i]!)
                let off = t.along < 0 ? RouteGeometry.nm(p, pts[i - 1]!) : t.along > t.length ? RouteGeometry.nm(p, pts[i]!) : abs(t.xtk)
                if off < best.1 - 0.01 { best = (i, off) }
            }
            activeTo = best.0
        }
        activeTo = min(max(activeTo, 1), route.count - 1)
        // Sequence when abeam the fix (not on the last leg).
        while activeTo < route.count - 1 {
            let t = Self.trackDistances(p, pts[activeTo - 1]!, pts[activeTo]!)
            if t.along >= t.length - 0.05 { activeTo += 1 } else { break }
        }
    }

    func state(_ loc: CLLocation?, route: [NASRIndexEntry], approach: AppState.SelectedApproach?) -> State? {
        guard route.count >= 2, let p = loc?.coordinate else { return nil }
        let i = min(max(activeTo, 1), route.count - 1)
        let from = route[i - 1], to = route[i]
        guard let a = from.coordinate, let b = to.coordinate else { return nil }
        let mv = Double(AeroStore.shared.magVar(near: p) ?? 0)          // west positive: magnetic = true + var
        func mag(_ t: Double) -> Double { (t + mv + 360).truncatingRemainder(dividingBy: 360) }
        let t = Self.trackDistances(p, a, b)
        let dist = RouteGeometry.nm(p, b)

        // CDI full scale, Garmin-style: 1.0 NM (terminal) within 30 NM of the departure airport, ramping to
        // 2.0 NM (en route) at 30 NM; back to 1.0 NM between 31 and 30 NM from the destination; with an approach
        // loaded, 1.0 → 0.3 NM over the last 2 NM to the FAF and 0.3 NM after it.
        func ramp(_ d: Double, _ near: Double, _ far: Double) -> Double {      // 1.0 at/below near, 2.0 at/above far
            1 + min(max((d - near) / (far - near), 0), 1)
        }
        var scale = 2.0
        if let dep = route.first, dep.isAirport, let c = dep.coordinate { scale = min(scale, ramp(RouteGeometry.nm(p, c), 29, 30)) }
        if let dest = route.last, dest.isAirport, let c = dest.coordinate { scale = min(scale, ramp(RouteGeometry.nm(p, c), 30, 31)) }
        if let ap = approach, let faf = ap.legs.first(where: { $0.role == "F" }) {
            let fafIdx = route.firstIndex { $0.id == faf.fix && $0.city.hasPrefix("APP:") } ?? route.firstIndex { $0.id == faf.fix }
            if let fi = fafIdx {
                if i > fi { scale = 0.3 }
                else if i == fi, dist <= 2 { scale = min(scale, 0.3 + (min(scale, 1) - 0.3) * dist / 2) }
            }
        }
        return State(from: from, to: to, distNM: dist, bearingMag: mag(RoutePlanner.bearing(p, b)),
                     dtkMag: mag(RoutePlanner.bearing(a, b)), xtkNM: t.xtk, toFlag: t.along <= t.length, fullScale: scale)
    }
}

/// Horizontal situation indicator: compass rose with your magnetic heading at the top, course pointer and
/// deviation bar for the active leg, bearing pointer to the next fix, distance, ground speed and DTK.
struct HSIView: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var tracker = LocationTracker.shared
    @ObservedObject private var nav = HSINav.shared
    @ObservedObject private var att = AttitudeStore.shared

    private let magenta = Color(uiColor: AeroColor.magenta)

    /// GDL 39 AHRS heading when active; otherwise the phone compass (magnetic), then GPS track.
    private var heading: (value: Double, source: String)? {
        if let g = att.gdlHeadingMag { return (g, "GDL 39") }
        if let m = tracker.magneticHeading { return (m, "COMPASS") }
        if let l = tracker.location, l.speed > 2.5, l.course >= 0 {
            let mv = Double(AeroStore.shared.magVar(near: l.coordinate) ?? 0)
            return ((l.course + mv + 360).truncatingRemainder(dividingBy: 360), "GPS TRK")
        }
        return nil
    }

    var body: some View {
        let st = nav.state(tracker.location, route: app.route, approach: app.approach)
        let hdg = heading
        GeometryReader { geo in
            ZStack {
                Color.black
                Canvas { ctx, size in draw(&ctx, size, st, hdg?.value ?? 0) }
                corners(st, hdg)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onAppear { nav.update(tracker.location, route: app.route) }
        .onReceive(tracker.$location) { nav.update($0, route: app.route) }
        .onChange(of: app.route.map(\.id)) { _ in nav.update(tracker.location, route: app.route) }
    }

    private func box(_ label: String, _ value: String, _ unit: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
            Text(value).font(.system(size: 20, weight: .bold).monospacedDigit()).foregroundStyle(color)
            Text(unit).font(.system(size: 10, weight: .bold)).foregroundStyle(color)
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.gray, lineWidth: 1))
    }

    @ViewBuilder
    private func corners(_ st: HSINav.State?, _ hdg: (value: Double, source: String)?) -> some View {
        let gs = tracker.location.map { $0.speed >= 0 ? $0.speed * 1.943_84 : 0 } ?? 0
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    box("DIST", st.map { $0.distNM < 10 ? String(format: "%.1f", $0.distNM) : String(Int($0.distNM.rounded())) } ?? "––", "NM", color: magenta)
                    if app.route.count >= 2 {
                        HStack(spacing: 6) {
                            Button { nav.activeTo = max(1, nav.activeTo - 1) } label: { Image(systemName: "chevron.left") }
                                .disabled(nav.activeTo <= 1)
                            Text("→ \(st?.to.id ?? app.route[min(nav.activeTo, app.route.count - 1)].id)")
                                .font(.system(size: 14, weight: .heavy).monospaced()).foregroundStyle(magenta)
                            Button { nav.activeTo = min(app.route.count - 1, nav.activeTo + 1) } label: { Image(systemName: "chevron.right") }
                                .disabled(nav.activeTo >= app.route.count - 1)
                        }
                        .font(.system(size: 13, weight: .bold))
                        .tint(.white)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    box("BRG", st.map { String(format: "%03.0f°", $0.bearingMag.rounded()) } ?? "–––", "", color: .cyan)
                    if let s = st {
                        Text("\(s.phase.rawValue) \(String(format: "%.1f", s.fullScale))").font(.system(size: 12, weight: .heavy))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .foregroundStyle(.black).background(s.phase == .approach ? Color.green : .white, in: RoundedRectangle(cornerRadius: 3))
                    }
                }
            }
            Spacer()
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    if let s = st {
                        Text(String(format: "XTK %.2f NM %@", abs(s.xtkNM), s.xtkNM >= 0 ? "R" : "L"))
                            .font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundStyle(.white)
                    }
                    box("GS", String(Int(gs.rounded())), "KT", color: magenta)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(hdg?.source ?? "NO HEADING").font(.system(size: 9, weight: .bold)).foregroundStyle(hdg == nil ? .orange : .gray)
                    box("DTK", st.map { String(format: "%03.0f°", $0.dtkMag.rounded()) } ?? "–––", "", color: magenta)
                }
            }
            if tracker.location == nil || app.route.count < 2 {
                EmptyView()
            }
        }
        .padding(8)
        .overlay {
            if app.route.count < 2 {
                Text("Build a route to fly it on the HSI").font(.caption).foregroundStyle(.gray).offset(y: 30)
            } else if tracker.location == nil {
                Text("Waiting for GPS…").font(.caption).foregroundStyle(.gray).offset(y: 30)
            }
        }
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize, _ st: HSINav.State?, _ hdg: Double) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2 + 6)
        let r = max(min(size.width, size.height) / 2 - 26, 40)
        func pt(_ angleDeg: Double, _ radius: CGFloat) -> CGPoint {
            let a = (angleDeg - hdg) * .pi / 180
            return CGPoint(x: c.x + radius * CGFloat(sin(a)), y: c.y - radius * CGFloat(cos(a)))
        }

        // Rose ticks and labels (rotate with heading; labels stay upright-relative to the rose).
        for deg in stride(from: 0, to: 360, by: 5) {
            let long = deg % 10 == 0
            var p = Path(); p.move(to: pt(Double(deg), r)); p.addLine(to: pt(Double(deg), r - (long ? 12 : 7)))
            ctx.stroke(p, with: .color(.white), lineWidth: long ? 2 : 1)
        }
        let names = [0: "N", 90: "E", 180: "S", 270: "W"]
        for deg in stride(from: 0, to: 360, by: 30) {
            let t = names[deg] ?? String(deg / 10)
            var g = ctx
            let p = pt(Double(deg), r - 26)
            g.translateBy(x: p.x, y: p.y)
            g.rotate(by: .degrees(Double(deg) - hdg))
            g.draw(Text(t).font(.system(size: names[deg] != nil ? 17 : 15, weight: .bold)).foregroundColor(.white), at: .zero)
        }
        // Lubber mark and heading readout
        var lub = Path(); lub.move(to: CGPoint(x: c.x, y: c.y - r - 2)); lub.addLine(to: CGPoint(x: c.x, y: c.y - r + 14))
        ctx.stroke(lub, with: .color(.orange), lineWidth: 3)
        let hb = CGRect(x: c.x - 30, y: max(c.y - r - 30, 2), width: 60, height: 24)
        ctx.fill(Path(roundedRect: hb, cornerRadius: 3), with: .color(.black))
        ctx.stroke(Path(roundedRect: hb, cornerRadius: 3), with: .color(.gray), lineWidth: 1)
        ctx.draw(Text(String(format: "%03.0f°", hdg.rounded().truncatingRemainder(dividingBy: 360))).font(.system(size: 17, weight: .bold).monospacedDigit()).foregroundColor(.white),
                 at: CGPoint(x: hb.midX, y: hb.midY))

        if let s = st {
            // Bearing pointer to the next fix: cyan needle on the rim.
            var bp = Path()
            bp.move(to: pt(s.bearingMag, r + 2)); bp.addLine(to: pt(s.bearingMag, r - 30))
            ctx.stroke(bp, with: .color(.cyan), lineWidth: 2)
            var tri = Path()
            tri.move(to: pt(s.bearingMag, r + 12)); tri.addLine(to: pt(s.bearingMag - 4, r + 2)); tri.addLine(to: pt(s.bearingMag + 4, r + 2)); tri.closeSubpath()
            ctx.fill(tri, with: .color(.cyan))

            // Course pointer and deviation bar, in a frame rotated to the DTK.
            var g = ctx
            g.translateBy(x: c.x, y: c.y)
            g.rotate(by: .degrees(s.dtkMag - hdg))
            let dot = r * 0.17
            for k in [-2, -1, 1, 2] {
                let x = CGFloat(k) * dot
                g.stroke(Path(ellipseIn: CGRect(x: x - 4, y: -4, width: 8, height: 8)), with: .color(.white), lineWidth: 1.5)
            }
            var head = Path()
            head.move(to: CGPoint(x: 0, y: -r + 14)); head.addLine(to: CGPoint(x: -9, y: -r + 30)); head.addLine(to: CGPoint(x: 9, y: -r + 30)); head.closeSubpath()
            g.fill(head, with: .color(magenta))
            var shaft = Path()
            shaft.move(to: CGPoint(x: 0, y: -r + 28)); shaft.addLine(to: CGPoint(x: 0, y: -r * 0.5))
            shaft.move(to: CGPoint(x: 0, y: r * 0.5)); shaft.addLine(to: CGPoint(x: 0, y: r - 14))
            g.stroke(shaft, with: .color(magenta), lineWidth: 4)
            // Deviation: the bar sits toward the course (you right of course → bar left).
            let dx = CGFloat(-s.dots) * dot
            var bar = Path(); bar.move(to: CGPoint(x: dx, y: -r * 0.46)); bar.addLine(to: CGPoint(x: dx, y: r * 0.46))
            g.stroke(bar, with: .color(magenta), lineWidth: 4)
            // TO / FROM flag
            var flag = Path()
            let fy: CGFloat = s.toFlag ? -r * 0.3 : r * 0.3, dir: CGFloat = s.toFlag ? -1 : 1
            flag.move(to: CGPoint(x: dot * 1.5, y: fy + dir * 8)); flag.addLine(to: CGPoint(x: dot * 1.5 - 7, y: fy - dir * 4)); flag.addLine(to: CGPoint(x: dot * 1.5 + 7, y: fy - dir * 4)); flag.closeSubpath()
            g.fill(flag, with: .color(.white))
        }

        // Ownship
        var img = ctx.resolve(Image(systemName: "airplane"))
        img.shading = .color(.white)
        var g2 = ctx
        g2.translateBy(x: c.x, y: c.y)
        g2.rotate(by: .degrees(-90))
        g2.draw(img, in: CGRect(x: -16, y: -16, width: 32, height: 32))
    }
}
