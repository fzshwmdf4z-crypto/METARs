import SwiftUI
import MapKit
import UIKit

// MARK: - Catalog

/// aviationweather.gov GFA gridded products, drawn on our own map. Each is a georeferenced, transparent
/// Web Mercator image (1570×1110) covering the "gfaak" extent, fetched per product, level and valid time.
/// See awc_research/README.md for how this was worked out.
struct GFAProduct: Identifiable, Hashable {
    let id: String          // our key
    let title: String
    let icon: String
    let type: String        // AWC `type`
    let levels: [String]    // AWC `level`s, first = default
    let legend: [(color: UIColor, label: String)]

    static func == (a: GFAProduct, b: GFAProduct) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    var hasAltitude: Bool { levels.count > 1 }

    static func levelName(_ l: String) -> String {
        switch l {
        case "sfc": return "Surface"
        case "max": return "Max"
        case "maxb": return "Max below FL180"
        case "maxa": return "Max above FL180"
        case "low": return "Low clouds"
        case "lowcldtop": return "Tops"
        case "cldbase": return "Bases"
        default:
            guard let n = Int(l) else { return l }
            return n >= 180 ? "FL\(n)" : "\((n * 100).formatted()) ft"
        }
    }
}

private func hex(_ v: Int) -> UIColor {
    UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}

enum GFACatalog {
    static let altitudes = ["010", "030", "060", "090", "120", "150", "180", "240", "300", "360"]

    static let all: [GFAProduct] = [
        .init(id: "fltcat", title: "Flight category", icon: "cloud.fog", type: "fltcat", levels: ["sfc"],
              legend: [(hex(0x6699ff), "MVFR"), (hex(0xff9999), "IFR"), (hex(0x663399), "LIFR")]),
        .init(id: "ceil", title: "Ceiling", icon: "arrow.up.to.line", type: "ceil", levels: ["sfc"],
              legend: [(hex(0x331a80), "<100"), (hex(0x663399), "200"), (hex(0x994dcc), "500"), (hex(0xff8080), "700"),
                       (hex(0xffb3b3), "1000"), (hex(0x6699ff), "2000"), (hex(0x99ccff), "3000 ft")]),
        .init(id: "vis", title: "Visibility", icon: "eye", type: "vis", levels: ["sfc"],
              legend: [(hex(0x331a80), "<¼"), (hex(0x663399), "½"), (hex(0x994dcc), "1"), (hex(0xff8080), "2"),
                       (hex(0xffb3b3), "3"), (hex(0x6699ff), "4"), (hex(0x99ccff), "5 SM")]),
        .init(id: "cov", title: "Cloud cover", icon: "cloud", type: "cldfrac", levels: ["low"], legend: []),
        .init(id: "tops", title: "Cloud tops", icon: "cloud.sun", type: "hght", levels: ["lowcldtop"], legend: []),
        .init(id: "base", title: "Cloud bases", icon: "cloud.fill", type: "hght", levels: ["cldbase"], legend: []),
        .init(id: "pcpn", title: "Precipitation", icon: "umbrella", type: "pcpn", levels: ["sfc"], legend: []),
        .init(id: "tstm", title: "Thunderstorms", icon: "cloud.bolt", type: "tstm", levels: ["sfc"], legend: []),
        .init(id: "temp", title: "Temperature", icon: "thermometer.medium", type: "temp", levels: altitudes, legend: []),
        .init(id: "wind", title: "Winds", icon: "wind", type: "wind", levels: altitudes, legend: []),
        .init(id: "turb", title: "Turbulence", icon: "water.waves", type: "gtg", levels: ["maxb", "maxa"] + altitudes,
              legend: [(hex(0xccff66), "light"), (hex(0xffcc00), "moderate"), (hex(0xff6600), "mod–sev"), (hex(0xcc0000), "severe")]),
        .init(id: "ice", title: "Icing severity", icon: "snowflake", type: "icsev", levels: ["max"] + altitudes, legend: [])
    ]

    static func product(_ id: String) -> GFAProduct? { all.first { $0.id == id } }

    /// Georeferencing of every gfaak image: [[south, west], [north, east]], Web Mercator.
    static let south = -0.196746, west = -215.69104, north = 76.97271, east = -39.508957
}

// MARK: - Store

@MainActor
final class GFAStore: ObservableObject {
    static let shared = GFAStore()
    private static let d = UserDefaults.standard
    static let maxHours = 18

