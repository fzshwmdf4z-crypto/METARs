import SwiftUI
import MapKit

// MARK: - Model

enum WxKind: String, CaseIterable, Identifiable {
    case metar, taf, pirep, sigmet, gairmet, navaid
    var id: String { rawValue }

    var title: String {
        switch self {
        case .metar: return "METARs"
        case .taf: return "TAFs"
        case .pirep: return "PIREPs"
        case .sigmet: return "SIGMETs/AIRMETs"
        case .gairmet: return "G-AIRMETs"
        case .navaid: return "NAVAIDs"
        }
    }

    var icon: String {
        switch self {
        case .metar: return "thermometer.sun"
        case .taf: return "clock.badge"
        case .pirep: return "person.wave.2"
        case .sigmet: return "exclamationmark.triangle"
        case .gairmet: return "square.dashed"
        case .navaid: return "dot.radiowaves.left.and.right"
        }
    }

    /// Constrained-network policy for this layer.
    var source: DataSource? {
        switch self {
        case .metar, .taf: return .mapMetarTaf
        case .pirep: return .pirep
        case .sigmet: return .sigmet
        case .gairmet: return .gairmet
        case .navaid: return .navaid
        }
    }

    /// Station/point products are requested for the visible area only.
    var usesBBox: Bool { [.metar, .taf, .pirep, .navaid].contains(self) }

    func url(bbox: String?) -> URL {
        let base = "https://aviationweather.gov/api/data/"
        var q: String
        switch self {
        case .metar: q = "metar?format=geojson"
        case .taf: q = "taf?format=geojson"
        case .pirep: q = "pirep?format=geojson&age=2"
        case .navaid: q = "navaid?format=geojson"
        case .sigmet: q = "airsigmet?format=geojson"
        case .gairmet: q = "gairmet?format=geojson"
        }
        if let bbox { q += "&bbox=\(bbox)" }
        return URL(string: base + q)!
    }
}

struct WxItem: Identifiable {
    let id: String
    let kind: WxKind
    let station: String?
    let title: String
    let subtitle: String
    let raw: String
    let fields: [(String, String)]
    let color: UIColor
    let glyph: String
}

final class WxAnnotation: MKPointAnnotation { var item: WxItem! }
final class WxPolygon: MKPolygon { var item: WxItem! }
final class WxPolyline: MKPolyline { var item: WxItem! }

// MARK: - Store

@MainActor
final class WxStore: ObservableObject {
    static let shared = WxStore()

    @Published var points: [WxKind: [(CLLocationCoordinate2D, WxItem)]] = [:]
    @Published var shapes: [WxKind: [([CLLocationCoordinate2D], Bool, WxItem)]] = [:]  // (coords, isPolygon, item)
    @Published var status: [WxKind: String] = [:]
    @Published var version = 0
    @Published var loading = false

    private var lastBBox: [WxKind: String] = [:]
    private var lastNational: [WxKind: Date] = [:]

    func clear(_ kind: WxKind) {
        points[kind] = nil
        shapes[kind] = nil
        status[kind] = nil
        lastBBox[kind] = nil
        lastNational[kind] = nil
        version += 1
    }

    func update(enabled: Set<WxKind>, region: MKCoordinateRegion, force: Bool = false) async {
        for k in WxKind.allCases where !enabled.contains(k) && (points[k] != nil || shapes[k] != nil) { clear(k) }
        loading = true
        defer { loading = false }
        let span = region.span
        let bbox = String(format: "%.3f,%.3f,%.3f,%.3f",
                          region.center.latitude - span.latitudeDelta / 2, region.center.longitude - span.longitudeDelta / 2,
                          region.center.latitude + span.latitudeDelta / 2, region.center.longitude + span.longitudeDelta / 2)
        let constrained = NetGate.constrained
        for kind in WxKind.allCases where enabled.contains(kind) {
            if let src = kind.source, !NetGate.allows(src) {
                status[kind] = "Off (constrained network)"
                if points[kind] != nil || shapes[kind] != nil { points[kind] = nil; shapes[kind] = nil; version += 1 }
                continue
            }
            if kind.usesBBox {
                guard span.latitudeDelta <= (constrained ? 2 : 7) else {
                    status[kind] = "Zoom in to load"
                    if points[kind] != nil { points[kind] = nil; version += 1 }
                    continue
                }
                if !force, lastBBox[kind] == bbox { continue }
                lastBBox[kind] = bbox
                await load(kind, bbox: bbox)
            } else {
                if !force, let t = lastNational[kind], Date().timeIntervalSince(t) < (constrained ? 900 : 300) { continue }
                lastNational[kind] = Date()
                await load(kind, bbox: nil)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)   // be polite to the API
        }
    }

