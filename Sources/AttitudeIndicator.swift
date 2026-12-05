import SwiftUI
import CoreMotion
import CoreLocation

/// Phone-derived attitude, baro altitude, vertical speed and altimeter setting for the AI.
/// Not a certified instrument: phone sensors can be fooled by sustained turns and accelerations.
@MainActor
final class AttitudeStore: ObservableObject {
    static let shared = AttitudeStore()

    @Published private(set) var pitch = 0.0          // deg, nose up +
    @Published private(set) var roll = 0.0           // deg, right bank +
    @Published private(set) var slip = 0.0           // lateral specific force, g (ball: + = ball right)
    @Published private(set) var baroAltFt: Double?
    @Published private(set) var vsFPM: Double?
    @Published private(set) var sensorsOK = false
    /// "Phone sensors" (gyro + accelerometer) or bank/pitch computed from GPS turn rate and climb.
    @Published var useGPSAttitude = UserDefaults.standard.bool(forKey: "aiGPSAttitude") {
        didSet { UserDefaults.standard.set(useGPSAttitude, forKey: "aiGPSAttitude") }
    }
    @Published private(set) var altimeterInHg = 29.92
    @Published private(set) var altimeterSource = "STD"
    @Published var manualAltimeter: Double? = UserDefaults.standard.object(forKey: "aiManualAltimeter") as? Double {
        didSet { UserDefaults.standard.set(manualAltimeter, forKey: "aiManualAltimeter"); applyAltimeter() }
    }

    // MARK: GDL 39 (Connext) AHRS source
    /// True while the GDL 39's AHRS is driving pitch/roll/slip/heading (set by GDL39Manager when its
    /// "Use GDL 39 AHRS" switch is on and attitude is streaming). The phone sensors are suppressed.
    @Published private(set) var gdlActive = false
    /// GDL 39 heading, true/magnetic degrees (whichever the device reports); nil when not available.
    @Published private(set) var gdlHeadingTrue: Double?
    @Published private(set) var gdlHeadingMag: Double?

    private let motion = CMMotionManager()
    private let altimeter = CMAltimeter()
    private var users = 0
    /// Gravity direction (device frame) when the airplane is level: set with LEVEL. Default: phone upright, screen to the pilot.
    private var ref: SIMD3<Double>
    private var pressureKPa: Double?
    private var metarAltimeter: (inHg: Double, station: String, at: Date, where: CLLocationCoordinate2D)?
    private var altHistory: [(Date, Double)] = []
    private var lastCourse: (Date, Double)?
    private var turnRate = 0.0                    // deg/s, smoothed
    private var sensorPitch = 0.0, sensorRoll = 0.0

    init() {
        let a = UserDefaults.standard.array(forKey: "aiLevelRef") as? [Double]
        ref = a?.count == 3 ? SIMD3(a![0], a![1], a![2]) : SIMD3(0, -1, 0)
    }