    /// Selected product id; "" = off.
    @Published var productID = d.string(forKey: "gfaProduct2") ?? "" { didSet { save(); schedule() } }
    @Published var level = d.string(forKey: "gfaLevel") ?? "" { didSet { save(); schedule() } }
    /// Hours ahead of the current hour (0 = now).
    @Published var hourOffset = d.integer(forKey: "gfaHour") { didSet { save(); schedule() } }
    @Published var opacity = d.object(forKey: "gfaOpacity") as? Double ?? 0.65 { didSet { save(); version += 1 } }

    @Published private(set) var image: UIImage?
    @Published private(set) var status: String?
    @Published private(set) var loading = false
    /// Bumped whenever the overlay should be redrawn.
    @Published private(set) var version = 0

    private var pending: Task<Void, Never>?
    private var lastRequest = Date.distantPast

    var product: GFAProduct? { GFACatalog.product(productID) }
    var effectiveLevel: String {
        guard let p = product else { return "" }
        return p.levels.contains(level) ? level : p.levels[0]
    }

    /// Valid time for the selected offset (top of the hour, UTC).
    var validTime: Date {
        let now = Date()
        let hour = floor(now.timeIntervalSince1970 / 3600) * 3600
        return Date(timeIntervalSince1970: hour + Double(hourOffset) * 3600)
    }

    var validText: String {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "HHmm'Z'"
        let local = validTime.formatted(date: .omitted, time: .shortened)
        return "\(f.string(from: validTime)) (\(local) local)" + (hourOffset == 0 ? " · now" : " · +\(hourOffset) h")
    }

    private func save() {
        Self.d.set(productID, forKey: "gfaProduct2")
        Self.d.set(level, forKey: "gfaLevel")
        Self.d.set(hourOffset, forKey: "gfaHour")
        Self.d.set(opacity, forKey: "gfaOpacity")
    }

    func select(_ id: String) {
        productID = (productID == id) ? "" : id
    }

    /// Debounced: sliding through hours or switching products quickly makes one request, not dozens.
    func schedule() {
        pending?.cancel()
        guard product != nil else {
            image = nil
            status = nil
            version += 1
            return
        }
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            await self?.load()
        }
    }

    func reload() { schedule() }

    static var directory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("gfa", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func dateParam(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMddHHmm"
        return f.string(from: d)
    }

    private func load() async {
        guard let p = product else { return }
        let lvl = effectiveLevel
        let when = dateParam(validTime)
        let file = Self.directory.appendingPathComponent("\(p.type)_\(lvl)_\(when).gif")
        let cached: (UIImage, Date)? = {
            guard let data = try? Data(contentsOf: file), let img = UIImage(data: data) else { return nil }
            let date = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
            return (img, date)
        }()
        // Fresh enough (GFA updates hourly): use the saved copy without asking the server.
        if let c = cached, Date().timeIntervalSince(c.1) < 30 * 60 {
            show(c.0, "\(p.title) · \(GFAProduct.levelName(lvl)) · \(validText)")
            return
        }
        guard NetGate.online, !NetGate.constrained else {
            if let c = cached {
                show(c.0, "Offline · saved \(c.1.formatted(date: .omitted, time: .shortened)) · \(validText)")
            } else {
                image = nil; version += 1
                status = NetGate.online ? "Off on constrained networks (about 50 KB per image)." : "No connection, and this map isn't saved."
            }
            return
        }
        // Be polite to aviationweather.gov: at most one request every 1.5 s.
        let gap = 1.5 - Date().timeIntervalSince(lastRequest)
        if gap > 0 { try? await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000)) }
        guard !Task.isCancelled else { return }
        lastRequest = Date()
        loading = true
        status = "Loading \(p.title.lowercased())…"
        defer { loading = false }
        var comps = URLComponents(string: "https://aviationweather.gov/api/site/model")!
        comps.queryItems = [URLQueryItem(name: "model", value: "gfaak"), URLQueryItem(name: "level", value: lvl),
                            URLQueryItem(name: "type", value: p.type), URLQueryItem(name: "date", value: when)]
        var req = URLRequest(url: comps.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: NetGate.slowLink ? 90 : 30)
        req.setValue("METARs-iOS (personal, non-commercial)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 204 || data.isEmpty {
                image = nil; version += 1
                status = "No \(p.title.lowercased()) forecast for \(validText)."
                return
            }
            guard code == 200, let img = UIImage(data: data) else {
                if let c = cached { show(c.0, "Couldn't refresh (HTTP \(code)); showing saved copy") }
                else { image = nil; version += 1; status = code == 429 || code >= 500 ? "aviationweather.gov is busy; try again shortly." : "Couldn't load (HTTP \(code))." }
                return
            }
            try? data.write(to: file, options: .atomic)
            show(img, "\(p.title) · \(GFAProduct.levelName(lvl)) · \(validText)")
            AppLog.shared.log("GFA", "\(p.type) \(lvl) \(when): \(data.count) B")
        } catch {
            if let c = cached { show(c.0, "Offline · saved copy") }
            else { image = nil; version += 1; status = "Couldn't load: \(error.localizedDescription)" }
        }
    }

    private func show(_ img: UIImage, _ text: String) {
        image = img
        status = text
        version += 1
    }
}

