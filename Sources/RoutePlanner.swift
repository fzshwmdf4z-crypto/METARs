import SwiftUI
import CoreLocation

struct AltitudeOption: Identifiable {
    let altitude: Double
    let minutes: Double
    let fuel: Double
    let avgWind: (dir: Double, spd: Double)?
    let avgGS: Double
    let feasible: Bool
    var id: Double { altitude }
}

struct RoutePlan {
    let distanceNM: Double
    let trueCourse: Double
    let magCourse: Double
    let magVar: Double              // +W
    let options: [AltitudeOption]
    let best: AltitudeOption?
    let fastest: AltitudeOption?
    let usableAfterReserve: Double
}

enum RoutePlanner {
    /// Hemispheric VFR cruising altitudes (14 CFR 91.159) from 3,500 ft to the ceiling.
    static func vfrAltitudes(magCourse: Double, ceiling: Double) -> [Double] {
        let eastbound = magCourse >= 0 && magCourse < 180
        var alts: [Double] = []
        var a = eastbound ? 3500.0 : 4500.0
        while a <= ceiling + 1 { alts.append(a); a += 2000 }
        return alts
    }

    static func windTriangle(course: Double, tas: Double, wind: (dir: Double, spd: Double)?) -> Double {
        guard let w = wind, w.spd > 0 else { return tas }
        let rel = (w.dir - course) * .pi / 180
        let cross = w.spd * sin(rel), head = w.spd * cos(rel)
        guard abs(cross) < tas else { return max(tas - w.spd, 5) }
        let wca = asin(cross / tas)
        return max(tas * cos(wca) - head, 5)
    }

    static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let φ1 = a.latitude * .pi / 180, φ2 = b.latitude * .pi / 180, Δλ = (b.longitude - a.longitude) * .pi / 180
        let y = sin(Δλ) * cos(φ2), x = cos(φ1) * sin(φ2) - sin(φ1) * cos(φ2) * cos(Δλ)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    static func magVar(_ s: String?) -> Double {
        guard let s, let n = Double(s.filter { $0.isNumber || $0 == "." }) else { return 0 }
        return s.uppercased().hasSuffix("E") ? -n : n       // west is added to true
    }

