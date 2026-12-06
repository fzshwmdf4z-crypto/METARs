import SwiftUI
import CoreLocation

// MARK: - Model

struct LegCalc: Identifiable {
    let id = UUID()
    let from: String, to: String
    let distance: Double          // cruise portion flown on this leg (nm)
    let course: Double            // true
    let tas: Double
    let wind: (dir: Double, spd: Double)?
    let gs: Double
    var minutes: Double { distance > 0 ? distance / gs * 60 : 0 }
}

struct PhaseCalc {
    let minutes: Double
    let distance: Double
    let fuel: Double
    let tas: Double
    let gs: Double
    let wind: (dir: Double, spd: Double)?
    let fromAlt: Double, toAlt: Double
    let avgRate: Double
}

struct AltitudeOption: Identifiable {
    let altitude: Double
    let climb: PhaseCalc
    let cruiseLegs: [LegCalc]
    let cruiseFuel: Double
    let descent: PhaseCalc
    let taxiFuel: Double
    let feasible: Bool
    var belowMinimum = false        // IFR: under the 14 CFR 91.177 route minimum
    var id: Double { altitude }
    var cruiseMinutes: Double { cruiseLegs.reduce(0) { $0 + $1.minutes } }
    var cruiseDistance: Double { cruiseLegs.reduce(0) { $0 + $1.distance } }
    var minutes: Double { climb.minutes + cruiseMinutes + descent.minutes }
    var fuel: Double { taxiFuel + climb.fuel + cruiseFuel + descent.fuel }
    var avgGS: Double {
        let d = cruiseDistance
        return d > 0 ? cruiseLegs.reduce(0) { $0 + $1.gs * $1.distance } / d : 0
    }
    var avgWind: (dir: Double, spd: Double)? {
        var u = 0.0, v = 0.0, n = 0.0
        for l in cruiseLegs { if let w = l.wind { let r = w.dir * .pi / 180; u += w.spd * sin(r) * max(l.distance, 1); v += w.spd * cos(r) * max(l.distance, 1); n += max(l.distance, 1) } }
        guard n > 0 else { return nil }
        u /= n; v /= n
        return ((atan2(u, v) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360), (u * u + v * v).squareRoot())
    }
}

struct RoutePlan {
    let distanceNM: Double
    let trueCourse: Double
    let magCourse: Double
    let magVar: Double
    let options: [AltitudeOption]
    let best: AltitudeOption?
    let fastest: AltitudeOption?
    let usableAfterReserve: Double
    let hasWinds: Bool
}

enum RoutePlanner {
    /// IFR: odd thousands eastbound (000–179° magnetic), even thousands westbound.
    static func ifrAltitudes(magCourse: Double, ceiling: Double) -> [Double] {
        var alts: [Double] = []
        var a = magCourse < 180 ? 3000.0 : 2000.0
        while a <= ceiling + 1 { alts.append(a); a += 2000 }
        return alts
    }

    static func vfrAltitudes(magCourse: Double, ceiling: Double) -> [Double] {
        var alts: [Double] = []
        var a = magCourse < 180 ? 3500.0 : 4500.0
        while a <= ceiling + 1 { alts.append(a); a += 2000 }
        return alts
    }

    static func windTriangle(course: Double, tas: Double, wind: (dir: Double, spd: Double)?) -> Double {
        guard let w = wind, w.spd > 0 else { return tas }
        let rel = (w.dir - course) * .pi / 180
        let cross = w.spd * sin(rel), head = w.spd * cos(rel)
        guard abs(cross) < tas else { return max(tas - w.spd, 5) }
        return max(tas * cos(asin(cross / tas)) - head, 5)
    }

    static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let φ1 = a.latitude * .pi / 180, φ2 = b.latitude * .pi / 180, Δλ = (b.longitude - a.longitude) * .pi / 180
        let y = sin(Δλ) * cos(φ2), x = cos(φ1) * sin(φ2) - sin(φ1) * cos(φ2) * cos(Δλ)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    static func magVar(_ s: String?) -> Double {
        guard let s, let n = Double(s.filter { $0.isNumber || $0 == "." }) else { return 0 }
        return s.uppercased().hasSuffix("E") ? -n : n
    }

