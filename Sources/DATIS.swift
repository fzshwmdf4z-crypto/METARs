import SwiftUI

struct DATISEntry: Decodable, Identifiable {
    let airport: String?
    let type: String?
    let code: String?
    let datis: String?
    let time: String?
    let updatedAt: String?
    var id: String { "\(airport ?? "")-\(type ?? "")-\(code ?? "")" }
}

/// Which airports have D-ATIS (official FAA NASR list, republished each 28-day cycle) plus live text from atis.info.
@MainActor
final class DATISStore: ObservableObject {
    static let shared = DATISStore()
    @Published private(set) var airports: Set<String> = []     // both FAA ids and ICAO ids
    @Published private(set) var effective: String?
    @Published private(set) var fetched: Date?
    @Published var status: String?

    private static let listURL = NASRStore.base.appendingPathComponent("datis.json")
    private static var cacheFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("datis-airports.json")
    }
    static let refreshInterval: TimeInterval = 7 * 86_400

    private struct ListFile: Codable {
        struct A: Codable { let id: String; let icao: String }
        let effective: String
        let airports: [A]
        var fetched: Date?
    }

    init() {
        if let d = try? Data(contentsOf: Self.cacheFile), let l = try? Self.decoder.decode(ListFile.self, from: d) {
            apply(l)
        }
    }

    func refreshIfNeeded(force: Bool = false) async {
        if !force, let f = fetched, Date().timeIntervalSince(f) < Self.refreshInterval,
           NASRStore.shared.effective == nil || NASRStore.shared.effective == effective { return }
        do {
            var req = URLRequest(url: Self.listURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            req.setValue("METARs-iOS", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req.allowingSatellite())
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { status = "D-ATIS list unavailable"; return }
            var l = try JSONDecoder().decode(ListFile.self, from: data)
            l.fetched = Date()
            try? FileManager.default.createDirectory(at: Self.cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Self.encoder.encode(l).write(to: Self.cacheFile, options: .atomic)
            apply(l)
            status = nil
        } catch let err {
            status = "D-ATIS list: \(err.localizedDescription)"
        }
    }

    private func apply(_ l: ListFile) {
        var s = Set<String>()
        for a in l.airports {
            s.insert(a.id)
            if !a.icao.isEmpty { s.insert(a.icao) }
        }
        airports = s
        effective = l.effective
        fetched = l.fetched
    }

    func clear() {
        try? FileManager.default.removeItem(at: Self.cacheFile)
        airports = []; effective = nil; fetched = nil
    }

    func has(_ station: String) -> Bool {
        let s = station.uppercased()
        return airports.contains(s) || (s.count == 4 && s.hasPrefix("K") && airports.contains(String(s.dropFirst())))
    }

    static func icao(for station: String) -> String {
        let s = station.uppercased()
        return s.count == 3 ? "K\(s)" : s
    }

    static func fetch(_ station: String) async throws -> [DATISEntry] {
        let url = URL(string: "https://atis.info/api/\(icao(for: station))")!
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("METARs-iOS", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req.allowingSatellite())
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "DATIS", code: (resp as? HTTPURLResponse)?.statusCode ?? 0,
                          userInfo: [NSLocalizedDescriptionKey: "D-ATIS not available right now."])
        }
        return try JSONDecoder().decode([DATISEntry].self, from: data)
    }

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

struct StationID: Identifiable { let id: String }

struct DATISView: View {
    let station: String
    @State private var entries: [DATISEntry] = []
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        List {
            if loading && entries.isEmpty {
                HStack { ProgressView(); Text("Loading D-ATIS…").foregroundStyle(.secondary) }
            }
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(entries) { e in
                Section {
                    Text(e.datis ?? "").font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                } header: {
                    HStack {
                        if let c = e.code {
                            Text("INFO \(c)").font(.headline)
                        }
                        Text(label(e.type)).font(.caption)
                        Spacer()
                        if let t = e.time { Text(Self.timeText(t)).font(.caption.monospaced()) }
                    }
                }
            }
            Section {
                EmptyView()
            } footer: {
                Text("Digital ATIS via atis.info (FAA D-ATIS). Confirm on frequency.")
            }
        }
        .navigationTitle("\(DATISStore.icao(for: station)) D-ATIS")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    /// "1851" → "1851Z · 1:51 PM EST · 23m ago"
    static func timeText(_ hhmm: String) -> String {
        guard hhmm.count == 4, let h = Int(hhmm.prefix(2)), let m = Int(hhmm.suffix(2)) else { return "\(hhmm)Z" }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let now = Date()
        var comps = utc.dateComponents([.year, .month, .day], from: now)
        comps.hour = h; comps.minute = m
        guard var date = utc.date(from: comps) else { return "\(hhmm)Z" }
        if date > now.addingTimeInterval(600) { date = date.addingTimeInterval(-86_400) }
        let local = DateFormatter()
        local.dateFormat = "h:mm a zzz"
        let mins = Int(now.timeIntervalSince(date) / 60)
        let ago = mins < 60 ? "\(mins)m ago" : "\(mins / 60)h \(mins % 60)m ago"
        return "\(hhmm)Z · \(local.string(from: date)) · \(ago)"
    }

    private func label(_ t: String?) -> String {
        switch t?.lowercased() {
        case "arr": return "ARRIVAL"
        case "dep": return "DEPARTURE"
        default: return "COMBINED"
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            entries = try await DATISStore.fetch(station)
            error = entries.isEmpty ? "No D-ATIS currently published." : nil
        } catch let err {
            error = err.localizedDescription
        }
    }
}