    @MainActor
    static func plan(route: [NASRIndexEntry], depElev: Double, destElev: Double, magVarText: String?,
                     profile p: AircraftProfile, winds: WindsStore) -> RoutePlan? {
        let pts = route.compactMap { e -> CLLocationCoordinate2D? in
            guard let la = e.lat, let lo = e.lon else { return nil }
            return CLLocationCoordinate2D(latitude: la, longitude: lo)
        }
        guard pts.count >= 2 else { return nil }
        struct Leg { let dist: Double; let course: Double; let mid: CLLocationCoordinate2D }
        let legs: [Leg] = (1..<pts.count).map { i in
            let a = pts[i - 1], b = pts[i]
            let d = CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) / 1852
            return Leg(dist: d, course: bearing(a, b),
                       mid: CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2))
        }
        let total = legs.reduce(0) { $0 + $1.dist }
        let tc = bearing(pts.first!, pts.last!)
        let mv = magVar(magVarText)
        let mc = (tc + mv + 360).truncatingRemainder(dividingBy: 360)

        var options: [AltitudeOption] = []
        for alt in vfrAltitudes(magCourse: mc, ceiling: p.ceiling) where alt >= depElev + 1000 {
            // Climb (first leg's wind at mid-climb altitude)
            let climbMin = p.climbMinutes(from: depElev, to: alt)
            let climbGS = windTriangle(course: legs[0].course, tas: p.climbTAS(at: (depElev + alt) / 2),
                                       wind: winds.wind(at: legs[0].mid, altitude: (depElev + alt) / 2))
            let climbDist = climbGS * climbMin / 60
            // Descent to pattern altitude at destination (last leg's wind)
            let patt = destElev + 1000
            let descMin = max(alt - patt, 0) / max(p.descentFPM, 1)
            let last = legs[legs.count - 1]
            let descGS = windTriangle(course: last.course, tas: p.descentTAS,
                                      wind: winds.wind(at: last.mid, altitude: (alt + patt) / 2))
            let descDist = descGS * descMin / 60
            // Cruise: remove climb distance from the front of the route and descent from the back
            var remainingFront = climbDist, remainingBack = descDist
            var cruiseMin = 0.0, gsWeighted = 0.0, cruiseDist = 0.0
            var u = 0.0, v = 0.0, wn = 0.0
            let tas = p.cruiseTAS(at: alt)
            var dists = legs.map(\.dist)
            for i in dists.indices { let take = min(dists[i], remainingFront); dists[i] -= take; remainingFront -= take }
            for i in dists.indices.reversed() { let take = min(dists[i], remainingBack); dists[i] -= take; remainingBack -= take }
            for (i, leg) in legs.enumerated() {
                let w = winds.wind(at: leg.mid, altitude: alt)
                if let w { let r = w.dir * .pi / 180; u += w.spd * sin(r) * leg.dist; v += w.spd * cos(r) * leg.dist; wn += leg.dist }
                guard dists[i] > 0 else { continue }
                let gs = windTriangle(course: leg.course, tas: tas, wind: w)
                cruiseMin += dists[i] / gs * 60
                gsWeighted += gs * dists[i]
                cruiseDist += dists[i]
            }
            let feasible = remainingFront <= 0.01 && remainingBack <= 0.01 && climbMin.isFinite
            let minutes = climbMin + cruiseMin + descMin
            let fuel = p.taxiFuel + p.climbGPH * climbMin / 60 + p.cruiseGPH * cruiseMin / 60 + p.descentGPH * descMin / 60
            let avgWind: (dir: Double, spd: Double)? = wn > 0
                ? ((atan2(u, v) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360), (u * u + v * v).squareRoot() / wn) : nil
            options.append(AltitudeOption(altitude: alt, minutes: minutes, fuel: fuel, avgWind: avgWind,
                                          avgGS: cruiseDist > 0 ? gsWeighted / cruiseDist : 0, feasible: feasible))
        }
        let ok = options.filter(\.feasible)
        let best = ok.min { ($0.fuel, $0.minutes) < ($1.fuel, $1.minutes) }
        let fastest = ok.min { $0.minutes < $1.minutes }
        return RoutePlan(distanceNM: total, trueCourse: tc, magCourse: mc, magVar: mv, options: options,
                         best: best, fastest: fastest,
                         usableAfterReserve: p.usableFuel - p.cruiseGPH * p.reserveMinutes / 60)
    }

    static func hm(_ minutes: Double) -> String {
        guard minutes.isFinite else { return "–" }
        let m = Int(minutes.rounded())
        return "\(m / 60):" + String(format: "%02d", m % 60)
    }
}