    private func load(_ kind: WxKind, bbox: String?) async {
        do {
            var req = URLRequest(url: kind.url(bbox: bbox), timeoutInterval: 25)
            req.setValue("METARs-iOS/2.4 (personal app)", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 204 || data.isEmpty {
                points[kind] = []; shapes[kind] = []
                status[kind] = "None"
                version += 1
                return
            }
            guard code == 200 else { status[kind] = code == 429 ? "Rate limited, retry shortly" : "HTTP \(code)"; return }
            let parsed = try WxParser.parse(kind, data)
            points[kind] = parsed.points
            shapes[kind] = parsed.shapes
            let n = parsed.points.count + parsed.shapes.count
            status[kind] = "\(n) shown" + (n >= 400 ? " (limit, zoom in)" : "")
            version += 1
        } catch let err {
            status[kind] = err.localizedDescription
        }
    }
}

// MARK: - GeoJSON → items

enum WxParser {
    static func parse(_ kind: WxKind, _ data: Data) throws
        -> (points: [(CLLocationCoordinate2D, WxItem)], shapes: [([CLLocationCoordinate2D], Bool, WxItem)]) {
        let root = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        var pts: [(CLLocationCoordinate2D, WxItem)] = []
        var shp: [([CLLocationCoordinate2D], Bool, WxItem)] = []
        for (n, f) in ((root["features"] as? [[String: Any]]) ?? []).enumerated() {
            let p = f["properties"] as? [String: Any] ?? [:]
            guard let g = f["geometry"] as? [String: Any], let type = g["type"] as? String else { continue }
            // G-AIRMETs come in several forecast hours; show the current snapshot only.
            if kind == .gairmet, let fc = p["forecast"], "\(fc)" != "0" { continue }
            let item = makeItem(kind, p, index: n)
            switch type {
            case "Point":
                if let c = g["coordinates"] as? [Double], c.count >= 2 {
                    pts.append((CLLocationCoordinate2D(latitude: c[1], longitude: c[0]), item))
                }
            case "Polygon":
                if let rings = g["coordinates"] as? [[[Double]]], let outer = rings.first {
                    shp.append((coords(outer), true, item))
                }
            case "MultiPolygon":
                for poly in (g["coordinates"] as? [[[[Double]]]]) ?? [] {
                    if let outer = poly.first { shp.append((coords(outer), true, item)) }
                }
            case "LineString":
                if let line = g["coordinates"] as? [[Double]] { shp.append((coords(line), false, item)) }
            case "MultiLineString":
                for line in (g["coordinates"] as? [[[Double]]]) ?? [] { shp.append((coords(line), false, item)) }
            default:
                break
            }
        }
        return (pts, shp.filter { $0.0.count >= 2 })
    }

    private static func coords(_ a: [[Double]]) -> [CLLocationCoordinate2D] {
        a.compactMap { $0.count >= 2 ? CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) : nil }
    }

    private static func str(_ p: [String: Any], _ keys: [String]) -> String? {
        for k in keys { if let v = p[k], !(v is NSNull) { let s = "\(v)"; if !s.isEmpty { return s } } }
        return nil
    }

