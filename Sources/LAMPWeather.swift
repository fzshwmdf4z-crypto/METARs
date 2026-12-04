import SwiftUI
import MapKit
import UIKit

// MARK: - Data

/// One airport's NWS LAMP (Localized Aviation MOS Program) forecast, from the official MDL station
/// file `lmp.tHHMMz.fltcat.f001-f038.txt` on NOMADS: hourly flight category, ceiling and visibility
/// categories, and the probabilities behind them, for 38 hours.
struct LAMPStation: Identifiable {
    let id: String
    let name: String
    var coordinate: CLLocationCoordinate2D?
    let flt: [String]          // V, M, I, L, VL
    let cig: [Int]             // 1…8 (see LAMPCodes.cig)
    let vis: [Int]             // 1…7
    let probs: [String: [Int]] // CPVL CPL CPI CP2K CPM CPVFR VPVL VPL VPI VPM VPVFR, percent
}

enum LAMPCodes {
    static let cig = [1: "< 200 ft", 2: "200–400 ft", 3: "500–900 ft", 4: "1,000–1,900 ft",
                      5: "2,000–3,000 ft", 6: "3,100–6,500 ft", 7: "6,600–12,000 ft", 8: "> 12,000 ft / none"]
    static let vis = [1: "< ½ SM", 2: "½–< 1 SM", 3: "1–< 2 SM", 4: "2–< 3 SM", 5: "3–5 SM", 6: "6 SM", 7: "> 6 SM"]
    static let flt = ["V": "VFR", "M": "MVFR", "I": "IFR", "L": "LIFR", "VL": "VLIFR"]

    static func color(flt: String) -> UIColor {
        switch flt {
        case "V": return UIColor(red: 0.13, green: 0.70, blue: 0.29, alpha: 1)
        case "M": return UIColor(red: 0.16, green: 0.45, blue: 0.95, alpha: 1)
        case "I": return UIColor(red: 0.90, green: 0.15, blue: 0.15, alpha: 1)
        case "L": return UIColor(red: 0.80, green: 0.20, blue: 0.80, alpha: 1)
        case "VL": return UIColor(red: 0.42, green: 0.10, blue: 0.55, alpha: 1)
        default: return .gray
        }
    }
    /// Ceiling / visibility category → the flight category it implies.
    static func fltFor(cig c: Int) -> String { c <= 1 ? "VL" : c == 2 ? "L" : c == 3 ? "I" : c <= 5 ? "M" : "V" }
    static func fltFor(vis v: Int) -> String { v <= 1 ? "VL" : v == 2 ? "L" : v <= 4 ? "I" : v == 5 ? "M" : "V" }

    /// 0…100 % → white-yellow-orange-red-purple.
    static func color(percent p: Int) -> UIColor {
        let stops: [(Int, (CGFloat, CGFloat, CGFloat))] = [(0, (0.85, 0.95, 0.85)), (20, (1, 0.95, 0.4)), (40, (1, 0.7, 0.2)),
                                                           (60, (1, 0.35, 0.15)), (80, (0.85, 0.1, 0.2)), (100, (0.5, 0.05, 0.55))]
        let v = max(0, min(100, p))
        for i in 1..<stops.count where v <= stops[i].0 {
            let (a, ca) = stops[i - 1], (b, cb) = stops[i]
            let t = CGFloat(v - a) / CGFloat(b - a)
            return UIColor(red: ca.0 + (cb.0 - ca.0) * t, green: ca.1 + (cb.1 - ca.1) * t, blue: ca.2 + (cb.2 - ca.2) * t, alpha: 1)
        }
        return UIColor(red: 0.5, green: 0.05, blue: 0.55, alpha: 1)
    }