    func start() {
        users += 1
        guard users == 1 else { return }
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 1.0 / 30
            motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] m, _ in
                guard let m else { return }
                let g = SIMD3(m.gravity.x, m.gravity.y, m.gravity.z)
                let u = SIMD3(m.userAcceleration.x, m.userAcceleration.y, m.userAcceleration.z)
                Task { @MainActor in self?.handleMotion(gravity: g, user: u) }
            }
        }
        if CMAltimeter.isRelativeAltitudeAvailable() {
            altimeter.startRelativeAltitudeUpdates(to: .main) { [weak self] d, _ in
                guard let p = d?.pressure.doubleValue else { return }
                Task { @MainActor in self?.handlePressure(p) }
            }
        }
    }

    func stop() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        motion.stopDeviceMotionUpdates()
        altimeter.stopRelativeAltitudeUpdates()
    }

    /// Takes the phone's current orientation as wings level, nose level.
    func level() {
        guard let g = motion.deviceMotion?.gravity else { return }
        let v = SIMD3(g.x, g.y, g.z)
        let n = (v * v).sum().squareRoot()
        guard n > 0.5 else { return }
        ref = v / n
        UserDefaults.standard.set([ref.x, ref.y, ref.z], forKey: "aiLevelRef")
    }

    private func handleMotion(gravity g: SIMD3<Double>, user: SIMD3<Double>) {
        sensorsOK = true
        // Airplane axes in the phone's frame: down = level gravity, forward = out the back of the phone, levelled.
        let d = ref
        var f = SIMD3<Double>(0, 0, -1) - ((SIMD3<Double>(0, 0, -1) * d).sum()) * d
        if (f * f).sum() < 0.05 {            // phone lying flat: forward is the top of the phone
            f = SIMD3<Double>(0, 1, 0) - ((SIMD3<Double>(0, 1, 0) * d).sum()) * d
        }
        f /= (f * f).sum().squareRoot()
        let r = SIMD3(d.y * f.z - d.z * f.y, d.z * f.x - d.x * f.z, d.x * f.y - d.y * f.x)   // right = down × forward
        let gx = (g * f).sum(), gy = (g * r).sum(), gz = (g * d).sum()
        sensorPitch = asin(max(-1, min(1, -gx))) * 180 / .pi
        sensorRoll = atan2(gy, gz) * 180 / .pi
        // Specific force sideways: in a coordinated turn it's ~0; skid/slip pushes the ball.
        let lateral = ((g + user) * r).sum()
        if !gdlActive {                     // GDL 39 AHRS, when active, owns pitch/roll/slip
            slip = slip * 0.85 + lateral * 0.15
            if !useGPSAttitude { pitch = sensorPitch; roll = sensorRoll }
        }
    }

    /// Feed one GDL 39 attitude frame. Overrides the phone's pitch/roll/slip and heading.
    func setGDLAttitude(_ a: Connext.Attitude) {
        gdlActive = true
        sensorsOK = true
        if a.rollValid { roll = a.rollDeg }
        if a.pitchValid { pitch = a.pitchDeg }
        slip = -a.lateralAccel              // lateral body accel (g) → inclinometer ball (+ = right)
        if a.trackValid {
            let h = (a.headingDeg + 360).truncatingRemainder(dividingBy: 360)
            if a.magneticHeading { gdlHeadingMag = h; gdlHeadingTrue = nil }
            else { gdlHeadingTrue = h; gdlHeadingMag = nil }
        }
    }

    /// Feed one GDL 39 pressure-altitude frame (feet @ 29.92). Corrected to the current altimeter setting.
    func setGDLBaroAltFeet(_ pressureAltFeet: Double) {
        guard gdlActive else { return }
        let indicated = pressureAltFeet + (altimeterInHg - 29.92) * 1000
        baroAltFt = indicated
        let now = Date()
        altHistory.append((now, indicated))
        altHistory.removeAll { now.timeIntervalSince($0.0) > 3 }
        if let first = altHistory.first, now.timeIntervalSince(first.0) > 1 {
            vsFPM = (indicated - first.1) / now.timeIntervalSince(first.0) * 60
        }
    }

    /// Stop using the GDL 39 AHRS; phone sensors resume on the next update.
    func clearGDL() {
        guard gdlActive else { return }
        gdlActive = false
        gdlHeadingTrue = nil; gdlHeadingMag = nil
        altHistory.removeAll()
    }

    private func handlePressure(_ kPa: Double) {
        pressureKPa = kPa
        updateBaro()
    }

    private func updateBaro() {
        guard !gdlActive else { return }    // GDL 39 pressure altitude is driving baroAltFt
        guard let p = pressureKPa else { return }
        let hPa = p * 10, set = altimeterInHg * 33.8639
        let alt = (1 - pow(hPa / set, 0.190284)) * 145_366.45
        baroAltFt = alt
        let now = Date()
        altHistory.append((now, alt))
        altHistory.removeAll { now.timeIntervalSince($0.0) > 3 }
        if let first = altHistory.first, now.timeIntervalSince(first.0) > 1 {
            vsFPM = (alt - first.1) / now.timeIntervalSince(first.0) * 60
        }
    }

    /// GPS-derived bank (turn rate) and flight-path angle; also vertical speed when there's no barometer.
    func gpsUpdate(_ loc: CLLocation?) {
        guard let loc else { return }
        let gsKt = max(loc.speed, 0) * 1.943_84
        if loc.course >= 0, loc.speed > 5 {
            if let last = lastCourse {
                let dt = loc.timestamp.timeIntervalSince(last.0)
                if dt > 0.2 && dt < 5 {
                    var dc = loc.course - last.1
                    if dc > 180 { dc -= 360 }; if dc < -180 { dc += 360 }
                    turnRate = turnRate * 0.5 + dc / dt * 0.5
                }
            }
            lastCourse = (loc.timestamp, loc.course)
        }
        if baroAltFt == nil, loc.verticalAccuracy >= 0 {
            let now = loc.timestamp, alt = loc.altitude * 3.28084
            altHistory.append((now, alt))
            altHistory.removeAll { now.timeIntervalSince($0.0) > 6 }
            if let first = altHistory.first, now.timeIntervalSince(first.0) > 2 { vsFPM = (alt - first.1) / now.timeIntervalSince(first.0) * 60 }
        }
        if useGPSAttitude && !gdlActive {
            let v = gsKt * 0.514_444
            roll = gsKt > 30 ? atan(v * turnRate * .pi / 180 / 9.81) * 180 / .pi : 0
            pitch = gsKt > 30 ? atan((vsFPM ?? 0) / (gsKt * 101.27)) * 180 / .pi : 0
        }
        refreshAltimeter(near: loc.coordinate)
    }

    /// Nearest current METAR altimeter setting (refreshed every 10 min or 15 NM), unless one was typed in.
    private func refreshAltimeter(near c: CLLocationCoordinate2D) {
        if let m = metarAltimeter, Date().timeIntervalSince(m.at) < 600, RouteGeometry.nm(m.where, c) < 15 { return }
        metarAltimeter = (metarAltimeter?.inHg ?? 29.92, metarAltimeter?.station ?? "", Date(), c)    // throttle while fetching
        guard NetGate.allows(.metar) else { return }
        Task {
            guard let ms = try? await MetarService.fetch(near: (c.latitude, c.longitude), radiusDeg: 0.7) else { return }
            let best = ms.compactMap { m -> (Metar, Double, Double)? in
                guard let a = m.altimeterInHg, let la = m.lat, let lo = m.lon else { return nil }
                return (m, a, RouteGeometry.nm(c, .init(latitude: la, longitude: lo)))
            }.min { $0.2 < $1.2 }
            if let b = best {
                metarAltimeter = (b.1, b.0.icaoId, Date(), c)
                applyAltimeter()
            }
        }
    }

    private func applyAltimeter() {
        if let m = manualAltimeter { altimeterInHg = m; altimeterSource = "SET" }
        else if let m = metarAltimeter, !m.station.isEmpty { altimeterInHg = m.inHg; altimeterSource = m.station }
        else { altimeterInHg = 29.92; altimeterSource = "STD" }
        updateBaro()
    }
}

