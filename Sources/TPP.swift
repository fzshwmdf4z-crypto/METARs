import Foundation

// MARK: - Model

struct TPPChart: Codable, Hashable, Identifiable {
    let code: String   // APD, IAP, DP, STAR, MIN, HOT, LAH, ODP ...
    let name: String
    let pdf: String
    var id: String { "\(code)|\(name)|\(pdf)" }
}

struct TPPAirport: Codable, Hashable, Identifiable {
    let ident: String
    let icao: String
    let name: String
    let city: String
    let state: String
    let military: Bool
    var charts: [TPPChart]
    var id: String { "\(state)|\(ident)|\(name)" }
}

struct TPPIndex: Codable {
    let cycle: String
    let from: String
    let to: String
    let airports: [TPPAirport]
}

// MARK: - Cycle math (28-day d-TPP cycles, numbered YYNN, effective 0901Z)

enum TPPCycle {
    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private static let period: TimeInterval = 28 * 86_400
    /// Cycle 2612 became effective 26 Nov 2026 at 0901Z.
    private static let anchor = utc.date(from: DateComponents(year: 2026, month: 11, day: 26, hour: 9, minute: 1))!

    static func effectiveDate(containing date: Date = Date()) -> Date {
        let n = (date.timeIntervalSince(anchor) / period).rounded(.down)
        return anchor.addingTimeInterval(n * period)
    }

    static func id(forEffective e: Date) -> String {
        let year = utc.component(.year, from: e)
        var number = 1
        var d = e
        while utc.component(.year, from: d.addingTimeInterval(-period)) == year {
            d = d.addingTimeInterval(-period)
            number += 1
        }
        return String(format: "%02d%02d", year % 100, number)
    }

    static func current() -> String { id(forEffective: effectiveDate()) }
    static func previous() -> String { id(forEffective: effectiveDate().addingTimeInterval(-period)) }

    static func metafileURL(_ cycle: String) -> URL {
        URL(string: "https://aeronav.faa.gov/d-tpp/\(cycle)/xml_data/d-tpp_Metafile.xml")!
    }

    static func chartURL(cycle: String, pdf: String) -> URL {
        URL(string: "https://aeronav.faa.gov/d-tpp/\(cycle)/\(pdf)")!
    }
}

// MARK: - XML parser

final class TPPParser: NSObject, XMLParserDelegate {
    private var cycle = "", from = "", to = ""
    private var state = "", city = ""
    private var airports: [TPPAirport] = []
    private var current: TPPAirport?
    private var record: [String: String] = [:]
    private var inRecord = false
    private var text = ""

    static func parse(_ data: Data) throws -> TPPIndex {
        let delegate = TPPParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw parser.parserError ?? URLError(.cannotParseResponse)
        }
        return TPPIndex(cycle: delegate.cycle, from: delegate.from, to: delegate.to, airports: delegate.airports)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "digital_tpp":
            cycle = attributeDict["cycle"] ?? ""
            from = attributeDict["from_edate"] ?? ""
            to = attributeDict["to_edate"] ?? ""
        case "state_code":
            state = attributeDict["ID"] ?? ""
        case "city_name":
            city = attributeDict["ID"] ?? ""
        case "airport_name":
            current = TPPAirport(ident: attributeDict["apt_ident"] ?? "",
                                 icao: attributeDict["icao_ident"] ?? "",
                                 name: attributeDict["ID"] ?? "",
                                 city: city, state: state,
                                 military: attributeDict["military"] == "Y",
                                 charts: [])
        case "record":
            inRecord = true
            record = [:]
        default:
            break
        }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        if inRecord && elementName != "record" {
            record[elementName] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch elementName {
        case "record":
            inRecord = false
            if record["useraction"] != "D", let pdf = record["pdf_name"], !pdf.isEmpty {
                current?.charts.append(TPPChart(code: record["chart_code"] ?? "",
                                                name: record["chart_name"] ?? "",
                                                pdf: pdf))
            }
        case "airport_name":
            if let a = current { airports.append(a) }
            current = nil
        default:
            break
        }
        text = ""
    }
}