    /// Parse the whole station file. Each block: "<ID> <NAME> GFS LAMP HHMM UTC MM/DD/YYYY", "UTC" hour row,
    /// then FLT, the VFR/MVF/IFR/LIF/VLI timelines, CIG, VIS and probability rows.
    static func parse(_ text: String) -> (run: Date?, stations: [LAMPStation]) {
        var out: [LAMPStation] = []
        var run: Date?
        var id = "", name = ""
        var rows: [String: [String]] = [:]
        func flush() {
            guard !id.isEmpty, let f = rows["FLT"], !f.isEmpty else { return }
            let ints: (String) -> [Int] = { k in (rows[k] ?? []).map { Int($0) ?? 0 } }
            var p: [String: [Int]] = [:]
            for k in ["CPVL", "CPL", "CPI", "CP2K", "CPM", "CPVFR", "VPVL", "VPL", "VPI", "VPM", "VPVFR"] { p[k] = ints(k) }
            out.append(LAMPStation(id: id, name: name, coordinate: nil, flt: f, cig: ints("CIG"), vis: ints("VIS"), probs: p))
        }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.contains(" GFS LAMP ") || line.contains(" LAMP ") && line.contains(" UTC ") {
                flush()
                rows = [:]
                let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                id = parts.first ?? ""
                if let lampIdx = parts.firstIndex(of: "LAMP") {
                    name = parts[1..<max(1, lampIdx - 1)].joined(separator: " ").replacingOccurrences(of: "_", with: " ")
                    if run == nil, lampIdx + 3 < parts.count {
                        let f = DateFormatter()
                        f.locale = Locale(identifier: "en_US_POSIX")
                        f.timeZone = TimeZone(identifier: "UTC")
                        f.dateFormat = "HHmm MM/dd/yyyy"
                        run = f.date(from: parts[lampIdx + 1] + " " + parts[lampIdx + 3])
                    }
                } else { name = "" }
                continue
            }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let key = parts.first else { continue }
            if ["FLT", "CIG", "VIS", "CPVL", "CPL", "CPI", "CP2K", "CPM", "CPVFR", "VPVL", "VPL", "VPI", "VPM", "VPVFR"].contains(key) {
                rows[key] = Array(parts.dropFirst())
            }
        }
        flush()
        return (run, out)
    }
}

// MARK: - Products

struct LAMPProduct: Identifiable, Hashable {
    let id: String
    let title: String
    let icon: String
    let isProbability: Bool

    static let all: [LAMPProduct] = [
        .init(id: "flt", title: "Flight category", icon: "airplane.circle", isProbability: false),
        .init(id: "cig", title: "Ceiling", icon: "arrow.up.to.line", isProbability: false),
        .init(id: "vis", title: "Visibility", icon: "eye", isProbability: false),
        .init(id: "CPI", title: "Chance of ceiling < 1,000 ft", icon: "percent", isProbability: true),
        .init(id: "CPM", title: "Chance of ceiling < 3,000 ft", icon: "percent", isProbability: true),
        .init(id: "VPI", title: "Chance of visibility < 3 SM", icon: "percent", isProbability: true)
    ]

    /// Color and whether it's worth shading (VFR / low chances aren't).
    func style(_ s: LAMPStation, _ h: Int) -> (UIColor, shade: Bool)? {
        switch id {
        case "flt":
            guard h < s.flt.count else { return nil }
            return (LAMPCodes.color(flt: s.flt[h]), s.flt[h] != "V")
        case "cig":
            guard h < s.cig.count else { return nil }
            let f = LAMPCodes.fltFor(cig: s.cig[h]); return (LAMPCodes.color(flt: f), f != "V")
        case "vis":
            guard h < s.vis.count else { return nil }
            let f = LAMPCodes.fltFor(vis: s.vis[h]); return (LAMPCodes.color(flt: f), f != "V")
        default:
            guard let row = s.probs[id], h < row.count else { return nil }
            return (LAMPCodes.color(percent: row[h]), row[h] >= 20)
        }
    }
}

// MARK: - Store

@MainActor
final class LAMPStore: ObservableObject {
    static let shared = LAMPStore()
    private static let d = UserDefaults.standard