// MARK: - Map overlay

final class GFAOverlay: NSObject, MKOverlay {
    let image: UIImage
    let alpha: CGFloat
    /// The image's full footprint (its west edge is past 180°W, so it can start left of the world).
    let fullRect: MKMapRect
    let boundingMapRect: MKMapRect
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: 45, longitude: -100) }

    init(image: UIImage, alpha: CGFloat) {
        self.image = image
        self.alpha = alpha
        let w = MKMapSize.world.width
        func x(_ lon: Double) -> Double { (lon + 180) / 360 * w }
        let yN = MKMapPoint(CLLocationCoordinate2D(latitude: GFACatalog.north, longitude: 0)).y
        let yS = MKMapPoint(CLLocationCoordinate2D(latitude: GFACatalog.south, longitude: 0)).y
        fullRect = MKMapRect(x: x(GFACatalog.west), y: yN, width: x(GFACatalog.east) - x(GFACatalog.west), height: yS - yN)
        boundingMapRect = fullRect.intersection(MKMapRect.world)
    }
}

final class GFARenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let o = overlay as? GFAOverlay else { return }
        let r = rect(for: o.fullRect)
        context.interpolationQuality = .low
        UIGraphicsPushContext(context)
        o.image.draw(in: r, blendMode: .normal, alpha: o.alpha)
        UIGraphicsPopContext()
    }
}

// MARK: - ☰ panel section

struct GFAPanelContent: View {
    @ObservedObject private var gfa = GFAStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(GFACatalog.all) { p in
                Toggle(isOn: Binding(get: { gfa.productID == p.id }, set: { on in gfa.productID = on ? p.id : "" })) {
                    Label(p.title, systemImage: p.icon)
                }
                .font(.subheadline)
            }
            if let p = gfa.product {
                if p.hasAltitude {
                    Picker("Altitude", selection: Binding(get: { gfa.effectiveLevel }, set: { gfa.level = $0 })) {
                        ForEach(p.levels, id: \.self) { Text(GFAProduct.levelName($0)).tag($0) }
                    }
                    .font(.subheadline)
                }
                HStack(spacing: 8) {
                    Button { if gfa.hourOffset > 0 { gfa.hourOffset -= 1 } } label: { Image(systemName: "chevron.left") }
                        .disabled(gfa.hourOffset == 0)
                    VStack(spacing: 2) {
                        Slider(value: Binding(get: { Double(gfa.hourOffset) }, set: { gfa.hourOffset = Int($0.rounded()) }),
                               in: 0...Double(GFAStore.maxHours), step: 1)
                        Text(gfa.validText).font(.caption2.monospacedDigit())
                    }
                    Button { if gfa.hourOffset < GFAStore.maxHours { gfa.hourOffset += 1 } } label: { Image(systemName: "chevron.right") }
                        .disabled(gfa.hourOffset == GFAStore.maxHours)
                }
                .buttonStyle(.borderless)
                HStack {
                    Text("Opacity").font(.caption)
                    Slider(value: $gfa.opacity, in: 0.25...1)
                }
                if !p.legend.isEmpty {
                    FlowLegend(items: p.legend)
                }
                HStack {
                    if gfa.loading { ProgressView().controlSize(.mini) }
                    Text(gfa.status ?? "").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button { gfa.reload() } label: { Image(systemName: "arrow.clockwise") }
                        .font(.caption).buttonStyle(.borderless).disabled(gfa.loading)
                }
            }
            Text("Graphical Forecasts for Aviation from aviationweather.gov, one product at a time. Turn on SIGMETs and G-AIRMETs under Weather to see the hazard areas too.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .onAppear { if gfa.product != nil && gfa.image == nil { gfa.reload() } }
    }
}

private struct FlowLegend: View {
    let items: [(color: UIColor, label: String)]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 62), spacing: 4)], alignment: .leading, spacing: 3) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 2).fill(Color(uiColor: it.color)).frame(width: 12, height: 10)
                    Text(it.label).font(.caption2)
                }
            }
        }
    }
}