    static func samplePoints(_ route: [NASRIndexEntry]) -> [CLLocationCoordinate2D] {
        let pts = route.compactMap { e -> CLLocationCoordinate2D? in
            guard let la = e.lat, let lo = e.lon else { return nil }
            return CLLocationCoordinate2D(latitude: la, longitude: lo)
        }
        var out = pts
        if pts.count >= 2 {
            for i in 1..<pts.count {
                out.append(CLLocationCoordinate2D(latitude: (pts[i - 1].latitude + pts[i].latitude) / 2,
                                                  longitude: (pts[i - 1].longitude + pts[i].longitude) / 2))
            }
        }
        return out
    }

    @MainActor
    static func plan(route: [NASRIndexEntry], depElev: Double, destElev: Double, magVarText: String?,
                     profile p: AircraftProfile, winds: WindsStore, ifr: Bool = false, ifrMinimum: Int? = nil) -> RoutePlan? {
        let pts = route.compactMap { e -> (String, CLLocationCoordinate2D)? in
            guard let la = e.lat, let lo = e.lon else { return nil }
            return (e.id, CLLocationCoordinate2D(latitude: la, longitude: lo))
        }
        guard pts.count >= 2 else { return nil }
        struct Leg { let from: String; let to: String; let dist: Double; let course: Double; let mid: CLLocationCoordinate2D }
        let legs: [Leg] = (1..<pts.count).map { i in
            let a = pts[i - 1].1, b = pts[i].1
            return Leg(from: pts[i - 1].0, to: pts[i].0,
                       dist: CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) / 1852,
                       course: bearing(a, b),
                       mid: CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2))
        }
        let total = legs.reduce(0) { $0 + $1.dist }
        let tc = bearing(pts.first!.1, pts.last!.1)
        let mv = magVar(magVarText)
        let mc = (tc + mv + 360).truncatingRemainder(dividingBy: 360)

        var options: [AltitudeOption] = []
        let candidates = ifr ? ifrAltitudes(magCourse: mc, ceiling: p.ceiling) : vfrAltitudes(magCourse: mc, ceiling: p.ceiling)
        for alt in candidates where alt >= depElev + 1000 {
            // Climb
            let climbMin = p.climbMinutes(from: depElev, to: alt)
            let climbAlt = (depElev + alt) / 2
            let climbTAS = p.climbTAS(at: climbAlt)
            let climbWind = winds.wind(at: pts[0].1, altitude: climbAlt)
            let climbGS = windTriangle(course: legs[0].course, tas: climbTAS, wind: climbWind)
            let climb = PhaseCalc(minutes: climbMin, distance: climbGS * climbMin / 60, fuel: p.climbGPH * climbMin / 60,
                                  tas: climbTAS, gs: climbGS, wind: climbWind, fromAlt: depElev, toAlt: alt,
                                  avgRate: climbMin > 0 ? (alt - depElev) / climbMin : 0)
            // Descent to pattern altitude
            let patt = destElev + 1000
            let descMin = max(alt - patt, 0) / max(p.descentFPM, 1)
            let last = legs[legs.count - 1]
            let descWind = winds.wind(at: pts.last!.1, altitude: (alt + patt) / 2)
            let descGS = windTriangle(course: last.course, tas: p.descentTAS, wind: descWind)
            let descent = PhaseCalc(minutes: descMin, distance: descGS * descMin / 60, fuel: p.descentGPH * descMin / 60,
                                    tas: p.descentTAS, gs: descGS, wind: descWind, fromAlt: alt, toAlt: patt,
                                    avgRate: p.descentFPM)
            // Cruise: route minus climb distance (front) and descent distance (back)
            var dists = legs.map(\.dist)
            var front = climb.distance, back = descent.distance
            for i in dists.indices { let t = min(dists[i], front); dists[i] -= t; front -= t }
            for i in dists.indices.reversed() { let t = min(dists[i], back); dists[i] -= t; back -= t }
            let tas = p.cruiseTAS(at: alt)
            let cruiseLegs: [LegCalc] = legs.enumerated().map { i, leg in
                let w = winds.wind(at: leg.mid, altitude: alt)
                return LegCalc(from: leg.from, to: leg.to, distance: dists[i], course: leg.course, tas: tas,
                               wind: w, gs: windTriangle(course: leg.course, tas: tas, wind: w))
            }
            let cruiseMin = cruiseLegs.reduce(0) { $0 + $1.minutes }
            options.append(AltitudeOption(altitude: alt, climb: climb, cruiseLegs: cruiseLegs,
                                          cruiseFuel: p.cruiseGPH * cruiseMin / 60, descent: descent,
                                          taxiFuel: p.taxiFuel,
                                          feasible: front <= 0.01 && back <= 0.01 && climbMin.isFinite,
                                          belowMinimum: ifr && ifrMinimum.map { alt < Double($0) } == true))
        }
        let ok = options.filter { $0.feasible && !$0.belowMinimum }
        return RoutePlan(distanceNM: total, trueCourse: tc, magCourse: mc, magVar: mv, options: options,
                         best: ok.min { ($0.fuel, $0.minutes) < ($1.fuel, $1.minutes) },
                         fastest: ok.min { $0.minutes < $1.minutes },
                         usableAfterReserve: p.usableFuel - p.cruiseGPH * p.reserveMinutes / 60,
                         hasWinds: !winds.profiles.isEmpty)
    }

    static func hm(_ minutes: Double) -> String {
        guard minutes.isFinite else { return "–" }
        let m = Int(minutes.rounded())
        return "\(m / 60):" + String(format: "%02d", m % 60)
    }

    static func windText(_ w: (dir: Double, spd: Double)?) -> String {
        guard let w else { return "no wind data" }
        return w.spd < 2 ? "calm" : String(format: "%03.0f°/%.0f kt", w.dir, w.spd)
    }
}