/// Primary-flight-display style attitude indicator with speed and altitude tapes, track, CDI, vertical
/// deviation, flight director command bars and optional HITS pathway boxes.
struct AttitudeIndicatorView: View {
    @ObservedObject private var att = AttitudeStore.shared
    @ObservedObject private var tracker = LocationTracker.shared
    @ObservedObject private var nav = HSINav.shared
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @ObservedObject private var winds = WindsStore.shared
    @AppStorage("routeAltitude") private var routeAlt = 0.0
    @AppStorage("aiBoxes") private var showBoxes = false
    @AppStorage("mapShowHSI") private var showHSI = false
    @AppStorage("mapShowAI") private var showAI = false
    var showPanelToggles = false
    @State private var editingBaro = false
    @State private var baroText = ""

    private let magenta = Color(uiColor: AeroColor.magenta)
    private let sky = Color(red: 0.16, green: 0.42, blue: 0.86)
    private let ground = Color(red: 0.50, green: 0.33, blue: 0.14)

    // MARK: derived flight data

    private var magVar: Double { Double(tracker.location.flatMap { AeroStore.shared.magVar(near: $0.coordinate) } ?? 0) }
    private var gsKt: Double { max(tracker.location?.speed ?? 0, 0) * 1.943_84 }
    private var trackMag: Double? {
        guard let l = tracker.location, l.course >= 0, l.speed > 2.5 else { return nil }
        return (l.course + magVar + 360).truncatingRemainder(dividingBy: 360)
    }
    private var altitude: (ft: Double, source: String)? {
        if let b = att.baroAltFt { return (b, "BARO") }
        if let l = tracker.location, l.verticalAccuracy >= 0 { return (l.altitude * 3.28084, "GPS") }
        return nil
    }
    /// Indicated airspeed estimate: GPS ground velocity minus forecast wind gives TAS, then ~2%/1,000 ft to IAS.
    private var airspeed: (kt: Double, label: String) {
        guard let l = tracker.location, l.course >= 0, l.speed > 2.5, let alt = altitude?.ft,
              let w = winds.wind(at: l.coordinate, altitude: alt) else { return (gsKt, "GS") }
        let c = l.course * .pi / 180, wd = (w.dir + 180) * .pi / 180
        let ve = gsKt * sin(c) - w.spd * sin(wd), vn = gsKt * cos(c) - w.spd * cos(wd)
        let tas = (ve * ve + vn * vn).squareRoot()
        return (tas / (1 + 0.02 * alt / 1000), "IAS≈")
    }
    private var navState: HSINav.State? { nav.state(tracker.location, route: app.route, approach: app.approach) }

    /// Approach glidepath: 3° to 50 ft over the missed-approach point (usually the threshold) of the loaded approach.
    private var glidepath: (map: CLLocationCoordinate2D, elev: Double)? {
        guard let ap = app.approach, let m = ap.legs.first(where: { $0.role == "M" }) else { return nil }
        return (m.coordinate, TerrainProfileStore.shared.destElev)
    }
    private func gpAltitude(at c: CLLocationCoordinate2D) -> Double? {
        guard let g = glidepath else { return nil }
        return g.elev + 50 + tan(3 * Double.pi / 180) * RouteGeometry.nm(c, g.map) * 6076.12
    }

    /// Vertical deviation: (dots, approach?) — + means you're above the path.
    private func vertical(_ st: HSINav.State?) -> (dots: Double, approach: Bool)? {
        guard let st, let alt = altitude?.ft, let p = tracker.location?.coordinate else { return nil }
        if st.phase == .approach, let gp = gpAltitude(at: p), let g = glidepath {
            let distFt = RouteGeometry.nm(p, g.map) * 6076.12
            let full = min(max(tan(0.7 * Double.pi / 180) * distFt, 148), 492)       // 0.7° full scale, 148–492 ft
            return (max(-2.4, min(2.4, (alt - gp) / full * 2)), true)
        }
        guard routeAlt > 0 else { return nil }
        return (max(-2.4, min(2.4, (alt - routeAlt) / 1000 * 2)), false)          // 500 ft per dot
    }

    /// Flight-director commands (bank, pitch) to get onto the course and the planned altitude / glidepath.
    private func command(_ st: HSINav.State?) -> (bank: Double, pitch: Double)? {
        guard let st, let trk = trackMag, gsKt > 30, let alt = altitude?.ft else { return nil }
        let intercept = max(-30, min(30, st.xtkNM / st.fullScale * 30))
        var err = st.dtkMag - intercept - trk
        while err > 180 { err -= 360 }; while err < -180 { err += 360 }
        let maxBank = min(25, gsKt / 10 + 7)                                     // about standard rate
        let bank = max(-maxBank, min(maxBank, err * 1.5))
        var vsWanted: Double
        if st.phase == .approach, let p = tracker.location?.coordinate, let gp = gpAltitude(at: p) {
            vsWanted = -gsKt * 101.27 * tan(3 * Double.pi / 180) + (gp - alt) * 2
        } else if routeAlt > 0 {
            vsWanted = (routeAlt - alt) * 1.5
        } else { return (bank, att.pitch) }
        vsWanted = max(-1000, min(aircraft.profile.climbFPMSeaLevel, vsWanted))
        let fpaWanted = atan(vsWanted / (gsKt * 101.27)) * 180 / .pi
        let fpaNow = atan((att.vsFPM ?? 0) / (gsKt * 101.27)) * 180 / .pi
        return (bank, max(-10, min(15, att.pitch + fpaWanted - fpaNow)))
    }

