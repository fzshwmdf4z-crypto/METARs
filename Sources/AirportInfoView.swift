import SwiftUI

/// AirNav-style airport page built from FAA NASR data, plus live METAR and d-TPP charts.
struct AirportInfoView: View {
    let entry: NASRIndexEntry
    @ObservedObject var nasr: NASRStore
    @ObservedObject var tpp: TPPStore
    @ObservedObject private var offline = OfflineStore.shared
    @ObservedObject private var app = AppState.shared

    @State private var airport: NASRAirport?
    @State private var errorMessage: String?
    @State private var metar: Metar?

    private var package: OfflinePackage? { offline.packages[entry.id] }

    private var tppAirport: TPPAirport? {
        tpp.airports.first { $0.ident == entry.id && $0.state == entry.state }
            ?? tpp.airports.first { $0.ident == entry.id }
            ?? package?.tpp
    }
    private var chartCycle: String? { tpp.cycle ?? package?.cycle }
    private var shownAirport: NASRAirport? { airport ?? package?.airport }

    var body: some View {
        List {
            header
            if let metar {
                Section("Current weather") { MetarRow(metar: metar) }
            }
            offlineSection
            chartsSection
            if DATISStore.shared.has(entry.icao.isEmpty ? entry.id : entry.icao) || DATISStore.shared.has(entry.id) {
                Section {
                    NavigationLink {
                        DATISView(station: entry.icao.isEmpty ? entry.id : entry.icao)
                    } label: { Label("D-ATIS", systemImage: "text.bubble") }
                }
            }
            NOTAMSection(location: entry.id)
            if let a = shownAirport {
                AirportDetailSections(a: a, effective: airport != nil ? nasr.effective : package?.nasrEffective)
                Section {
                    EmptyView()
                } footer: {
                    Text("Source: FAA NASR 28-day subscription, effective \(nasr.effective ?? "–"). Not for navigation; verify with official publications and NOTAMs.")
                }
            } else if let errorMessage {
                Section { Text(errorMessage).foregroundStyle(.red) }
            } else {
                Section { HStack { ProgressView(); Text("Loading airport data…").foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle(entry.icao.isEmpty ? entry.id : entry.icao)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { app.showOnMap(entry) } label: { Image(systemName: "map") }
            }
        }
        .onAppear { app.setFocus(entry) }
        .task { await load() }
        .refreshable { await load() }
    }

    private var header: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name.capitalized).font(.title3.bold())
                Text("\(entry.city.capitalized), \(entry.state)").foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(entry.id).font(.headline.monospaced())
                    if !entry.icao.isEmpty && entry.icao != entry.id {
                        Text(entry.icao).font(.headline.monospaced()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(NASRText.use(entry.use)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private var offlineSection: some View {
        Section {
            if let p = offline.progress[entry.id] {
                VStack(alignment: .leading) {
                    Text("Downloading airport data and charts…").font(.subheadline)
                    ProgressView(value: p)
                }
            } else if let pkg = package {
                if pkg.isExpired {
                    Label("Offline data EXPIRED \(Self.dateText(pkg.expires)). Charts and airport data may be out of date — redownload, or view live with internet.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline).foregroundStyle(.red)
                } else {
                    Label("Saved for offline · \(pkg.files.count) charts\(pkg.hasKneeboard ? " + kneeboard" : "") · valid until \(Self.dateText(pkg.expires))",
                          systemImage: "checkmark.circle.fill")
                        .font(.subheadline).foregroundStyle(.green)
                }
                Button(pkg.isExpired ? "Redownload now" : "Update download") { Task { await download() } }
                Button("Remove download", role: .destructive) { offline.remove(entry.id) }
            } else {
                Button { Task { await download() } } label: {
                    Label("Download for offline use", systemImage: "arrow.down.circle")
                }
                .disabled(airport == nil && tppAirport == nil)
            }
            if let msg = offline.messages[entry.id] {
                Text(msg).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private static func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d) + "Z"
    }

    private func download() async {
        if airport == nil { airport = try? await nasr.airport(entry.id, state: entry.state) }
        if tpp.airports.isEmpty { await tpp.load() }
        let t = tpp.airports.first { $0.ident == entry.id && $0.state == entry.state }
            ?? tpp.airports.first { $0.ident == entry.id }
        await offline.download(entry: entry, airport: airport ?? package?.airport, tpp: t ?? package?.tpp,
                               cycle: tpp.cycle ?? package?.cycle, nasrEffective: nasr.effective ?? package?.nasrEffective)
    }

    private var kneeboardURL: URL {
        URL(string: "https://www.aopa.org/Kneeboard/Kneeboard/GeneratePdf?airportId=\(entry.id.lowercased())")!
    }

    @ViewBuilder private var chartsSection: some View {
        Section("Charts") {
            NavigationLink {
                PDFChartView(title: "\(entry.id) AOPA Kneeboard", url: kneeboardURL, usesAOPALogin: true,
                             offline: offline.kneeboardRef(entry.id))
            } label: { Label("AOPA Kneeboard", systemImage: "rectangle.portrait.on.rectangle.portrait") }
            if let t = tppAirport, let cycle = chartCycle {
                if let apd = t.charts.first(where: { $0.code == "APD" }) {
                    NavigationLink {
                        PDFChartView(title: "\(t.ident) Airport Diagram",
                                     url: TPPCycle.chartURL(cycle: cycle, pdf: apd.pdf),
                                     offline: offline.ref(t.ident, pdf: apd.pdf))
                    } label: { Label("Airport Diagram", systemImage: "map") }
                }
                NavigationLink {
                    AirportDetailView(airport: t, cycle: cycle)
                } label: { Label("All procedures (\(t.charts.count))", systemImage: "doc.richtext") }
            }
        }
    }

    private func load() async {
        errorMessage = nil
        do {
            airport = try await nasr.airport(entry.id, state: entry.state)
            if airport == nil && package?.airport == nil { errorMessage = "No NASR record found for \(entry.id)." }
        } catch let err {
            if package?.airport == nil { errorMessage = err.localizedDescription }
        }
        let station = entry.icao.isEmpty ? (entry.id.count == 3 && entry.id.allSatisfy(\.isLetter) ? "K\(entry.id)" : entry.id) : entry.icao
        metar = (try? await MetarService.fetch([station]))?.first
    }
}

private struct AirportDetailSections: View {
    let a: NASRAirport
    let effective: String?

    private var cycleDates: (effective: String, expires: String)? {
        guard let effective else { return nil }
        let parse = DateFormatter()
        parse.locale = Locale(identifier: "en_US_POSIX")
        parse.timeZone = TimeZone(identifier: "UTC")
        parse.dateFormat = "yyyy-MM-dd"
        guard let start = parse.date(from: effective) else { return nil }
        let end = start.addingTimeInterval(28 * 86_400)
        let show = DateFormatter()
        show.timeZone = TimeZone(identifier: "UTC")
        show.dateStyle = .medium
        return (show.string(from: start), show.string(from: end))
    }

    private var sortedFreqs: [NASRFreq] {
        (a.freqs ?? []).filter { (Double($0.freq ?? "") ?? 0) < 225 }
            .sorted { (NASRText.freqRank($0), $0.freq ?? "") < (NASRText.freqRank($1), $1.freq ?? "") }
    }
    /// LiveATC's own airport page (their player); LiveATC doesn't permit third-party apps to play streams directly.
    private var liveATCURL: URL? {
        let icao = (a.icao?.isEmpty == false) ? a.icao! : (a.id.count == 3 ? "K\(a.id)" : a.id)
        return URL(string: "https://www.liveatc.net/search/?icao=\(icao)")
    }

    private var uhfFreqs: [NASRFreq] { (a.freqs ?? []).filter { (Double($0.freq ?? "") ?? 0) >= 225 } }

    var body: some View {
        // Communications
        if !sortedFreqs.isEmpty || a.atc != nil {
            Section {
                ForEach(Array(sortedFreqs.enumerated()), id: \.offset) { _, f in FreqRow(f: f, listenURL: liveATCURL) }
                if let atc = a.atc {
                    if let call = atc.towerCall, let hrs = atc.towerHours {
                        InfoRow("Tower", "\(call.capitalized) · hours \(hrs)")
                    }
                    if let apch = atc.approach { InfoRow("Approach", apch.capitalized) }
                    if let dep = atc.departure, dep != atc.approach { InfoRow("Departure", dep.capitalized) }
                    ForEach(Array((atc.atis ?? []).enumerated()), id: \.offset) { _, x in
                        if let phone = x.phone { PhoneRow(label: "ATIS phone", phone: phone) }
                    }
                    if let svcs = atc.services, !svcs.isEmpty {
                        InfoRow("ATC services", svcs.joined(separator: " · "))
                    }
                }
                if !uhfFreqs.isEmpty {
                    DisclosureGroup("Military UHF (\(uhfFreqs.count))") {
                        ForEach(Array(uhfFreqs.enumerated()), id: \.offset) { _, f in FreqRow(f: f) }
                    }
                }
            } header: {
                Text("Communications")
            } footer: {
                Text("🎧 opens this airport's page on LiveATC.net to listen with their player, where a volunteer feed exists. Coverage varies by airport.")
            }
        }

        // Weather
        if let wx = a.wx, !wx.isEmpty {
            Section("Weather station") {
                ForEach(Array(wx.enumerated()), id: \.offset) { _, w in
                    InfoRow(w.type ?? "AWOS", w.id ?? "")
                    if let p = w.phone { PhoneRow(label: "Phone", phone: p) }
                    if let r = w.rmk { Text(r).font(.footnote).foregroundStyle(.secondary) }
                }
            }
        }

        // Location & ops
        Section("Airport") {
            InfoRow("Type", "\(NASRText.siteType(a.site)) · \(NASRText.use(a.use)) · \(NASRText.ownership(a.own))")
            if let e = a.elev { InfoRow("Elevation", "\(Int(e.rounded())) ft MSL") }
            if let t = a.tpa {
                let msl = a.elev.map { " (\(Int((t + $0).rounded())) ft MSL)" } ?? ""
                InfoRow("Pattern altitude", "\(Int(t)) ft AGL\(msl)")
            }
            if let m = a.magVar { InfoRow("Magnetic variation", m) }
            if let f = a.fromCity, !f.isEmpty { InfoRow("From city", "\(f) of \(a.city?.capitalized ?? "")") }
            if let s = a.sectional { InfoRow("Sectional", s.capitalized) }
            if let att = a.attendance, !att.isEmpty { InfoRow("Attended", att.joined(separator: "; ")) }
            if let l = a.lighting { InfoRow("Airport lighting", l) }
            if let b = a.beacon { InfoRow("Beacon", ([b] + [NASRText.beacon(a.beaconColor)].compactMap { $0 }).joined(separator: ", ")) }
            if let s = a.artcc { InfoRow("ARTCC", s.capitalized) }
            if let f = a.fss { InfoRow("Flight service", f.capitalized) }
            if let p = a.fssPhone { PhoneRow(label: "Briefing", phone: p) }
            if let n = a.notam { InfoRow("NOTAM ID", n) }
            if let lat = a.lat, let lon = a.lon,
               let url = URL(string: "http://maps.apple.com/?ll=\(lat),\(lon)&q=\((a.name ?? a.id).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? a.id)") {
                Link(destination: url) {
                    InfoRow("Coordinates", "\(a.latDMS ?? "") \(a.lonDMS ?? "")")
                }
            }
        }

        // Runways
        ForEach(a.runways ?? []) { r in
            Section("Runway \(r.id)") { RunwayView(r: r) }
        }

        // Services
        Section("Services") {
            if let f = a.fuel { InfoRow("Fuel", f.replacingOccurrences(of: ",", with: ", ")) }
            if let x = a.airframe { InfoRow("Airframe repair", x.capitalized) }
            if let x = a.powerplant { InfoRow("Powerplant repair", x.capitalized) }
            if let x = a.oxygen, !x.isEmpty { InfoRow("Oxygen (bottle / bulk)", x.capitalized) }
            if let x = a.storage, !x.isEmpty { InfoRow("Storage", x) }
            if let x = NASRText.services(a.services) { InfoRow("Other services", x) }
            if let x = a.landingFee { InfoRow("Landing fee", x == "Y" ? "Yes" : "No") }
            if let x = a.customs, x == "Y" { InfoRow("Customs", "Airport of entry") }
            if let x = a.far139, !x.isEmpty { InfoRow("Part 139", x) }
        }

        // Remarks
        if let rmks = a.remarks?.filter({ $0.ref != "ASP_ANLYS_DTRM_CODE" }), !rmks.isEmpty {
            Section("Remarks") {
                ForEach(Array(rmks.enumerated()), id: \.offset) { _, r in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(NASRText.remarkLabel(r)).font(.caption).foregroundStyle(.secondary)
                        Text(r.text ?? "").font(.subheadline)
                    }
                }
            }
        }
        if let atcRmks = a.atc?.remarks, !atcRmks.isEmpty {
            Section("ATC remarks") {
                ForEach(Array(atcRmks.enumerated()), id: \.offset) { _, r in Text(r).font(.subheadline) }
            }
        }

        // Contacts
        if let cs = a.contacts, !cs.isEmpty {
            Section("Contacts") {
                ForEach(Array(cs.enumerated()), id: \.offset) { _, c in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.title?.capitalized ?? "").font(.caption).foregroundStyle(.secondary)
                        Text(c.name?.capitalized ?? "")
                        if let addr = c.addr { Text(addr.capitalized).font(.caption).foregroundStyle(.secondary) }
                        if let p = c.phone, let url = NASRText.telURL(p) { Link(p, destination: url).font(.subheadline) }
                    }
                }
            }
        }

        Section("Record") {
            if let x = a.activated { InfoRow("Activated", x) }
            if let x = a.lastInspection { InfoRow("Last inspection", x) }
            if let d = cycleDates {
                InfoRow("Data effective", d.effective)
                InfoRow("Record expires", "\(d.expires) 0901Z")
            }
        }
    }
}

private struct RunwayView: View {
    let r: NASRRunway

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(dimensions).font(.headline)
            Text(surfaceLine).font(.subheadline).foregroundStyle(.secondary)
            if let pcn = r.pcn, !pcn.isEmpty {
                Text("Pavement \(pcn)\(weights)").font(.caption).foregroundStyle(.secondary)
            }
        }
        ForEach(r.ends ?? []) { e in RunwayEndView(e: e) }
    }

    private var dimensions: String {
        let len = r.len.map { "\(Int($0).formatted()) ft" } ?? "?"
        let wid = r.wid.map { " × \(Int($0)) ft" } ?? ""
        return len + wid
    }

    private var surfaceLine: String {
        var parts: [String] = []
        let surf = NASRText.surface(r.surf)
        if !surf.isEmpty { parts.append(surf.capitalized) }
        if let t = r.treat, t != "NONE" { parts.append(t == "GRVD" ? "grooved" : t.lowercased()) }
        if let c = r.cond { parts.append("in \(c.lowercased()) condition") }
        if let l = NASRText.lights(r.lights) { parts.append(l) }
        return parts.joined(separator: ", ")
    }

    private var weights: String {
        guard let wt = r.wt, !wt.isEmpty else { return "" }
        let order = ["S", "D", "2S", "2D"]
        return " · weight " + order.compactMap { k in wt[k].map { "\(k)-\(Int($0))" } }.joined(separator: ", ")
    }
}

private struct RunwayEndView: View {
    let e: NASRRunwayEnd

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("RWY \(e.id)").font(.subheadline.bold().monospaced())
                if let h = e.trueHdg { Text("\(Int(h))° true").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if e.rightTraffic == true {
                    Text("RIGHT TRAFFIC").font(.caption2.bold()).foregroundStyle(.orange)
                }
            }
            ForEach(lines, id: \.self) { Text($0).font(.caption) }
            if let o = e.obst, let type = o.type {
                Text(obstacle(o, type)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var lines: [String] {
        var out: [String] = []
        var lights: [String] = []
        if let als = e.als, !als.isEmpty, als != "NONE" { lights.append(als) }
        if e.reil == true { lights.append("REIL") }
        if e.cl == true { lights.append("centerline") }
        if e.tdz == true { lights.append("TDZ") }
        if let v = NASRText.vgsi(e.vgsi, gpa: e.gpa, tch: e.tch) { lights.append(v) }
        if !lights.isEmpty { out.append(lights.joined(separator: " · ")) }
        if let ils = e.ils, !ils.isEmpty { out.append("Instrument: \(ils)") }
        if let m = e.marking, !m.isEmpty { out.append("Markings: \(m.lowercased())") }
        var elev: [String] = []
        if let x = e.elev { elev.append("elev \(Int(x.rounded()))") }
        if let x = e.tdze { elev.append("TDZE \(Int(x.rounded()))") }
        if !elev.isEmpty { out.append(elev.joined(separator: " · ")) }
        if let d = e.dthr { out.append("Displaced threshold \(Int(d)) ft") }
        let decl = [("TORA", e.tora), ("TODA", e.toda), ("ASDA", e.asda), ("LDA", e.lda)]
            .compactMap { k, v in v.map { "\(k) \(Int($0).formatted())" } }
        if !decl.isEmpty { out.append(decl.joined(separator: " · ")) }
        if let r = e.rvr, !r.isEmpty { out.append("RVR: \(r)") }
        if let l = e.lahso, !l.isEmpty { out.append("LAHSO: \(l)") }
        if let a = e.arrest, !a.isEmpty { out.append("Arresting gear: \(a)") }
        return out
    }

    private func obstacle(_ o: NASRObstacle, _ type: String) -> String {
        var s = type.capitalized
        if let h = o.hgt { s += " \(Int(h)) ft" }
        if let d = o.dist { s += ", \(Int(d).formatted()) ft from threshold" }
        if let off = o.offset { s += ", \(Int(off)) ft \(o.side == "L" ? "left" : o.side == "R" ? "right" : "") of centerline" }
        if let sl = o.slope { s += ", \(Int(sl)):1 slope" }
        return s
    }
}

private struct FreqRow: View {
    let f: NASRFreq
    var listenURL: URL? = nil
    @State private var showListen = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(f.type == "ASOS_AWOS" ? (f.use ?? "AWOS") : NASRText.freqUse(f.use))
                    .font(.subheadline)
                let who = [f.call?.capitalized, f.sector, f.hours.map { "hrs \($0)" }].compactMap { $0 }
                if !who.isEmpty { Text(who.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
                if let r = f.rmk, f.type != "ASOS_AWOS" {
                    Text(r).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(f.freq ?? "").font(.body.monospacedDigit().bold())
                .textSelection(.enabled)
            if let listenURL, f.type != "ASOS_AWOS" {
                Button { showListen = true } label: {
                    Image(systemName: "headphones").font(.subheadline)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Listen on LiveATC")
                .sheet(isPresented: $showListen) {
                    NavigationStack {
                        WebChartView(title: "LiveATC", url: listenURL)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) { Button("Done") { showListen = false } }
                            }
                    }
                }
            }
        }
    }
}

private struct InfoRow: View {
    let label: String
    let value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

private struct PhoneRow: View {
    let label: String
    let phone: String

    var body: some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            if let url = NASRText.telURL(phone) { Link(phone, destination: url) } else { Text(phone) }
        }
        .font(.subheadline)
    }
}
