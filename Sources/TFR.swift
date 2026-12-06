import SwiftUI
import MapKit

/// Temporary Flight Restriction from tfr.faa.gov (list API + map-shape WFS).
struct TFR: Identifiable, Hashable {
    let id: String              // NOTAM id, e.g. "6/9929"
    let type: String            // VIP, SECURITY, HAZARDS, SPACE OPERATIONS, ...
    let facility: String
    let state: String
    let description: String
    let modified: String
    let polygons: [[CLLocationCoordinate2D]]

    static func == (a: TFR, b: TFR) -> Bool { a.id == b.id && a.modified == b.modified }
    func hash(into h: inout Hasher) { h.combine(id); h.combine(modified) }

    var detailURL: URL {
        URL(string: "https://tfr.faa.gov/tfr3/?page=detail_\(id.replacingOccurrences(of: "/", with: "_"))")!
    }

    var color: UIColor {
        let t = type.uppercased()
        if t.contains("VIP") || t.contains("SECURITY") || t.contains("PRESIDENT") { return .systemRed }
        if t.contains("SPACE") { return .systemPurple }
        if t.contains("HAZARD") || t.contains("FIRE") { return .systemOrange }
        return .systemRed
    }
}

final class TFRPolygon: MKPolygon {
    var tfr: TFR!
}

@MainActor
final class TFRStore: ObservableObject {
    static let shared = TFRStore()
    @Published var tfrs: [TFR] = []
    @Published var loading = false
    @Published var lastUpdated: Date?
    @Published var error: String?

    private static let listURL = URL(string: "https://tfr.faa.gov/tfrapi/getTfrList")!
    private static let shapesURL = URL(string: "https://tfr.faa.gov/geoserver/TFR/ows?service=WFS&version=1.1.0&request=GetFeature&typeName=TFR:V_TFR_LOC&maxFeatures=2000&outputFormat=application/json&srsname=EPSG:4326")!

    static var shapesFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("tfr-shapes.geojson")
    }
    static var savedShapesDate: Date? {
        (try? FileManager.default.attributesOfItem(atPath: shapesFile.path))?[.modificationDate] as? Date
    }

    func refreshIfStale() async {
        if let t = lastUpdated, Date().timeIntervalSince(t) < 600 { return }
        await refresh()
    }

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let l: Data, s: Data
            if NetGate.allows(.tfrShapes) {
                async let listData = Self.get(Self.listURL)
                async let shapeData = Self.get(Self.shapesURL)
                let pair = try await (listData, shapeData)
                l = pair.0
                s = pair.1
                try? s.write(to: Self.shapesFile, options: .atomic)
            } else {
                l = try await Self.get(Self.listURL)
                guard let saved = try? Data(contentsOf: Self.shapesFile) else {
                    throw NSError(domain: "TFR", code: 0, userInfo: [NSLocalizedDescriptionKey: "no saved TFR shapes (prepare on Wi-Fi first)"])
                }
                s = saved
            }
            tfrs = try Self.build(list: l, shapes: s)
            lastUpdated = Date()
            error = nil
        } catch let err {
            error = "TFRs unavailable: \(err.localizedDescription)"
        }
    }

    private static func get(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req.allowingSatellite())
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private static func build(list: Data, shapes: Data) throws -> [TFR] {
        let items = (try JSONSerialization.jsonObject(with: list) as? [[String: Any]]) ?? []
        var info: [String: [String: Any]] = [:]
        for i in items { if let id = i["notam_id"] as? String { info[id] = i } }

        var polys: [String: [[CLLocationCoordinate2D]]] = [:]
        var props: [String: [String: Any]] = [:]
        let root = (try JSONSerialization.jsonObject(with: shapes) as? [String: Any]) ?? [:]
        for f in (root["features"] as? [[String: Any]]) ?? [] {
            let p = f["properties"] as? [String: Any] ?? [:]
            guard let key = p["NOTAM_KEY"] as? String,
                  let id = key.split(separator: "-").first.map(String.init),
                  info[id] != nil,                          // only TFRs on the current list
                  let g = f["geometry"] as? [String: Any] else { continue }
            props[id] = p
            polys[id, default: []] += rings(g)
        }

        return info.compactMap { id, i -> TFR? in
            guard let shapes = polys[id], !shapes.isEmpty else { return nil }
            return TFR(id: id,
                       type: (i["type"] as? String) ?? (props[id]?["LEGAL"] as? String) ?? "TFR",
                       facility: (i["facility"] as? String) ?? "",
                       state: (i["state"] as? String) ?? "",
                       description: (i["description"] as? String) ?? (props[id]?["TITLE"] as? String) ?? "",
                       modified: (i["mod_date"] as? String) ?? "",
                       polygons: shapes)
        }
        .sorted { $0.id < $1.id }
    }

    /// Outer rings of a GeoJSON Polygon / MultiPolygon as coordinates.
    private static func rings(_ g: [String: Any]) -> [[CLLocationCoordinate2D]] {
        func ring(_ r: Any) -> [CLLocationCoordinate2D] {
            ((r as? [[Double]]) ?? []).compactMap { $0.count >= 2 ? CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) : nil }
        }
        switch g["type"] as? String {
        case "Polygon":
            if let rs = g["coordinates"] as? [Any], let outer = rs.first { return [ring(outer)].filter { $0.count >= 3 } }
        case "MultiPolygon":
            if let ps = g["coordinates"] as? [[Any]] {
                return ps.compactMap { $0.first.map(ring) }.filter { $0.count >= 3 }
            }
        default: break
        }
        return []
    }
}

struct TFRDetailView: View {
    let tfr: TFR

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(tfr.type.capitalized)
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color(tfr.color).opacity(0.2))
                        .foregroundStyle(Color(tfr.color))
                        .clipShape(Capsule())
                    Text(tfr.description).font(.headline)
                }
                .padding(.vertical, 4)
            }
            Section {
                row("NOTAM", tfr.id)
                row("Facility", tfr.facility)
                row("State", tfr.state)
                row("Last modified", tfr.modified)
                row("Areas", "\(tfr.polygons.count)")
            }
            Section {
                NavigationLink {
                    WebChartView(title: "TFR \(tfr.id)", url: tfr.detailURL)
                } label: { Label("Full NOTAM on tfr.faa.gov", systemImage: "doc.text") }
            } footer: {
                Text("Altitudes, times and exceptions are in the full NOTAM text. Depicted TFR data may not be complete; confirm with Flight Service (1-800-WX-BRIEF) before flight.")
            }
        }
        .navigationTitle("TFR \(tfr.id)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ l: String, _ v: String) -> some View {
        HStack { Text(l).foregroundStyle(.secondary); Spacer(); Text(v) }.font(.subheadline)
    }
}