    // MARK: view

    var body: some View {
        let st = navState
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in drawAttitude(&ctx, size, st) }
                Canvas { ctx, size in drawTapes(&ctx, size, st) }
                controls
                    .padding(.top, 34).padding(.leading, 72)
                Color.clear
                    .frame(width: 96, height: 44)
                    .contentShape(Rectangle())
                    .position(x: geo.size.width - 48, y: geo.size.height - 22)
                    .onTapGesture { baroText = String(format: "%.2f", att.altimeterInHg); editingBaro = true }
            }
            .clipped()
        }
        .background(Color.black)
        .onAppear { att.start(); tracker.start(); att.gpsUpdate(tracker.location); nav.update(tracker.location, route: app.route) }
        .onDisappear { att.stop(); tracker.stop() }
        .onReceive(tracker.$location) { att.gpsUpdate($0); nav.update($0, route: app.route) }
        .alert("Altimeter setting", isPresented: $editingBaro) {
            TextField("inHg", text: $baroText).keyboardType(.decimalPad)
            Button("Set") {
                if let v = Double(baroText.replacingOccurrences(of: ",", with: ".")), (27.5...31.5).contains(v) { att.manualAltimeter = v }
            }
            Button("Use nearest METAR") { att.manualAltimeter = nil }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Current: \(String(format: "%.2f", att.altimeterInHg)) inHg (\(att.altimeterSource))")
        }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            chip("BOX", on: showBoxes) { showBoxes.toggle() }
            chip("LEVEL", on: false) { att.level() }
            chip(att.useGPSAttitude ? "ATT GPS" : "ATT SNS", on: att.useGPSAttitude) { att.useGPSAttitude.toggle() }
            if showPanelToggles {
                chip("AI", on: showAI) { withAnimation { showAI.toggle() } }
                chip("HSI", on: showHSI) { withAnimation { showHSI.toggle() } }
            }
        }
    }

    private func chip(_ t: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.system(size: 10, weight: .heavy))
                .padding(.horizontal, 7).padding(.vertical, 4)
                .foregroundStyle(on ? Color.black : .white)
                .background(on ? Color.cyan : Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.gray, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }

    // MARK: drawing

    private struct Geo {
        let size: CGSize
        let left: CGFloat = 64, right: CGFloat = 70, topH: CGFloat = 28, bottomH: CGFloat = 30
        var center: CGPoint { CGPoint(x: left + (size.width - left - right) / 2, y: topH + (size.height - topH - bottomH) * 0.45) }
        /// Focal length in points: ~40° of pitch fills the attitude area.
        var f: CGFloat { (size.height - topH - bottomH) / (2 * CGFloat(tan(20 * Double.pi / 180))) }
    }

    private func drawAttitude(_ ctx: inout GraphicsContext, _ size: CGSize, _ st: HSINav.State?) {
        let G = Geo(size: size), c = G.center, f = G.f
        let pitch = att.pitch, roll = att.roll
        func py(_ deg: Double) -> CGFloat { f * CGFloat(tan(max(-80, min(80, deg)) * .pi / 180)) }

        // Horizon, sky and ground, rotated with bank.
        var w = ctx
        w.translateBy(x: c.x, y: c.y)
        w.rotate(by: .degrees(-roll))
        let big: CGFloat = max(size.width, size.height) * 2
        let hy = py(pitch)
        w.fill(Path(CGRect(x: -big, y: -big * 2 + hy, width: big * 2, height: big * 2)), with: .color(sky))
        w.fill(Path(CGRect(x: -big, y: hy, width: big * 2, height: big * 2)), with: .color(ground))
        var hl = Path(); hl.move(to: CGPoint(x: -big, y: hy)); hl.addLine(to: CGPoint(x: big, y: hy))
        w.stroke(hl, with: .color(.white), lineWidth: 1.5)
        // Pitch ladder
        for p in stride(from: -30.0, through: 30.0, by: 2.5) where p != 0 {
            let y = py(pitch - p)
            guard abs(y) < size.height * 0.42 else { continue }
            let major = p.truncatingRemainder(dividingBy: 5) == 0
            let half: CGFloat = p.truncatingRemainder(dividingBy: 10) == 0 ? 46 : major ? 26 : 12
            var l = Path(); l.move(to: CGPoint(x: -half, y: y)); l.addLine(to: CGPoint(x: half, y: y))
            w.stroke(l, with: .color(.white), lineWidth: 1.5)
            if p.truncatingRemainder(dividingBy: 5) == 0 && abs(p).truncatingRemainder(dividingBy: 10) == 0 || abs(p) == 5 {
                let t = Text(String(Int(abs(p)))).font(.system(size: 11, weight: .bold)).foregroundColor(.white)
                w.draw(t, at: CGPoint(x: -half - 12, y: y)); w.draw(t, at: CGPoint(x: half + 12, y: y))
            }
        }

        // HITS pathway boxes along the route, ahead of you.
        if showBoxes, let st, let p = tracker.location?.coordinate, let alt = altitude?.ft {
            let hdgTrue = (att.gdlHeadingTrue ?? tracker.heading ?? (tracker.location?.course ?? 0))
            for b in pathwayBoxes(st, from: p).reversed() {
                let half: (w: Double, h: Double) = st.phase == .approach ? (200, 100) : st.phase == .terminal ? (400, 150) : (600, 200)
                let corners = [(-half.w, half.h), (half.w, half.h), (half.w, -half.h), (-half.w, -half.h)].compactMap { o -> CGPoint? in
                    project(b.coord, b.alt, offsetRight: o.0, offsetUp: o.1, courseTrue: b.course, from: p, alt: alt, heading: hdgTrue, center: c, f: f)
                }
                guard corners.count == 4 else { continue }
                var path = Path(); path.addLines(corners); path.closeSubpath()
                ctx.stroke(path, with: .color(magenta), lineWidth: 2)
            }
        }

        // Bank scale (fixed) and sky pointer (turns with the horizon).
        let R = min(f * 0.62, (size.height - G.topH - G.bottomH) * 0.42)
        var arc = Path(); arc.addArc(center: c, radius: R, startAngle: .degrees(-150), endAngle: .degrees(-30), clockwise: false)
        ctx.stroke(arc, with: .color(.white), lineWidth: 1.5)
        for b in [-60.0, -45, -30, -20, -10, 10, 20, 30, 45, 60] {
            let a = (b - 90) * .pi / 180
            let len: CGFloat = abs(b) == 30 || abs(b) == 60 ? 12 : 7
            var t = Path()
            t.move(to: CGPoint(x: c.x + R * CGFloat(cos(a)), y: c.y + R * CGFloat(sin(a))))
            t.addLine(to: CGPoint(x: c.x + (R + len) * CGFloat(cos(a)), y: c.y + (R + len) * CGFloat(sin(a))))
            ctx.stroke(t, with: .color(.white), lineWidth: 2)
        }
        var zero = Path()
        zero.move(to: CGPoint(x: c.x, y: c.y - R - 1)); zero.addLine(to: CGPoint(x: c.x - 7, y: c.y - R - 12)); zero.addLine(to: CGPoint(x: c.x + 7, y: c.y - R - 12)); zero.closeSubpath()
        ctx.fill(zero, with: .color(.white))
        var sp = ctx
        sp.translateBy(x: c.x, y: c.y)
        sp.rotate(by: .degrees(-roll))
        var ptr = Path()
        ptr.move(to: CGPoint(x: 0, y: -R + 1)); ptr.addLine(to: CGPoint(x: -8, y: -R + 14)); ptr.addLine(to: CGPoint(x: 8, y: -R + 14)); ptr.closeSubpath()
        sp.fill(ptr, with: .color(.white))
        // Slip/skid bar under the pointer
        let sx = CGFloat(max(-1, min(1, att.slip / 0.2))) * 14
        sp.fill(Path(CGRect(x: -9 + sx, y: -R + 16, width: 18, height: 4)), with: .color(.white))

        // Flight director command bars (magenta), relative to the airplane symbol.
        if let cmd = command(st) {
            var fd = ctx
            fd.translateBy(x: c.x, y: c.y - CGFloat(cmd.pitch - pitch) * f * .pi / 180)
            fd.rotate(by: .degrees(cmd.bank - roll))
            for s: CGFloat in [-1, 1] {
                var bar = Path()
                bar.move(to: CGPoint(x: 0, y: 0)); bar.addLine(to: CGPoint(x: s * 78, y: 22)); bar.addLine(to: CGPoint(x: s * 78, y: 30)); bar.closeSubpath()
                fd.fill(bar, with: .color(magenta))
                fd.stroke(bar, with: .color(.black.opacity(0.6)), lineWidth: 0.8)
            }
        }
        // Airplane symbol (fixed): yellow chevrons and wing bars.
        for s: CGFloat in [-1, 1] {
            var wing = Path()
            wing.move(to: CGPoint(x: c.x, y: c.y)); wing.addLine(to: CGPoint(x: c.x + s * 64, y: c.y + 20)); wing.addLine(to: CGPoint(x: c.x + s * 46, y: c.y + 20)); wing.closeSubpath()
            ctx.fill(wing, with: .color(.yellow))
            ctx.stroke(wing, with: .color(.black), lineWidth: 1)
            let bar = CGRect(x: s < 0 ? c.x - 128 : c.x + 98, y: c.y - 3, width: 30, height: 6)
            ctx.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(.yellow))
            ctx.stroke(Path(roundedRect: bar, cornerRadius: 2), with: .color(.black), lineWidth: 1)
        }
        if !att.sensorsOK && !att.useGPSAttitude {
            ctx.draw(Text("ATTITUDE SENSORS UNAVAILABLE").font(.system(size: 12, weight: .heavy)).foregroundColor(.red), at: CGPoint(x: c.x, y: c.y + 50))
        }
    }

    /// Box centers along the route ahead: (position, target altitude, leg course true).
    private func pathwayBoxes(_ st: HSINav.State, from p: CLLocationCoordinate2D) -> [(coord: CLLocationCoordinate2D, alt: Double, course: Double)] {
        let pts = app.route.compactMap(\.coordinate)
        guard pts.count == app.route.count, nav.activeTo < pts.count else { return [] }
        let step = st.phase == .approach ? 0.3 : 0.5, count = 7
        var out: [(CLLocationCoordinate2D, Double, Double)] = []
        var leg = nav.activeTo
        var a = pts[leg - 1], b = pts[leg]
        var along = HSINav.trackDistances(p, a, b).along
        var length = RouteGeometry.nm(a, b)
        var target = along + step
        while out.count < count && leg < pts.count {
            if target <= length {
                let t = max(0, target / max(length, 0.001))
                let c = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t, longitude: a.longitude + (b.longitude - a.longitude) * t)
                let alt = (st.phase == .approach ? gpAltitude(at: c) : nil) ?? (routeAlt > 0 ? routeAlt : altitude?.ft ?? 0)
                out.append((c, alt, RoutePlanner.bearing(a, b)))
                target += step
            } else {
                target -= length
                leg += 1
                guard leg < pts.count else { break }
                a = pts[leg - 1]; b = pts[leg]; length = RouteGeometry.nm(a, b); along = 0
            }
        }
        _ = along
        return out.map { (coord: $0.0, alt: $0.1, course: $0.2) }
    }

    /// Projects a point (offset sideways/up from a box center, perpendicular to the course) onto the screen.
    private func project(_ c: CLLocationCoordinate2D, _ boxAlt: Double, offsetRight: Double, offsetUp: Double, courseTrue: Double,
                         from p: CLLocationCoordinate2D, alt: Double, heading: Double, center: CGPoint, f: CGFloat) -> CGPoint? {
        let k = Double.pi / 180
        var n = (c.latitude - p.latitude) * 60 * 6076.12
        var e = (c.longitude - p.longitude) * 60 * 6076.12 * cos(p.latitude * k)
        n += -sin(courseTrue * k) * offsetRight
        e += cos(courseTrue * k) * offsetRight
        let u = boxAlt + offsetUp - alt
        let psi = heading * k, th = att.pitch * k, ph = att.roll * k
        let fwd = n * cos(psi) + e * sin(psi), right = -n * sin(psi) + e * cos(psi)
        let fwd2 = fwd * cos(th) + u * sin(th), up2 = -fwd * sin(th) + u * cos(th)
        guard fwd2 > 50 else { return nil }
        let rc = right * cos(ph) - up2 * sin(ph), uc = right * sin(ph) + up2 * cos(ph)
        return CGPoint(x: center.x + f * CGFloat(rc / fwd2), y: center.y - f * CGFloat(uc / fwd2))
    }

    private func drawTapes(_ ctx: inout GraphicsContext, _ size: CGSize, _ st: HSINav.State?) {
        let G = Geo(size: size), c = G.center
        let tapeTop = G.topH + 4, tapeBottom = size.height - G.bottomH - 4
        let p = aircraft.profile

        // Track / heading strip at the top.
        let topRect = CGRect(x: 0, y: 0, width: size.width, height: G.topH)
        ctx.fill(Path(topRect), with: .color(.black.opacity(0.45)))
        let trk = att.gdlHeadingMag ?? trackMag ?? tracker.magneticHeading
        if let t = trk {
            let pxPerDeg: CGFloat = 4
            for d in stride(from: Int(t) - 40, through: Int(t) + 40, by: 1) where d % 5 == 0 {
                let x = c.x + CGFloat(Double(d) - t) * pxPerDeg
                var tick = Path(); tick.move(to: CGPoint(x: x, y: G.topH)); tick.addLine(to: CGPoint(x: x, y: G.topH - (d % 10 == 0 ? 7 : 4)))
                ctx.stroke(tick, with: .color(.white), lineWidth: 1)
                if d % 10 == 0 && abs(Double(d) - t) > 14 {
                    let v = ((d % 360) + 360) % 360
                    ctx.draw(Text(String(format: "%03d", v == 0 ? 360 : v)).font(.system(size: 10, weight: .semibold)).foregroundColor(.white), at: CGPoint(x: x, y: 10))
                }
            }
            let lbl = (att.gdlHeadingMag == nil && trackMag != nil) ? "TRK" : "HDG"
            let box = CGRect(x: c.x - 40, y: 2, width: 80, height: 20)
            ctx.fill(Path(roundedRect: box, cornerRadius: 3), with: .color(.black))
            ctx.stroke(Path(roundedRect: box, cornerRadius: 3), with: .color(.gray), lineWidth: 1)
            ctx.draw(Text(lbl).font(.system(size: 9, weight: .heavy)).foregroundColor(magenta), at: CGPoint(x: box.minX + 14, y: box.midY))
            ctx.draw(Text(String(format: "%03.0f°", t.rounded())).font(.system(size: 15, weight: .bold).monospacedDigit()).foregroundColor(magenta), at: CGPoint(x: box.midX + 10, y: box.midY))
            // Desired track bug
            if let s = st {
                var d = s.dtkMag - t; while d > 180 { d -= 360 }; while d < -180 { d += 360 }
                let x = c.x + CGFloat(max(-40, min(40, d))) * pxPerDeg
                var bug = Path(); bug.move(to: CGPoint(x: x, y: G.topH)); bug.addLine(to: CGPoint(x: x - 5, y: G.topH - 7)); bug.addLine(to: CGPoint(x: x + 5, y: G.topH - 7)); bug.closeSubpath()
                ctx.fill(bug, with: .color(magenta))
            }
        }

        // Airspeed tape (left)
        let spd = airspeed
        let ktPx = (tapeBottom - tapeTop) / 60
        let tapeL = CGRect(x: 0, y: tapeTop, width: G.left, height: tapeBottom - tapeTop)
        ctx.fill(Path(tapeL), with: .color(.black.opacity(0.4)))
        var tc = ctx
        tc.clip(to: Path(tapeL))
        func sy(_ kt: Double) -> CGFloat { c.y - CGFloat(kt - spd.kt) * ktPx }
        func band(_ a: Double, _ b: Double, _ col: Color, _ x: CGFloat, _ wd: CGFloat) {
            guard b > a else { return }
            tc.fill(Path(CGRect(x: x, y: sy(b), width: wd, height: sy(a) - sy(b))), with: .color(col))
        }
        band(0, p.vso, .red, G.left - 7, 7)
        band(p.vso, p.vfe, .white, G.left - 7, 4)
        band(p.vs1, p.vno, .green, G.left - 4, 4)
        band(p.vno, p.vne, .yellow, G.left - 7, 7)
        band(p.vne, p.vne + 200, .red, G.left - 7, 7)
        var redline = Path(); redline.move(to: CGPoint(x: G.left - 16, y: sy(p.vne))); redline.addLine(to: CGPoint(x: G.left, y: sy(p.vne)))
        tc.stroke(redline, with: .color(.red), lineWidth: 3)
        for k in stride(from: max(0, Int(spd.kt) - 40) / 10 * 10, through: Int(spd.kt) + 40, by: 5) {
            let y = sy(Double(k))
            var t = Path(); t.move(to: CGPoint(x: G.left - (k % 10 == 0 ? 16 : 11), y: y)); t.addLine(to: CGPoint(x: G.left - 7, y: y))
            tc.stroke(t, with: .color(.white), lineWidth: 1.2)
            if k % 10 == 0 { tc.draw(Text("\(k)").font(.system(size: 13, weight: .semibold)).foregroundColor(.white), at: CGPoint(x: G.left - 20, y: y), anchor: .trailing) }
        }
        let sBox = CGRect(x: 0, y: c.y - 15, width: G.left - 6, height: 30)
        ctx.fill(pointer(sBox, right: true), with: .color(.black))
        ctx.stroke(pointer(sBox, right: true), with: .color(.white), lineWidth: 1.2)
        ctx.draw(Text("\(Int(spd.kt.rounded()))").font(.system(size: 20, weight: .bold).monospacedDigit()).foregroundColor(.white), at: CGPoint(x: sBox.midX, y: sBox.midY))
        ctx.draw(Text(spd.label).font(.system(size: 8, weight: .heavy)).foregroundColor(.gray), at: CGPoint(x: G.left / 2, y: tapeTop + 8))

        // Altitude tape (right) with target altitude and vertical speed.
        let altX = size.width - G.right
        let tapeR = CGRect(x: altX, y: tapeTop, width: G.right, height: tapeBottom - tapeTop)
        ctx.fill(Path(tapeR), with: .color(.black.opacity(0.4)))
        if let a = altitude {
            let ftPx = (tapeBottom - tapeTop) / 600
            var ac = ctx
            ac.clip(to: Path(tapeR))
            func ay(_ ft: Double) -> CGFloat { c.y - CGFloat(ft - a.ft) * ftPx }
            for k in stride(from: (Int(a.ft) - 400) / 100 * 100, through: Int(a.ft) + 400, by: 20) {
                let y = ay(Double(k))
                var t = Path(); t.move(to: CGPoint(x: altX, y: y)); t.addLine(to: CGPoint(x: altX + (k % 100 == 0 ? 12 : 6), y: y))
                ac.stroke(t, with: .color(.white), lineWidth: 1.2)
                if k % 100 == 0 { ac.draw(Text("\(k)").font(.system(size: 12, weight: .semibold)).foregroundColor(.white), at: CGPoint(x: altX + 16, y: y), anchor: .leading) }
            }
            if routeAlt > 0 {
                let by = min(max(ay(routeAlt), tapeTop), tapeBottom)
                ac.fill(Path(CGRect(x: altX, y: by - 6, width: 5, height: 12)), with: .color(.cyan))
            }
            let aBox = CGRect(x: altX + 6, y: c.y - 15, width: G.right - 6, height: 30)
            ctx.fill(pointer(aBox, right: false), with: .color(.black))
            ctx.stroke(pointer(aBox, right: false), with: .color(.white), lineWidth: 1.2)
            ctx.draw(Text("\(Int((a.ft / 10).rounded() * 10))").font(.system(size: 17, weight: .bold).monospacedDigit()).foregroundColor(.white), at: CGPoint(x: aBox.midX + 2, y: aBox.midY))
            ctx.draw(Text(a.source).font(.system(size: 8, weight: .heavy)).foregroundColor(.gray), at: CGPoint(x: altX + G.right / 2, y: tapeBottom - 6))
            if let vs = att.vsFPM, abs(vs) > 50 {
                ctx.draw(Text(String(format: "%@%d", vs > 0 ? "↑" : "↓", Int(abs(vs) / 10) * 10)).font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundColor(.white),
                         at: CGPoint(x: altX + G.right / 2, y: c.y + (vs > 0 ? -26 : 26)))
            }
        }
        // Target altitude (top right, cyan)
        if routeAlt > 0 {
            ctx.draw(Text("\(Int(routeAlt))").font(.system(size: 15, weight: .bold).monospacedDigit()).foregroundColor(.cyan), at: CGPoint(x: altX + G.right / 2, y: tapeTop + 10))
        }

        // Vertical deviation (VNAV chevron 500 ft/dot, or glidepath diamond 0.35°/dot) just left of the altitude tape.
        if let v = vertical(st) {
            let x = altX - 12, dot: CGFloat = 22
            for k in [-2, -1, 1, 2] {
                ctx.stroke(Path(ellipseIn: CGRect(x: x - 4, y: c.y + CGFloat(k) * dot - 4, width: 8, height: 8)), with: .color(.white), lineWidth: 1.3)
            }
            var mid = Path(); mid.move(to: CGPoint(x: x - 7, y: c.y)); mid.addLine(to: CGPoint(x: x + 7, y: c.y))
            ctx.stroke(mid, with: .color(.white), lineWidth: 1.5)
            let y = c.y + CGFloat(v.dots) * dot          // above the path → indicator below center
            var sym = Path()
            if v.approach {
                sym.move(to: CGPoint(x: x, y: y - 8)); sym.addLine(to: CGPoint(x: x + 6, y: y)); sym.addLine(to: CGPoint(x: x, y: y + 8)); sym.addLine(to: CGPoint(x: x - 6, y: y)); sym.closeSubpath()
            } else {
                sym.move(to: CGPoint(x: x + 6, y: y - 7)); sym.addLine(to: CGPoint(x: x - 6, y: y)); sym.addLine(to: CGPoint(x: x + 6, y: y + 7))
            }
            if v.approach { ctx.fill(sym, with: .color(magenta)) } else { ctx.stroke(sym, with: .color(magenta), lineWidth: 3) }
            ctx.draw(Text(v.approach ? "GP" : "V").font(.system(size: 9, weight: .heavy)).foregroundColor(magenta), at: CGPoint(x: x, y: c.y - 2 * dot - 14))
        }

        // Bottom strip: GS, CDI, altimeter setting.
        let by = size.height - G.bottomH
        ctx.fill(Path(CGRect(x: 0, y: by, width: size.width, height: G.bottomH)), with: .color(.black.opacity(0.75)))
        ctx.draw(Text("GS").font(.system(size: 10, weight: .heavy)).foregroundColor(.white), at: CGPoint(x: 14, y: by + 15))
        ctx.draw(Text("\(Int(gsKt.rounded()))").font(.system(size: 18, weight: .bold).monospacedDigit()).foregroundColor(magenta), at: CGPoint(x: 28, y: by + 15), anchor: .leading)
        ctx.draw(Text("KT").font(.system(size: 9, weight: .bold)).foregroundColor(magenta), at: CGPoint(x: 66, y: by + 17), anchor: .leading)
        let baroRect = CGRect(x: size.width - 92, y: by + 3, width: 88, height: G.bottomH - 6)
        ctx.stroke(Path(roundedRect: baroRect, cornerRadius: 3), with: .color(.cyan), lineWidth: 1.2)
        ctx.draw(Text(String(format: "%.2f", att.altimeterInHg)).font(.system(size: 16, weight: .bold).monospacedDigit()).foregroundColor(.cyan),
                 at: CGPoint(x: baroRect.midX - 8, y: baroRect.midY))
        ctx.draw(Text("IN").font(.system(size: 8, weight: .bold)).foregroundColor(.cyan), at: CGPoint(x: baroRect.maxX - 10, y: baroRect.midY + 2))
        ctx.draw(Text(att.altimeterSource).font(.system(size: 7, weight: .bold)).foregroundColor(.gray), at: CGPoint(x: baroRect.midX, y: by - 6))

        // CDI (bottom center)
        if let s = st {
            let dot: CGFloat = 20, y = by - 16
            let back = CGRect(x: c.x - 2.7 * dot, y: y - 10, width: 5.4 * dot, height: 20)
            ctx.fill(Path(roundedRect: back, cornerRadius: 4), with: .color(.black.opacity(0.45)))
            for k in [-2, -1, 1, 2] { ctx.stroke(Path(ellipseIn: CGRect(x: c.x + CGFloat(k) * dot - 4, y: y - 4, width: 8, height: 8)), with: .color(.white), lineWidth: 1.3) }
            var m = Path(); m.move(to: CGPoint(x: c.x, y: y - 8)); m.addLine(to: CGPoint(x: c.x, y: y + 8))
            ctx.stroke(m, with: .color(.white), lineWidth: 1.5)
            let x = c.x - CGFloat(s.dots) * dot              // right of course → needle left (fly left)
            var d = Path(); d.move(to: CGPoint(x: x, y: y - 8)); d.addLine(to: CGPoint(x: x + 6, y: y)); d.addLine(to: CGPoint(x: x, y: y + 8)); d.addLine(to: CGPoint(x: x - 6, y: y)); d.closeSubpath()
            ctx.fill(d, with: .color(magenta))
            ctx.draw(Text("GPS").font(.system(size: 10, weight: .heavy)).foregroundColor(magenta), at: CGPoint(x: c.x - 3.2 * dot, y: by + 15))
            ctx.draw(Text(s.phase.rawValue).font(.system(size: 10, weight: .heavy)).foregroundColor(magenta), at: CGPoint(x: c.x + 3.2 * dot, y: by + 15))
            ctx.draw(Text("→\(s.to.id)").font(.system(size: 10, weight: .heavy)).foregroundColor(.white), at: CGPoint(x: c.x, y: by + 15))
        }
    }

    /// Readout box with a point toward the tape's center line.
    private func pointer(_ r: CGRect, right: Bool) -> Path {
        var p = Path()
        if right {
            p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX - 8, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
            p.addLine(to: CGPoint(x: r.maxX - 8, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        } else {
            p.move(to: CGPoint(x: r.maxX, y: r.minY)); p.addLine(to: CGPoint(x: r.minX + 8, y: r.minY)); p.addLine(to: CGPoint(x: r.minX, y: r.midY))
            p.addLine(to: CGPoint(x: r.minX + 8, y: r.maxY)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        }
        p.closeSubpath()
        return p
    }
}