    @Published var productID = d.string(forKey: "lampProduct") ?? "" { didSet { Self.d.set(productID, forKey: "lampProduct"); changed() } }
    /// Column in the forecast (0 = first hour after the run).
    @Published var hourIndex = 0 { didSet { version += 1 } }
    @Published var shade = d.object(forKey: "lampShade") as? Bool ?? true { didSet { Self.d.set(shade, forKey: "lampShade"); version += 1 } }
    @Published private(set) var stations: [LAMPStation] = []
    @Published private(set) var run: Date?
    @Published private(set) var status: String?
    @Published private(set) var loading = false
    @Published private(set) var version = 0

    var product: LAMPProduct? { LAMPProduct.all.first { $0.id == productID } }
    var hours: Int { stations.first?.flt.count ?? 0 }

    func validTime(_ i: Int) -> Date? {
        guard let run else { return nil }
        let top = floor(run.timeIntervalSince1970 / 3600) * 3600
        return Date(timeIntervalSince1970: top + Double(i + 1) * 3600)
    }

    func validText(_ i: Int) -> String {
        guard let v = validTime(i) else { return "—" }
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "HHmm'Z' EEE"
        let ahead = Int((v.timeIntervalSinceNow / 3600).rounded())
        return "\(f.string(from: v)) (\(v.formatted(date: .omitted, time: .shortened)) local)" + (ahead >= 0 ? " · +\(ahead) h" : "")
    }

    private func changed() {
        version += 1
        if product != nil { Task { await refreshIfNeeded() } }
    }

    private static var file: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("lamp", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("fltcat.txt")
    }

    /// Hourly LAMP runs are at HH30 and appear on NOMADS a few minutes later. Reuse the saved file
    /// until a newer run should exist.
    func refreshIfNeeded(force: Bool = false) async {
        if stations.isEmpty, let data = try? Data(contentsOf: Self.file), let text = String(data: data, encoding: .utf8) {
            await apply(text, note: "saved")
        }
        let newestExpected = Self.latestRun(Date())
        if !force, let r = run, r >= newestExpected { pointAtNow(); return }
        guard NetGate.online, !NetGate.constrained else {
            status = stations.isEmpty ? (NetGate.online ? "Off on constrained networks (about 4 MB)." : "No connection, and no LAMP data saved.")
                                      : "Offline · LAMP \(runText) run"
            return
        }
        guard !loading else { return }
        loading = true
        defer { loading = false }
        status = "Downloading LAMP (about 4 MB)…"
        // Try the newest run, then the two before it (a run can be a few minutes late).
        for k in 0..<3 {
            let r = newestExpected.addingTimeInterval(Double(-k) * 3600)
            if let current = run, r <= current { break }
            guard let url = Self.url(for: r) else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: NetGate.slowLink ? 180 : 60)
            req.setValue("METARs-iOS (personal, non-commercial)", forHTTPHeaderField: "User-Agent")
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                AppLog.shared.log("LAMP", "\(url.lastPathComponent): HTTP \(code), \(data.count) B")
                guard code == 200, let text = String(data: data, encoding: .utf8) else { continue }
                try? data.write(to: Self.file, options: .atomic)
                await apply(text, note: nil)
                return
            } catch {
                AppLog.shared.log("LAMP", "\(url.lastPathComponent): \(error.localizedDescription)")
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if stations.isEmpty { status = "Couldn't download LAMP data from NOAA." }
        else { status = "Couldn't refresh; showing the \(runText) run" }
    }

    var runText: String {
        guard let run else { return "—" }
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "HHmm'Z'"
        return f.string(from: run)
    }

    static func latestRun(_ now: Date) -> Date {
        // Runs at HH:30, posted ~HH:36; allow 10 minutes.
        let t = now.addingTimeInterval(-40 * 60).timeIntervalSince1970
        return Date(timeIntervalSince1970: floor(t / 3600) * 3600 + 1800)
    }

