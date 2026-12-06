import SwiftUI
import Security

// MARK: - Keychain-backed credentials for the official FAA NOTAM API (api.faa.gov)

enum NOTAMCredentials {
    private static let service = "metars.faa.notamapi"

    static func value(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func store(_ key: String, _ value: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: key]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static var clientID: String? { value("client_id") }
    static var clientSecret: String? { value("client_secret") }
    static var isConfigured: Bool { !(clientID ?? "").isEmpty && !(clientSecret ?? "").isEmpty }
}

// MARK: - Model (tolerant decoding of the NOTAM API geoJSON response)

struct NOTAMItem: Identifiable, Hashable {
    let id: String
    let number: String
    let location: String
    let classification: String
    let issued: Date?
    let start: Date?
    let end: Date?
    let endEstimated: Bool
    let permanent: Bool
    let text: String
    let schedule: String?

    var keyword: String {
        let words = text.uppercased().split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        // Domestic format: "!LOC NN/NNN LOC KEYWORD ..." -> first known keyword wins
        let known = ["RWY", "TWY", "APRON", "AD", "NAV", "COM", "SVC", "OBST", "AIRSPACE", "IAP", "SID", "STAR",
                     "ODP", "CHART", "DATA", "SPECIAL", "ROUTE", "VFP", "FDC"]
        if classification.uppercased() == "FDC" { return "FDC" }
        return words.first(where: { known.contains($0) }) ?? "OTHER"
    }

    var isClosure: Bool { text.uppercased().contains("CLSD") }
    var isActive: Bool {
        let now = Date()
        return (start ?? .distantPast) <= now && now <= (end ?? .distantFuture)
    }
}

enum NOTAMService {
    static let docsURL = URL(string: "https://api.faa.gov/notamapi/")!
    static let searchURL = URL(string: "https://notams.aim.faa.gov/notamSearch/nsapp.html#/")!

    static func fetch(location: String) async throws -> [NOTAMItem] {
        guard let id = NOTAMCredentials.clientID, let secret = NOTAMCredentials.clientSecret,
              !id.isEmpty, !secret.isEmpty else {
            throw NSError(domain: "NOTAM", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "Add your FAA NOTAM API keys in the About tab."])
        }
        var all: [NOTAMItem] = []
        var page = 1
        var totalPages = 1
        repeat {
            var comps = URLComponents(string: "https://external-api.faa.gov/notamapi/v1/notams")!
            comps.queryItems = [
                URLQueryItem(name: "domesticLocation", value: location),
                URLQueryItem(name: "responseFormat", value: "geoJson"),
                URLQueryItem(name: "pageSize", value: "200"),
                URLQueryItem(name: "pageNum", value: String(page))
            ]
            var req = URLRequest(url: comps.url!)
            req.setValue(id, forHTTPHeaderField: "client_id")
            req.setValue(secret, forHTTPHeaderField: "client_secret")
            req.timeoutInterval = 30
            let (data, resp) = try await URLSession.shared.data(for: req.allowingSatellite())
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let msg = status == 401 || status == 403
                    ? "The FAA rejected the API keys (HTTP \(status)). Check them in the About tab."
                    : "FAA NOTAM API returned HTTP \(status)."
                throw NSError(domain: "NOTAM", code: status, userInfo: [NSLocalizedDescriptionKey: msg])
            }
            let (items, pages) = try parse(data)
            all += items
            totalPages = pages
            page += 1
        } while page <= totalPages && page <= 10
        // De-duplicate and sort: active first, then newest start
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }
            .sorted { ($0.isActive ? 0 : 1, -($0.start?.timeIntervalSince1970 ?? 0)) < ($1.isActive ? 0 : 1, -($1.start?.timeIntervalSince1970 ?? 0)) }
    }

    static func parse(_ data: Data) throws -> ([NOTAMItem], Int) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], 1) }
        let pages = (root["totalPages"] as? Int) ?? 1
        let items = (root["items"] as? [[String: Any]]) ?? []
        let out: [NOTAMItem] = items.compactMap { item in
            let props = item["properties"] as? [String: Any]
            let core = props?["coreNOTAMData"] as? [String: Any]
            guard let n = core?["notam"] as? [String: Any] else { return nil }
            let translations = (core?["notamTranslation"] as? [[String: Any]]) ?? []
            let local = translations.first { ($0["type"] as? String) == "LOCAL_FORMAT" }
            let text = (local?["simpleText"] as? String)
                ?? (local?["formattedText"] as? String)
                ?? (n["text"] as? String) ?? ""
            let endRaw = n["effectiveEnd"] as? String ?? ""
            return NOTAMItem(
                id: (n["id"] as? String) ?? UUID().uuidString,
                number: (n["number"] as? String) ?? "",
                location: (n["location"] as? String) ?? (n["icaoLocation"] as? String) ?? "",
                classification: (n["classification"] as? String) ?? "",
                issued: date(n["issued"]),
                start: date(n["effectiveStart"]),
                end: date(endRaw),
                endEstimated: endRaw.hasSuffix("EST") || (n["effectiveEndEstimated"] as? Bool ?? false),
                permanent: endRaw.uppercased().hasPrefix("PERM"),
                text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                schedule: n["schedule"] as? String
            )
        }
        return (out, pages)
    }

    private static func date(_ any: Any?) -> Date? {
        guard var s = any as? String, !s.isEmpty else { return nil }
        s = s.replacingOccurrences(of: "EST", with: "").trimmingCharacters(in: .whitespaces)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss", "yyyyMMddHHmm", "MM/dd/yyyy HHmm"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d }
        }
        return nil
    }
}