    static func makeItem(_ kind: WxKind, _ p: [String: Any], index: Int) -> WxItem {
        let station = str(p, ["id", "icaoId", "station", "stationId"])
        let raw = str(p, ["rawOb", "rawTAF", "rawTaf", "rawAirSigmet", "rawSigmet", "rawText", "rawPirep", "raw"]) ?? ""
        let skip: Set<String> = ["rawOb", "rawTAF", "rawTaf", "rawAirSigmet", "rawSigmet", "rawText", "rawPirep", "raw", "coords"]
        let fields = p.filter { !skip.contains($0.key) && !($0.value is NSNull) && !($0.value is [Any]) && !($0.value is [String: Any]) }
            .map { ($0.key, "\($0.value)") }
            .filter { !$0.1.isEmpty }
            .sorted { $0.0 < $1.0 }

        switch kind {
        case .metar:
            let cat = (str(p, ["fltcat", "fltCat", "flightCategory"]) ?? "").uppercased()
            let color: UIColor = cat == "VFR" ? .systemGreen : cat == "MVFR" ? .systemBlue
                : cat == "IFR" ? .systemRed : cat == "LIFR" ? .systemPurple : .systemGray
            return WxItem(id: "metar-\(station ?? "\(index)")", kind: kind, station: station,
                          title: station ?? "METAR", subtitle: cat.isEmpty ? "METAR" : cat,
                          raw: raw, fields: fields, color: color, glyph: short(station))
        case .taf:
            return WxItem(id: "taf-\(station ?? "\(index)")", kind: kind, station: station,
                          title: station ?? "TAF", subtitle: "TAF", raw: raw, fields: fields,
                          color: .systemTeal, glyph: "TAF")
        case .pirep:
            let urgent = raw.contains(" UUA ") || (str(p, ["pirepType", "reportType"]) ?? "").contains("UUA")
            let tb = str(p, ["tbInt1", "turbIntensity"]), ic = str(p, ["icgInt1", "iceIntensity"])
            var sub = [tb.map { "Turb \($0)" }, ic.map { "Ice \($0)" }].compactMap { $0 }.joined(separator: " · ")
            if let fl = str(p, ["fltlvl", "fltLvl", "altitude"]) { sub = "FL\(fl)" + (sub.isEmpty ? "" : " · \(sub)") }
            return WxItem(id: "pirep-\(index)", kind: kind, station: nil,
                          title: urgent ? "Urgent PIREP (UUA)" : "PIREP" + (str(p, ["acType", "aircraft"]).map { " · \($0)" } ?? ""),
                          subtitle: sub.isEmpty ? "Pilot report" : sub, raw: raw, fields: fields,
                          color: urgent ? .systemRed : .systemIndigo, glyph: urgent ? "UUA" : "UA")
        case .sigmet:
            let hazard = (str(p, ["hazard"]) ?? "").uppercased()
            let type = str(p, ["airSigmetType", "type"]) ?? "SIGMET"
            return WxItem(id: "sig-\(index)", kind: kind, station: nil,
                          title: "\(type) \(hazard)".trimmingCharacters(in: .whitespaces),
                          subtitle: [str(p, ["severity"]), altRange(p)].compactMap { $0 }.joined(separator: " · "),
                          raw: raw, fields: fields, color: hazardColor(hazard), glyph: "")
        case .gairmet:
            let hazard = (str(p, ["hazard"]) ?? "").uppercased()
            let product = (str(p, ["product", "tag"]) ?? "").uppercased()
            return WxItem(id: "gair-\(index)", kind: kind, station: nil,
                          title: "G-AIRMET \(product) \(hazard)".trimmingCharacters(in: .whitespaces),
                          subtitle: [str(p, ["validTime"]), altRange(p), str(p, ["due_to", "dueTo"])].compactMap { $0 }.joined(separator: " · "),
                          raw: raw, fields: fields, color: hazardColor(hazard), glyph: "")
        case .navaid:
            let type = str(p, ["type"]) ?? "NAVAID"
            let name = str(p, ["name"]) ?? ""
            let freq = str(p, ["freq", "frequency"]) ?? ""
            return WxItem(id: "nav-\(station ?? "\(index)")", kind: kind, station: station,
                          title: "\(station ?? "") \(name.capitalized)".trimmingCharacters(in: .whitespaces),
                          subtitle: [type, freq].filter { !$0.isEmpty }.joined(separator: " · "),
                          raw: raw, fields: fields, color: .systemCyan, glyph: station ?? "NAV")
        }
    }

    private static func short(_ id: String?) -> String {
        guard let id else { return "" }
        return id.count == 4 && id.hasPrefix("K") ? String(id.dropFirst()) : id
    }

    private static func altRange(_ p: [String: Any]) -> String? {
        let lo = str(p, ["altitudeLow1", "base", "altLow"]), hi = str(p, ["altitudeHi1", "top", "altHi"])
        if lo == nil && hi == nil { return nil }
        return "\(lo ?? "SFC")–\(hi ?? "?") ft"
    }

    static func hazardColor(_ h: String) -> UIColor {
        if h.contains("CONV") || h.contains("TS") { return .systemRed }
        if h.contains("TURB") || h.contains("LLWS") || h.contains("SFC_WND") || h.contains("WIND") { return .systemOrange }
        if h.contains("ICE") || h.contains("FZLVL") || h.contains("ICING") { return .systemBlue }
        if h.contains("IFR") || h.contains("MT_OBSC") || h.contains("MTN") { return .systemPurple }
        if h.contains("ASH") { return .systemGray }
        return .systemYellow
    }
}

// MARK: - Detail sheet

struct WxDetailView: View {
    let item: WxItem
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.subtitle.isEmpty ? item.kind.title : item.subtitle)
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color(item.color).opacity(0.2))
                        .foregroundStyle(Color(item.color))
                        .clipShape(Capsule())
                    Text(item.title).font(.headline)
                }
            }
            if !item.raw.isEmpty {
                Section("Report") {
                    Text(item.raw).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }
            }
            if let s = item.station, let e = nasr.resolve(s) {
                Section {
                    NavigationLink {
                        AirportInfoView(entry: e, nasr: nasr, tpp: tpp)
                    } label: { Label("\(e.id) airport info", systemImage: "info.circle") }
                }
            }
            if !item.fields.isEmpty {
                Section("Details") {
                    ForEach(item.fields, id: \.0) { k, v in
                        HStack(alignment: .firstTextBaseline) {
                            Text(k).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text(v).font(.caption).multilineTextAlignment(.trailing)
                        }
                    }
                }
            }
            Section {
                EmptyView()
            } footer: {
                Text("Source: aviationweather.gov Data API.")
            }
        }
        .navigationTitle(item.kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