/// Route summary shown on the Route tab.
struct RoutePlanSection: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var winds = WindsStore.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @AppStorage("routeAltitude") private var selectedAlt = 0.0
    @State private var depElev = 0.0
    @State private var destElev = 0.0
    @State private var magVarText: String?
    @State private var loadedKey = ""

    private var plan: RoutePlan? {
        RoutePlanner.plan(route: app.route, depElev: depElev, destElev: destElev, magVarText: magVarText,
                          profile: aircraft.profile, winds: winds)
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(app.route.map(\.id).joined(separator: " → ")).font(.headline.monospaced())
                if let p = plan {
                    Text(String(format: "%.0f nm · %03.0f° true · %03.0f° magnetic", p.distanceNM, p.trueCourse, p.magCourse))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if let p = plan, let opt = chosen(p) {
                HStack(alignment: .top) {
                    stat("Altitude", "\(Int(opt.altitude).formatted()) ft")
                    stat("Time", RoutePlanner.hm(opt.minutes))
                    stat("Fuel", String(format: "%.1f gal", opt.fuel))
                }
                if let w = opt.avgWind {
                    Text(String(format: "Wind %03.0f° @ %.0f kt · GS %.0f kt", w.dir, w.spd, opt.avgGS))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("No winds-aloft data; no-wind estimate").font(.caption).foregroundStyle(.orange)
                }
                if opt.fuel > p.usableAfterReserve {
                    Label(String(format: "Exceeds usable fuel less %.0f-min reserve (%.1f gal)", aircraft.profile.reserveMinutes, p.usableAfterReserve),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                }
                if let b = p.best, b.altitude != opt.altitude {
                    Text("Suggested: \(Int(b.altitude).formatted()) ft (\(String(format: "%.1f", b.fuel)) gal, \(RoutePlanner.hm(b.minutes)))")
                        .font(.caption).foregroundStyle(.blue)
                }
                NavigationLink {
                    AltitudeOptimizerView(selectedAlt: $selectedAlt, depElev: depElev, destElev: destElev, magVarText: magVarText)
                } label: {
                    Label("Optimize altitude", systemImage: "chart.bar.xaxis")
                }
            } else if plan != nil {
                Text("No VFR altitude fits this route (too short for the climb and descent).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button { app.showRouteOnMap() } label: { Label("Show on map", systemImage: "map") }
                Spacer()
                Button("Clear", role: .destructive) { app.route = [] }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Route · \(aircraft.profile.name)")
        } footer: {
            Text(winds.status ?? (winds.header.map { "Winds aloft: \($0)" } ?? "Loading winds aloft…"))
        }
        .task(id: app.route.map(\.id).joined()) { await loadEndpoints() }
        .task { await winds.refreshIfNeeded() }
    }

    private func chosen(_ p: RoutePlan) -> AltitudeOption? {
        p.options.first { $0.altitude == selectedAlt && $0.feasible } ?? p.best
    }

    private func loadEndpoints() async {
        guard let dep = app.route.first, let dest = app.route.last else { return }
        let a = try? await nasr.airport(dep.id, state: dep.state)
        let b = try? await nasr.airport(dest.id, state: dest.state)
        depElev = a?.elev ?? 0
        destElev = b?.elev ?? 0
        magVarText = a?.magVar ?? b?.magVar
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.headline.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AltitudeOptimizerView: View {
    @Binding var selectedAlt: Double
    let depElev: Double
    let destElev: Double
    let magVarText: String?
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var winds = WindsStore.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let plan = RoutePlanner.plan(route: app.route, depElev: depElev, destElev: destElev, magVarText: magVarText,
                                     profile: aircraft.profile, winds: winds)
        List {
            if let p = plan {
                Section {
                    Picker("Winds forecast", selection: $winds.forecastHours) {
                        Text("6 h").tag(6); Text("12 h").tag(12); Text("24 h").tag(24)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: winds.forecastHours) { _ in Task { await winds.refresh() } }
                } footer: {
                    Text(String(format: "Magnetic course %03.0f° → %@ altitudes (odd/even thousands + 500).",
                                p.magCourse, p.magCourse < 180 ? "eastbound" : "westbound"))
                }
                Section("Choose a cruise altitude") {
                    ForEach(p.options) { o in
                        Button {
                            selectedAlt = o.altitude
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text("\(Int(o.altitude).formatted()) ft").font(.headline.monospacedDigit())
                                        if o.altitude == p.best?.altitude { tag("LEAST FUEL", .green) }
                                        if o.altitude == p.fastest?.altitude { tag("FASTEST", .blue) }
                                    }
                                    if let w = o.avgWind {
                                        Text(String(format: "Wind %03.0f°/%.0f kt · GS %.0f kt", w.dir, w.spd, o.avgGS))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    if !o.feasible {
                                        Text("Route too short to reach this altitude").font(.caption).foregroundStyle(.orange)
                                    }
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(RoutePlanner.hm(o.minutes)).font(.subheadline.monospacedDigit())
                                    Text(String(format: "%.1f gal", o.fuel)).font(.subheadline.monospacedDigit())
                                        .foregroundStyle(o.fuel > p.usableAfterReserve ? .red : .primary)
                                }
                                Image(systemName: o.altitude == selectedAlt ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(Color.accentColor)
                            }
                            .opacity(o.feasible ? 1 : 0.45)
                        }
                        .disabled(!o.feasible)
                        .foregroundStyle(.primary)
                    }
                }
                Section {
                    EmptyView()
                } footer: {
                    Text("Estimates include taxi fuel, climb from departure elevation and descent to pattern altitude, using \(aircraft.profile.name) performance from About and the AWC winds-aloft forecast. Planning aid only; verify with the POH and an official briefing.")
                }
            } else {
                Text("Add at least two airports to the route.")
            }
        }
        .navigationTitle("Optimize altitude")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func tag(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption2.bold()).padding(.horizontal, 5).padding(.vertical, 1)
            .background(c.opacity(0.2)).foregroundStyle(c).clipShape(Capsule())
    }
}