// MARK: - Views

/// Compact section shown on the airport page.
struct NOTAMSection: View {
    let location: String
    @State private var items: [NOTAMItem] = []
    @State private var errorMessage: String?
    @State private var loading = false
    @State private var configured = NOTAMCredentials.isConfigured

    var body: some View {
        Section {
            if !configured {
                Text("Live NOTAMs need free FAA NOTAM API keys. Add them in the About tab.")
                    .font(.subheadline).foregroundStyle(.secondary)
                NavigationLink {
                    WebChartView(title: "FAA NOTAM Search", url: NOTAMService.searchURL)
                } label: { Label("Open FAA NOTAM Search", systemImage: "safari") }
            } else if loading && items.isEmpty {
                HStack { ProgressView(); Text("Loading NOTAMs…").foregroundStyle(.secondary) }
            } else if let errorMessage {
                Text(errorMessage).font(.subheadline).foregroundStyle(.red)
                Button("Retry") { Task { await load() } }
            } else if items.isEmpty {
                Text("No NOTAMs for \(location).").foregroundStyle(.secondary)
            } else {
                ForEach(items.prefix(5)) { NOTAMRow(item: $0, compact: true) }
                NavigationLink {
                    NOTAMListView(location: location, items: items)
                } label: {
                    Text("All \(items.count) NOTAMs").bold()
                }
            }
        } header: {
            HStack {
                Text("NOTAMs")
                if !items.isEmpty {
                    Text("\(items.count)").font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.orange.opacity(0.25)).clipShape(Capsule())
                }
            }
        }
        .task {
            configured = NOTAMCredentials.isConfigured
            if configured { await load() }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            items = try await NOTAMService.fetch(location: location)
            errorMessage = nil
        } catch let err {
            errorMessage = err.localizedDescription
        }
    }
}

struct NOTAMListView: View {
    let location: String
    let items: [NOTAMItem]
    @State private var filter = "All"

    private var categories: [String] {
        ["All"] + Array(Set(items.map(\.keyword))).sorted()
    }
    private var shown: [NOTAMItem] {
        filter == "All" ? items : items.filter { $0.keyword == filter }
    }