    static func url(for run: Date) -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd"
        let day = f.string(from: run)
        f.dateFormat = "HHmm"
        return URL(string: "https://nomads.ncep.noaa.gov/pub/data/nccf/com/lmp/prod/lmp.\(day)/lmp.t\(f.string(from: run))z.fltcat.f001-f038.txt")
    }

    private func apply(_ text: String, note: String?) async {
        let parsed = await Task.detached(priority: .userInitiated) { LAMPCodes.parse(text) }.value
        // Positions from the app's airport database (ICAO id, or K + FAA id).
        var byID: [String: CLLocationCoordinate2D] = [:]
        for e in NASRStore.shared.index {
            guard let c = e.coordinate else { continue }
            if !e.icao.isEmpty { byID[e.icao] = c }
            if byID[e.id] == nil { byID[e.id] = c }
            if e.id.count == 3, byID["K" + e.id] == nil { byID["K" + e.id] = c }
        }
        stations = parsed.stations.map { var s = $0; s.coordinate = byID[s.id] ?? byID[String(s.id.dropFirst())]; return s }
        run = parsed.run
        let placed = stations.filter { $0.coordinate != nil }.count
        status = "LAMP \(runText) run · \(placed.formatted()) airports" + (note.map { " · \($0)" } ?? "")
        pointAtNow()
        version += 1
    }

    /// Keep the slider on the same valid time when a newer run arrives; start at the current hour.
    private func pointAtNow() {
        guard let first = validTime(0) else { return }
        let i = Int((Date().timeIntervalSince(first) / 3600).rounded(.down)) + 1
        if hourIndex == 0 || hourIndex >= hours { hourIndex = max(0, min(hours - 1, i)) }
    }
}

// MARK: - Map overlay

final class LAMPOverlay: NSObject, MKOverlay {
    struct Dot { let id: String; let point: MKMapPoint; let color: CGColor; let shade: Bool; let metersToPoints: Double }
    let dots: [Dot]
    let shade: Bool
    let boundingMapRect = MKMapRect.world
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: 39, longitude: -98) }

    init(stations: [LAMPStation], product: LAMPProduct, hour: Int, shade: Bool) {
        self.shade = shade
        dots = stations.compactMap { s in
            guard let c = s.coordinate, let st = product.style(s, hour) else { return nil }
            return Dot(id: s.id, point: MKMapPoint(c), color: st.0.cgColor, shade: st.shade, metersToPoints: MKMapPointsPerMeterAtLatitude(c.latitude))
        }
    }

    /// Station nearest a map point, within `radius` map points.
    func nearest(to p: MKMapPoint, within radius: Double) -> Int? {
        var best: (Int, Double)?
        for (i, d) in dots.enumerated() {
            let dx = d.point.x - p.x, dy = d.point.y - p.y
            let dist = (dx * dx + dy * dy).squareRoot()
            if dist < radius, dist < (best?.1 ?? .infinity) { best = (i, dist) }
        }
        return best?.0
    }
}

final class LAMPRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let o = overlay as? LAMPOverlay else { return }
        let dotR = 6 / Double(zoomScale)                  // 6 pt on screen
        let shadeMeters = 25 * 1852.0                       // 25 NM around each station
        if o.shade {
            context.setAlpha(0.22)
            for d in o.dots where d.shade {
                let r = shadeMeters * d.metersToPoints
                let circle = MKMapRect(x: d.point.x - r, y: d.point.y - r, width: 2 * r, height: 2 * r)
                guard circle.intersects(mapRect) else { continue }
                context.setFillColor(d.color)
                context.fillEllipse(in: rect(for: circle))
            }
            context.setAlpha(1)
        }
        context.setLineWidth(CGFloat(1.2 / zoomScale))
        context.setStrokeColor(UIColor.white.cgColor)
        let area = mapRect.insetBy(dx: -2 * dotR, dy: -2 * dotR)
        for d in o.dots where area.contains(d.point) {
            let r = rect(for: MKMapRect(x: d.point.x - dotR, y: d.point.y - dotR, width: 2 * dotR, height: 2 * dotR))
            context.setFillColor(d.color)
            context.fillEllipse(in: r)
            context.strokeEllipse(in: r)
        }
    }
}

// MARK: - ☰ panel and station detail

