import Foundation
import WebKit

/// A chart file saved on the phone, with the date its data cycle ends.
struct OfflineRef {
    let file: URL
    let expires: Date
    var isExpired: Bool { Date() >= expires }
}

struct OfflinePackage: Codable, Identifiable {
    let entry: NASRIndexEntry
    let airport: NASRAirport?
    let tpp: TPPAirport?
    let cycle: String?
    let nasrEffective: String?
    let expires: Date
    let downloaded: Date
    let files: [String: String]      // d-TPP pdf name -> local file name
    let hasKneeboard: Bool

    var id: String { entry.id }
    var isExpired: Bool { Date() >= expires }
}

enum PDFFetcher {
    enum Failure: LocalizedError {
        case needsLogin, http(Int), notPDF
        var errorDescription: String? {
            switch self {
            case .needsLogin: return "AOPA didn't return a PDF. The kneeboard may require signing in to aopa.org."
            case .http(let c): return "The server returned HTTP \(c)."
            case .notPDF: return "The file wasn't a readable PDF."
            }
        }
    }

    static func fetch(_ url: URL, aopa: Bool) async throws -> Data {
        try NetGate.check(aopa ? .kneeboard : .chartPDF)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        if aopa {
            let cookies = await webCookies().filter { $0.domain.contains("aopa.org") }
            for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("application/pdf,*/*", forHTTPHeaderField: "Accept")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let isPDF = data.prefix(5) == Data("%PDF-".utf8)
        if status == 200 && isPDF { return data }
        if aopa && [200, 302, 401, 403].contains(status) { throw Failure.needsLogin }
        throw status == 200 ? Failure.notPDF : Failure.http(status)
    }

    @MainActor
    private static func webCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
    }
}

@MainActor
final class OfflineStore: ObservableObject {
    static let shared = OfflineStore()

    @Published private(set) var packages: [String: OfflinePackage] = [:]
    @Published var progress: [String: Double] = [:]
    @Published var messages: [String: String] = [:]

    private let root: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Offline", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var d = dir
        try? d.setResourceValues(values)
        return dir
    }()

    init() {
        let fm = FileManager.default
        for id in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let manifest = root.appendingPathComponent(id).appendingPathComponent("package.json")
            if let data = try? Data(contentsOf: manifest),
               let pkg = try? Self.decoder.decode(OfflinePackage.self, from: data) {
                packages[pkg.id] = pkg
            }
        }
    }

    var sorted: [OfflinePackage] { packages.values.sorted { $0.id < $1.id } }

    func file(_ id: String, _ name: String) -> URL {
        root.appendingPathComponent(id).appendingPathComponent(name)
    }

    func ref(_ id: String, pdf: String) -> OfflineRef? {
        guard let pkg = packages[id], let name = pkg.files[pdf] else { return nil }
        return OfflineRef(file: file(id, name), expires: pkg.expires)
    }

    func kneeboardRef(_ id: String) -> OfflineRef? {
        guard let pkg = packages[id], pkg.hasKneeboard else { return nil }
        return OfflineRef(file: file(id, "kneeboard.pdf"), expires: pkg.expires)
    }

    static func cycleExpiry(nasrEffective: String?) -> Date {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let tppEnd = TPPCycle.effectiveDate().addingTimeInterval(28 * 86_400)
        guard let eff = nasrEffective else { return tppEnd }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        guard let start = f.date(from: eff) else { return tppEnd }
        let nasrEnd = start.addingTimeInterval(28 * 86_400 + 9 * 3600 + 60)
        return min(nasrEnd, tppEnd)
    }

    func download(entry: NASRIndexEntry, airport: NASRAirport?, tpp: TPPAirport?,
                  cycle: String?, nasrEffective: String?) async {
        let id = entry.id
        guard progress[id] == nil else { return }
        progress[id] = 0
        messages[id] = nil
        defer { progress[id] = nil }

        let dir = root.appendingPathComponent(id, isDirectory: true)
        let tmp = root.appendingPathComponent(".\(id)-download", isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: tmp)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        var files: [String: String] = [:]
        let pdfs = Array(Set((tpp?.charts ?? []).map(\.pdf))).sorted()
        let total = Double(pdfs.count + 1)
        var failed = 0
        for (i, pdf) in pdfs.enumerated() {
            if let cycle {
                do {
                    let data = try await PDFFetcher.fetch(TPPCycle.chartURL(cycle: cycle, pdf: pdf), aopa: false)
                    try data.write(to: tmp.appendingPathComponent(pdf), options: .atomic)
                    files[pdf] = pdf
                } catch {
                    failed += 1
                }
            }
            progress[id] = Double(i + 1) / total
        }

        var hasKneeboard = false
        if let url = URL(string: "https://www.aopa.org/Kneeboard/Kneeboard/GeneratePdf?airportId=\(id.lowercased())"),
           let data = try? await PDFFetcher.fetch(url, aopa: true) {
            try? data.write(to: tmp.appendingPathComponent("kneeboard.pdf"), options: .atomic)
            hasKneeboard = true
        }
        progress[id] = 1

        if airport == nil && files.isEmpty {
            messages[id] = "Download failed. Check your internet connection."
            try? fm.removeItem(at: tmp)
            return
        }

        let pkg = OfflinePackage(entry: entry, airport: airport, tpp: tpp, cycle: cycle,
                                 nasrEffective: nasrEffective,
                                 expires: Self.cycleExpiry(nasrEffective: nasrEffective),
                                 downloaded: Date(), files: files, hasKneeboard: hasKneeboard)
        do {
            try Self.encoder.encode(pkg).write(to: tmp.appendingPathComponent("package.json"), options: .atomic)
            try? fm.removeItem(at: dir)
            try fm.moveItem(at: tmp, to: dir)
            packages[id] = pkg
            var note: [String] = []
            if failed > 0 { note.append("\(failed) chart(s) failed to download") }
            if !hasKneeboard { note.append("AOPA kneeboard not saved (sign in to AOPA first)") }
            messages[id] = note.isEmpty ? nil : note.joined(separator: "; ")
        } catch let err {
            messages[id] = "Couldn't save: \(err.localizedDescription)"
        }
    }

    /// Re-fetch airport data and charts for an existing package.
    func redownload(_ pkg: OfflinePackage) async {
        let nasr = NASRStore.shared
        let tpp = TPPStore.shared
        if nasr.index.isEmpty { await nasr.loadIndex() }
        if tpp.airports.isEmpty { await tpp.load() }
        let airport = try? await nasr.airport(pkg.entry.id, state: pkg.entry.state)
        let t = tpp.airports.first { $0.ident == pkg.entry.id && $0.state == pkg.entry.state }
            ?? tpp.airports.first { $0.ident == pkg.entry.id }
        await download(entry: pkg.entry, airport: airport ?? pkg.airport, tpp: t ?? pkg.tpp,
                       cycle: tpp.cycle ?? pkg.cycle, nasrEffective: nasr.effective ?? pkg.nasrEffective)
    }

    func removeAll() {
        for id in Array(packages.keys) { remove(id) }
    }

    func size(_ id: String) -> Int {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(id)
        return ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).reduce(0) {
            $0 + (((try? fm.attributesOfItem(atPath: dir.appendingPathComponent($1).path))?[.size] as? Int) ?? 0)
        }
    }

    func remove(_ id: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id))
        packages[id] = nil
        messages[id] = nil
    }

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}