// MARK: - Route card

struct RoutePlanSection: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var winds = WindsStore.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @AppStorage("routeAltitude") private var selectedAlt = 0.0
    @ObservedObject private var ifrMin = IFRMinimumStore.shared
    @State private var depElev = 0.0
    @State private var destElev = 0.0
    @State private var magVarText: String?
    @State private var showSave = false
    @State private var favName = ""

    private var plan: RoutePlan? {
        RoutePlanner.plan(route: app.route, depElev: depElev, destElev: destElev, magVarText: magVarText,
                          profile: aircraft.profile, winds: winds, ifr: app.flightRules == "IFR", ifrMinimum: ifrMin.routeMinimum)
    }
    private var isFavorite: Bool { favorites.contains(app.route.map(\.id)) }

    var body: some View {
        Section {
            Picker("Flight rules", selection: $app.flightRules) {
                Text("VFR").tag("VFR"); Text("IFR").tag("IFR")
            }
            .pickerStyle(.segmented)
            DepartureTimeRow()
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(app.route.map(\.id).joined(separator: " → ")).font(.headline.monospaced())
                    Spacer()
                    Button {
                        if isFavorite { favorites.remove(ids: app.route.map(\.id)) }
                        else { favName = app.route.map(\.id).joined(separator: "–"); showSave = true }
                    } label: { Image(systemName: isFavorite ? "star.fill" : "star") }
                    .buttonStyle(.borderless)
                }
                if let p = plan {
                    Text(String(format: "%.0f nm · %03.0f° true · %03.0f° magnetic", p.distanceNM, p.trueCourse, p.magCourse))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if app.flightRules == "IFR" { ifrRows(plan) }
            if let p = plan, let opt = chosen(p) {
                HStack(alignment: .top) {
                    stat("Altitude", "\(Int(opt.altitude).formatted()) ft")
                    stat("Time", RoutePlanner.hm(opt.minutes))
                    stat("Fuel", String(format: "%.1f gal", opt.fuel))
                }
                Text("Depart \(DepartureTimeRow.clock(app.plannedDeparture)) · arrive \(DepartureTimeRow.clock(app.plannedDeparture.addingTimeInterval(opt.minutes * 60)))")
                    .font(.caption).foregroundStyle(.secondary)
                if opt.belowMinimum, let m = ifrMin.routeMinimum {
                    Label("Below the 91.177 minimum for this route (\(m.formatted()) ft)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                }
                if p.hasWinds {
                    Text("Wind \(RoutePlanner.windText(opt.avgWind)) · GS \(Int(opt.avgGS.rounded())) kt")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(winds.loading ? "Pulling winds aloft…" : "No winds-aloft data yet; no-wind estimate")
                        .font(.caption).foregroundStyle(.orange)
                }
                if opt.fuel > p.usableAfterReserve {
                    Label(String(format: "Exceeds usable fuel less %.0f-min reserve (%.1f gal)", aircraft.profile.reserveMinutes, p.usableAfterReserve),
                          systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                }
                if let b = p.best, b.altitude != opt.altitude {
                    Text("Suggested: \(Int(b.altitude).formatted()) ft (\(String(format: "%.1f", b.fuel)) gal, \(RoutePlanner.hm(b.minutes)))")
                        .font(.caption).foregroundStyle(.blue)
                }
                NavigationLink {
                    AltitudeOptimizerView(selectedAlt: $selectedAlt, depElev: depElev, destElev: destElev, magVarText: magVarText)
                } label: { Label("Optimize altitude", systemImage: "chart.bar.xaxis") }
                NavigationLink {
                    FlightPlanView(option: opt, magCourse: p.magCourse)
                } label: { Label("Flight plan summary", systemImage: "doc.plaintext") }
            } else if plan != nil {
                Text("No VFR altitude fits this route (too short for the climb and descent).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            NavigationLink {
                RouteEditorView()
            } label: { Label("Edit route", systemImage: "list.bullet.indent") }
            NavigationLink {
                RouteDownloadView()
            } label: { Label("Download route", systemImage: "arrow.down.circle") }
            HStack {
                Button { app.showRouteOnMap() } label: { Label("Map", systemImage: "map") }
                Spacer()
                Button { Task { await pullWinds(force: true) } } label: { Label("Winds", systemImage: "wind") }
                    .disabled(winds.loading)
                Spacer()
                Button("Clear", role: .destructive) { app.route = [] }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Route · \(aircraft.profile.name)")
        } footer: {
            Text(winds.status ?? winds.header ?? "Winds aloft not loaded")
        }
        .task(id: app.route.map(\.id).joined() + app.flightRules) {
            // Run side by side: the plan shows right away and fills in as each finishes, so a slow
            // or missing connection (winds, airport details) never holds up the rest.
            async let endpoints: Void = loadEndpoints()
            async let windsPull: Void = pullWinds(force: false)
            if app.flightRules == "IFR" { await ifrMin.compute(app.route) }
            _ = await (endpoints, windsPull)
        }
        .alert("Save favorite route", isPresented: $showSave) {
            TextField("Name", text: $favName)
            Button("Save") { favorites.add(name: favName, ids: app.route.map(\.id)) }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private func ifrRows(_ plan: RoutePlan?) -> some View {
        if ifrMin.computing {
            HStack { ProgressView(); Text("Checking 91.177 minimums…").font(.caption) }
        } else if let m = ifrMin.routeMinimum, let p = plan {
            NavigationLink {
                IFRMinimumView(magCourse: p.magCourse)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("IFR minimum \(m.formatted()) ft · lowest legal \(IFRMinimumStore.lowestIFRAltitude(atLeast: m, magCourse: p.magCourse).formatted()) ft")
                        .font(.subheadline.bold())
                    Text("14 CFR 91.177 (MEA on airways, 1,000/2,000 ft over obstacles within 4 NM off airways)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if let dep = app.route.first, let dest = app.route.last, dep.isAirport, dest.isAirport {
            let n = AeroStore.shared.preferredRoutes(from: dep, to: dest).count
            if n > 0 {
                NavigationLink {
                    PreferredRoutesView(dep: dep, dest: dest)
                } label: { Label("FAA preferred routes (\(n))", systemImage: "point.topleft.down.curvedto.point.bottomright.up") }
            }
            NavigationLink {
                ApproachPickerView(airport: dest)
            } label: {
                Label(app.approach.map { "\($0.name)\($0.transition.map { " via \($0)" } ?? "")" } ?? "Choose approach at \(dest.id)",
                      systemImage: "airplane.arrival")
            }
        }
    }

    private func pullWinds(force: Bool) async {
        await winds.load(points: RoutePlanner.samplePoints(app.route), force: force)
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

// MARK: - Optimizer

struct AltitudeOptimizerView: View {
    @Binding var selectedAlt: Double
    let depElev: Double
    let destElev: Double
    let magVarText: String?
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var winds = WindsStore.shared
    @ObservedObject private var aircraft = AircraftStore.shared

    var body: some View {
        let ifr = app.flightRules == "IFR"
        let plan = RoutePlanner.plan(route: app.route, depElev: depElev, destElev: destElev, magVarText: magVarText,
                                     profile: aircraft.profile, winds: winds, ifr: ifr, ifrMinimum: IFRMinimumStore.shared.routeMinimum)
        List {
            Section {
                DepartureTimeRow()
                Button {
                    Task { await winds.load(points: RoutePlanner.samplePoints(app.route), force: true) }
                } label: {
                    Label(winds.loading ? "Pulling winds aloft…" : "Pull winds aloft", systemImage: "wind")
                }
                .disabled(winds.loading)
                NavigationLink {
                    WebChartView(title: "GFA Winds", url: URL(string: "https://aviationweather.gov/gfa/#winds")!)
                } label: {
                    Label("Compare with AWC GFA winds", systemImage: "map")
                }
            } header: {
                Text("Winds aloft")
            } footer: {
                Text(winds.status ?? winds.header.map { "\($0). AWC discontinued the FB winds-aloft tables with the NAM retirement and recommends GFA winds, which have no data feed; these GFS/HRRR model winds are computed at each altitude." } ?? "Not loaded yet")
            }
            if let p = plan {
                Section {
                    ForEach(p.options) { o in
                        NavigationLink {
                            AltitudeDetailView(option: o, plan: p, selectedAlt: $selectedAlt)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text("\(Int(o.altitude).formatted()) ft").font(.headline.monospacedDigit())
                                        if o.altitude == p.best?.altitude { tag("LEAST FUEL", .green) }
                                        if o.altitude == p.fastest?.altitude { tag("FASTEST", .blue) }
                                        if o.altitude == selectedAlt { tag("SELECTED", .orange) }
                                        if o.belowMinimum { tag("BELOW 91.177 MIN", .red) }
                                    }
                                    Text(o.feasible ? "Wind \(RoutePlanner.windText(o.avgWind)) · GS \(Int(o.avgGS.rounded())) kt"
                                                    : "Route too short to reach this altitude")
                                        .font(.caption).foregroundStyle(o.feasible ? Color.secondary : Color.orange)
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(RoutePlanner.hm(o.minutes)).font(.subheadline.monospacedDigit())
                                    Text(String(format: "%.1f gal", o.fuel)).font(.subheadline.monospacedDigit())
                                        .foregroundStyle(o.fuel > p.usableAfterReserve ? .red : .primary)
                                }
                            }
                            .opacity(o.feasible ? 1 : 0.45)
                        }
                    }
                } header: {
                    Text(ifr ? String(format: "IFR altitudes · %03.0f° magnetic (%@)", p.magCourse, p.magCourse < 180 ? "odd thousands" : "even thousands")
                             : String(format: "VFR altitudes · %03.0f° magnetic (%@)", p.magCourse, p.magCourse < 180 ? "odd + 500" : "even + 500"))
                } footer: {
                    if ifr, let m = IFRMinimumStore.shared.routeMinimum {
                        Text("Route minimum under 14 CFR 91.177: \(m.formatted()) ft. Altitudes below it are marked; you can still pick any, but they don't comply off published routes. Least fuel / fastest only consider compliant altitudes.")
                    } else {
                        Text("Tap an altitude to see the climb, cruise and descent calculation, then choose it.")
                    }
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

// MARK: - Altitude detail

struct AltitudeDetailView: View {
    let option: AltitudeOption
    let plan: RoutePlan
    @Binding var selectedAlt: Double
    @ObservedObject private var aircraft = AircraftStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let p = aircraft.profile
        let o = option
        List {
            Section {
                HStack {
                    big("Time", RoutePlanner.hm(o.minutes))
                    big("Fuel", String(format: "%.1f gal", o.fuel))
                    big("Distance", String(format: "%.0f nm", plan.distanceNM))
                }
                Button {
                    selectedAlt = o.altitude
                    dismiss()
                } label: {
                    Label(selectedAlt == o.altitude ? "Selected altitude" : "Use \(Int(o.altitude).formatted()) ft",
                          systemImage: selectedAlt == o.altitude ? "checkmark.circle.fill" : "checkmark.circle")
                }
                .disabled(!o.feasible)
                if !o.feasible {
                    Text("The climb and descent distances are longer than the route, so this altitude can't be reached.")
                        .font(.caption).foregroundStyle(.orange)
                }
            } header: { Text("\(Int(o.altitude).formatted()) ft · \(p.name)") }

            Section {
                line("Altitude", "\(Int(o.climb.fromAlt).formatted()) → \(Int(o.climb.toAlt).formatted()) ft")
                line("Climb rate", "\(Int(p.climbFPMSeaLevel)) fpm at SL → \(Int(p.climbFPMAtCeiling)) fpm at \(Int(p.ceiling).formatted()) ft; avg \(Int(o.climb.avgRate.rounded())) fpm")
                line("Time", String(format: "%.1f min", o.climb.minutes))
                line("Speed", "\(Int(p.climbIAS)) KIAS ≈ \(Int(o.climb.tas.rounded())) KTAS; wind \(RoutePlanner.windText(o.climb.wind)) → GS \(Int(o.climb.gs.rounded())) kt")
                line("Distance", String(format: "%.1f nm  (GS × time)", o.climb.distance))
                line("Fuel", String(format: "%.1f gal/h × %.1f min = %.2f gal", p.climbGPH, o.climb.minutes, o.climb.fuel))
            } header: { Text("Climb") } footer: {
                Text("Climb time integrates a rate that falls linearly with altitude: t = ln(r₀/r₁) ÷ slope.")
            }

            Section {
                line("TAS", String(format: "%.0f kt  (%.0f + %.1f × %.1f)", p.cruiseTAS(at: o.altitude), p.cruiseTASSeaLevel, p.tasGainPer1000, o.altitude / 1000))
                ForEach(o.cruiseLegs) { l in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(l.from) → \(l.to)").font(.subheadline.bold())
                        Text(String(format: "Course %03.0f°T · wind %@ · GS %.0f kt", l.course, RoutePlanner.windText(l.wind), l.gs))
                            .font(.caption)
                        Text(String(format: "%.1f nm in cruise ÷ %.0f kt = %.1f min", l.distance, l.gs, l.minutes))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                line("Cruise time", String(format: "%.1f min", o.cruiseMinutes))
                line("Fuel", String(format: "%.1f gal/h × %.1f min = %.2f gal", p.cruiseGPH, o.cruiseMinutes, o.cruiseFuel))
            } header: { Text("Cruise") } footer: {
                Text("Groundspeed from the wind triangle: GS = TAS·cos(WCA) − headwind, with WCA = asin(crosswind ÷ TAS).")
            }

            Section {
                line("Altitude", "\(Int(o.descent.fromAlt).formatted()) → \(Int(o.descent.toAlt).formatted()) ft (pattern altitude)")
                line("Rate", "\(Int(p.descentFPM)) fpm → \(String(format: "%.1f", o.descent.minutes)) min")
                line("Speed", "\(Int(p.descentTAS)) KTAS; wind \(RoutePlanner.windText(o.descent.wind)) → GS \(Int(o.descent.gs.rounded())) kt")
                line("Distance", String(format: "%.1f nm (start descent this far out)", o.descent.distance))
                line("Fuel", String(format: "%.1f gal/h × %.1f min = %.2f gal", p.descentGPH, o.descent.minutes, o.descent.fuel))
            } header: { Text("Descent") }

            Section {
                line("Taxi / run-up", String(format: "%.2f gal", o.taxiFuel))
                line("Climb", String(format: "%.2f gal", o.climb.fuel))
                line("Cruise", String(format: "%.2f gal", o.cruiseFuel))
                line("Descent", String(format: "%.2f gal", o.descent.fuel))
                line("Total", String(format: "%.1f gal", o.fuel))
                line("Usable less reserve", String(format: "%.1f gal (%.0f gal − %.0f min × %.1f gal/h)", plan.usableAfterReserve, p.usableFuel, p.reserveMinutes, p.cruiseGPH))
                line("Landing fuel", String(format: "%.1f gal", p.usableFuel - o.fuel))
            } header: { Text("Fuel") } footer: {
                Text("Planning estimate from your About → My aircraft numbers and GFS/HRRR winds. Verify with the POH and an official briefing.")
            }
        }
        .navigationTitle("\(Int(o.altitude).formatted()) ft profile")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func big(_ l: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(l).font(.caption2).foregroundStyle(.secondary)
            Text(v).font(.headline.monospacedDigit())
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ l: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(l).foregroundStyle(.secondary)
            Spacer(minLength: 10)
            Text(v).multilineTextAlignment(.trailing)
        }.font(.caption)
    }
}

// MARK: - Favorites

struct FavoriteRoute: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var ids: [String]
}

@MainActor
final class FavoritesStore: ObservableObject {
    static let shared = FavoritesStore()
    @Published var routes: [FavoriteRoute] = [] {
        didSet { if let d = try? JSONEncoder().encode(routes) { UserDefaults.standard.set(d, forKey: "favoriteRoutes") } }
    }
    init() {
        if let d = UserDefaults.standard.data(forKey: "favoriteRoutes"),
           let r = try? JSONDecoder().decode([FavoriteRoute].self, from: d) { routes = r }
    }
    func contains(_ ids: [String]) -> Bool { routes.contains { $0.ids == ids } }
    func add(name: String, ids: [String]) {
        guard !ids.isEmpty, !contains(ids) else { return }
        routes.append(FavoriteRoute(name: name.isEmpty ? ids.joined(separator: "–") : name, ids: ids))
    }
    func remove(ids: [String]) { routes.removeAll { $0.ids == ids } }
}