struct LAMPPanelContent: View {
    @ObservedObject private var lamp = LAMPStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(LAMPProduct.all) { p in
                Toggle(isOn: Binding(get: { lamp.productID == p.id }, set: { lamp.productID = $0 ? p.id : "" })) {
                    Label(p.title, systemImage: p.icon)
                }
                .font(.subheadline)
            }
            if let p = lamp.product {
                if lamp.hours > 0 {
                    HStack(spacing: 8) {
                        Button { if lamp.hourIndex > 0 { lamp.hourIndex -= 1 } } label: { Image(systemName: "chevron.left") }
                            .disabled(lamp.hourIndex == 0)
                        VStack(spacing: 2) {
                            Slider(value: Binding(get: { Double(lamp.hourIndex) }, set: { lamp.hourIndex = Int($0.rounded()) }),
                                   in: 0...Double(max(lamp.hours - 1, 1)), step: 1)
                            Text(lamp.validText(lamp.hourIndex)).font(.caption2.monospacedDigit())
                        }
                        Button { if lamp.hourIndex < lamp.hours - 1 { lamp.hourIndex += 1 } } label: { Image(systemName: "chevron.right") }
                            .disabled(lamp.hourIndex >= lamp.hours - 1)
                    }
                    .buttonStyle(.borderless)
                }
                Toggle("Shade areas (25 NM)", isOn: $lamp.shade).font(.caption)
                legend(p)
                HStack {
                    if lamp.loading { ProgressView().controlSize(.mini) }
                    Text(lamp.status ?? "").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button { Task { await lamp.refreshIfNeeded(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                        .font(.caption).buttonStyle(.borderless).disabled(lamp.loading)
                }
            }
            Text("Experimental: NWS LAMP guidance (statistical forecasts for ~1,800 airports, hourly, 38 h) from NOAA. Tap an airport dot for its full forecast. Guidance only, not an official forecast.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .task { if lamp.product != nil { await lamp.refreshIfNeeded() } }
    }

    @ViewBuilder private func legend(_ p: LAMPProduct) -> some View {
        let items: [(UIColor, String)] = p.isProbability
            ? [0, 20, 40, 60, 80, 100].map { (LAMPCodes.color(percent: $0), "\($0)%") }
            : ["V", "M", "I", "L", "VL"].map { (LAMPCodes.color(flt: $0), LAMPCodes.flt[$0] ?? $0) }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 4)], alignment: .leading, spacing: 3) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                HStack(spacing: 3) {
                    Circle().fill(Color(uiColor: it.0)).frame(width: 9, height: 9)
                    Text(it.1).font(.caption2)
                }
            }
        }
    }
}

struct LAMPStationView: View {
    let station: LAMPStation
    @ObservedObject private var lamp = LAMPStore.shared

    var body: some View {
        List {
            Section {
                ForEach(0..<station.flt.count, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline) {
                        Text(lamp.validText(i).components(separatedBy: " (").first ?? "")
                            .font(.caption.monospacedDigit()).frame(width: 82, alignment: .leading)
                        Text(LAMPCodes.flt[station.flt[i]] ?? station.flt[i])
                            .font(.caption.bold()).foregroundStyle(Color(uiColor: LAMPCodes.color(flt: station.flt[i])))
                            .frame(width: 48, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Ceiling \(i < station.cig.count ? LAMPCodes.cig[station.cig[i]] ?? "?" : "?") · Vis \(i < station.vis.count ? LAMPCodes.vis[station.vis[i]] ?? "?" : "?")")
                                .font(.caption2)
                            Text("P(cig<1000) \(p("CPI", i))% · P(cig<3000) \(p("CPM", i))% · P(vis<3) \(p("VPI", i))%")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .listRowBackground(i == lamp.hourIndex ? Color.accentColor.opacity(0.12) : nil)
                }
            } header: {
                Text("\(station.id) \(station.name) · LAMP \(lamp.runText) run")
            } footer: {
                Text("NWS LAMP guidance. Ceiling and visibility are category ranges; percentages are the chance of a ceiling or visibility below the value.")
            }
        }
        .navigationTitle("LAMP \(station.id)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func p(_ k: String, _ i: Int) -> String {
        guard let r = station.probs[k], i < r.count else { return "–" }
        return "\(r[i])"
    }
}