    var body: some View {
        List {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(categories, id: \.self) { c in
                            let count = c == "All" ? items.count : items.filter { $0.keyword == c }.count
                            Button("\(NOTAMListView.label(c)) \(count)") { filter = c }
                                .buttonStyle(.bordered)
                                .tint(filter == c ? .accentColor : .gray)
                        }
                    }
                }
            }
            ForEach(shown) { NOTAMRow(item: $0, compact: false) }
        }
        .navigationTitle("\(location) NOTAMs")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func label(_ k: String) -> String {
        switch k {
        case "RWY": return "Runway"; case "TWY": return "Taxiway"; case "AD": return "Aerodrome"
        case "NAV": return "Navaid"; case "COM": return "Comms"; case "SVC": return "Services"
        case "OBST": return "Obstacle"; case "AIRSPACE": return "Airspace"; case "APRON": return "Apron"
        case "IAP", "FDC": return "Procedures"; case "SID": return "Departures"; case "STAR": return "Arrivals"
        case "ODP": return "Obstacle DP"; case "CHART": return "Charts"; case "OTHER": return "Other"
        default: return k.capitalized
        }
    }
}

struct NOTAMRow: View {
    let item: NOTAMItem
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(NOTAMListView.label(item.keyword))
                    .font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(tagColor.opacity(0.2)).foregroundStyle(tagColor)
                    .clipShape(Capsule())
                if !item.number.isEmpty {
                    Text(item.number).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                Text(item.isActive ? "ACTIVE" : "UPCOMING")
                    .font(.caption2.bold())
                    .foregroundStyle(item.isActive ? .green : .blue)
            }
            Text(item.text)
                .font(.system(.footnote, design: .monospaced))
                .lineLimit(compact ? 4 : nil)
                .textSelection(.enabled)
            Text(validity).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var tagColor: Color {
        if item.isClosure { return .red }
        switch item.keyword {
        case "RWY", "TWY", "AD", "APRON": return .orange
        case "OBST": return .purple
        case "IAP", "FDC", "SID", "STAR", "ODP", "CHART": return .blue
        default: return .gray
        }
    }

    private var validity: String {
        let f = DateFormatter()
        f.dateFormat = "MMM d HH:mm"
        f.timeZone = TimeZone(identifier: "UTC")
        let start = item.start.map { f.string(from: $0) + "Z" } ?? "?"
        let end: String
        if item.permanent { end = "PERM" }
        else { end = item.end.map { f.string(from: $0) + "Z" + (item.endEstimated ? " (est)" : "") } ?? "until further notice" }
        return "\(start) → \(end)"
    }
}

struct NOTAMKeysSection: View {
    @State private var clientID = NOTAMCredentials.clientID ?? ""
    @State private var clientSecret = NOTAMCredentials.clientSecret ?? ""
    @State private var saved = NOTAMCredentials.isConfigured
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        Section {
            TextField("client_id", text: $clientID)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("client_secret", text: $clientSecret)
            HStack {
                Button("Save") {
                    NOTAMCredentials.store("client_id", clientID.trimmingCharacters(in: .whitespacesAndNewlines))
                    NOTAMCredentials.store("client_secret", clientSecret.trimmingCharacters(in: .whitespacesAndNewlines))
                    saved = NOTAMCredentials.isConfigured
                    testResult = nil
                }
                .disabled(clientID.isEmpty || clientSecret.isEmpty)
                Spacer()
                Button(testing ? "Testing…" : "Test") {
                    Task {
                        testing = true
                        defer { testing = false }
                        do {
                            let n = try await NOTAMService.fetch(location: "BED").count
                            testResult = "✓ Keys work (\(n) NOTAMs for BED)."
                        } catch let err {
                            testResult = "✗ \(err.localizedDescription)"
                        }
                    }
                }
                .disabled(!saved || testing)
                Spacer()
                Button("Remove", role: .destructive) {
                    NOTAMCredentials.store("client_id", "")
                    NOTAMCredentials.store("client_secret", "")
                    clientID = ""; clientSecret = ""
                    saved = false
                    testResult = nil
                }
                .disabled(!saved)
            }
            .buttonStyle(.borderless)
            if let testResult { Text(testResult).font(.caption) }
            Link("Get keys at api.faa.gov", destination: NOTAMService.docsURL)
        } header: {
            HStack {
                Text("FAA NOTAM API keys")
                Spacer()
                Text(saved ? "CONFIGURED" : "NOT SET").foregroundStyle(saved ? .green : .orange)
            }
        } footer: {
            Text("Keys are stored only in this iPhone's Keychain.")
        }
    }
}