// MARK: - Store (download once per cycle, cache to disk)

@MainActor
final class TPPStore: ObservableObject {
    static let shared = TPPStore()
    @Published var airports: [TPPAirport] = []
    @Published var cycle: String?
    @Published var validity: String?
    @Published var status: String?
    @Published var loading = false

    func load(force: Bool = false) async {
        loading = true
        defer { loading = false }

        let current = TPPCycle.current()
        if !force, let cached = Self.readCache(current) { apply(cached); return }
        if await download(current) { return }

        // Fall back to the previous cycle (e.g. if the new cycle isn't posted yet).
        let previous = TPPCycle.previous()
        if let cached = Self.readCache(previous) { apply(cached); return }
        if await download(previous) { return }

        if airports.isEmpty, status == nil {
            status = "Couldn't download the FAA d-TPP metadata."
        }
    }

    private func download(_ cycle: String) async -> Bool {
        do {
            try NetGate.check(.tpp)
            status = "Downloading FAA chart index (cycle \(cycle))…"
            var req = URLRequest(url: TPPCycle.metafileURL(cycle))
            req.timeoutInterval = 180
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                status = "Cycle \(cycle) not available (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0))."
                return false
            }
            status = "Indexing airports…"
            let index = try await Task.detached(priority: .userInitiated) {
                try TPPParser.parse(data)
            }.value
            guard !index.airports.isEmpty else {
                status = "Chart index for cycle \(cycle) was empty."
                return false
            }
            Self.writeCache(index)
            apply(index)
            return true
        } catch let err {
            status = err.localizedDescription
            return false
        }
    }

    private func apply(_ index: TPPIndex) {
        airports = index.airports
        cycle = index.cycle
        validity = "\(index.from.trimmingCharacters(in: .whitespaces)) – \(index.to.trimmingCharacters(in: .whitespaces))"
        status = nil
    }

    func search(_ raw: String) -> [TPPAirport] {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !q.isEmpty else { return [] }
        var exact: [TPPAirport] = [], prefix: [TPPAirport] = [], other: [TPPAirport] = []
        for a in airports {
            if a.ident == q || a.icao == q {
                exact.append(a)
            } else if a.ident.hasPrefix(q) || (!a.icao.isEmpty && a.icao.hasPrefix(q)) {
                prefix.append(a)
            } else if a.name.contains(q) || a.city.contains(q) {
                other.append(a)
            }
        }
        return Array((exact + prefix + other).prefix(100))
    }

    func cacheInfo() -> (files: Int, bytes: Int) {
        let fm = FileManager.default
        let dir = Self.cacheURL("x").deletingLastPathComponent()
        var count = 0, bytes = 0
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("tpp-") {
            count += 1
            bytes += ((try? fm.attributesOfItem(atPath: dir.appendingPathComponent(f).path))?[.size] as? Int) ?? 0
        }
        return (count, bytes)
    }

    func clearCache() {
        let fm = FileManager.default
        let dir = Self.cacheURL("x").deletingLastPathComponent()
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("tpp-") {
            try? fm.removeItem(at: dir.appendingPathComponent(f))
        }
        airports = []
        cycle = nil
        validity = nil
    }

    // Cache helpers
    private static func cacheURL(_ cycle: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tpp-\(cycle).json")
    }

    private static func readCache(_ cycle: String) -> TPPIndex? {
        guard let data = try? Data(contentsOf: cacheURL(cycle)) else { return nil }
        return try? JSONDecoder().decode(TPPIndex.self, from: data)
    }

    private static func writeCache(_ index: TPPIndex) {
        if let data = try? JSONEncoder().encode(index) {
            try? data.write(to: cacheURL(index.cycle), options: .atomic)
        }
    }
}
