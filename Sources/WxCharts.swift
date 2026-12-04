import SwiftUI
import UIKit

// MARK: - Catalog

/// Aviation weather charts published by aviationweather.gov as plain images with stable "latest" names,
/// so every time step can be saved for offline viewing. (Turbulence, temperature and winds aloft are only
/// published as map layers drawn by the AWC web app, so they stay in the live "Interactive" section.)
struct WxChartProduct: Identifiable, Hashable {
    enum Kind: String { case gfaSurface, gfaClouds, iceSeverity, iceProbability, prog }

    let kind: Kind
    let title: String
    let subtitle: String
    let systemImage: String
    let hours: [Int]

    var id: String { kind.rawValue }
    var usesRegion: Bool { kind == .gfaSurface || kind == .gfaClouds }

    /// Path under https://aviationweather.gov/data/products/
    func path(_ hour: Int, region: String) -> String {
        switch kind {
        case .gfaSurface: return String(format: "gfa/F%02d_gfa_sfc_%@.png", hour, region)
        case .gfaClouds: return String(format: "gfa/F%02d_gfa_clouds_%@.png", hour, region)
        case .iceSeverity: return String(format: "icing/F%02d_fip_max_sev.gif", hour)
        case .iceProbability: return String(format: "icing/F%02d_fip_max_prob.gif", hour)
        case .prog: return hour == 0 ? "progs/F000_wpc_sfc.gif" : String(format: "progs/F%03d_wpc_prog.gif", hour)
        }
    }

    func label(_ hour: Int) -> String {
        if kind == .prog && hour == 0 { return "Analysis" }
        if hour == 0 { return "Now" }
        return hour % 24 == 0 && hour >= 48 ? "+\(hour / 24)d" : "+\(hour)h"
    }
}

enum WxChartCatalog {
    static let all: [WxChartProduct] = [
        .init(kind: .gfaSurface, title: "Ceiling & Visibility, Precip, Thunderstorms, Winds",
              subtitle: "GFA surface: flight category, weather, surface winds",
              systemImage: "cloud.fog", hours: [3, 6, 9, 12, 15, 18]),
        .init(kind: .gfaClouds, title: "Clouds", subtitle: "GFA clouds: coverage, bases and tops",
              systemImage: "cloud", hours: [3, 6, 9, 12, 15, 18]),
        .init(kind: .iceSeverity, title: "Icing Severity", subtitle: "FIP, maximum in the column",
              systemImage: "snowflake", hours: [0, 3, 6, 9, 12, 15, 18]),
        .init(kind: .iceProbability, title: "Icing Probability", subtitle: "FIP, maximum in the column",
              systemImage: "snowflake.circle", hours: [0, 3, 6, 9, 12, 15, 18]),
        .init(kind: .prog, title: "Prognostic Charts", subtitle: "WPC surface analysis and forecasts to 6 days",
              systemImage: "map", hours: [0, 6, 12, 18, 24, 30, 36, 48, 60, 72, 96, 120, 144])
    ]

    static let regions: [(code: String, name: String)] = [
        ("us", "CONUS"), ("ne", "Northeast"), ("e", "East"), ("se", "Southeast"),
        ("nc", "North Central"), ("c", "Central"), ("sc", "South Central"),
        ("nw", "Northwest"), ("w", "West"), ("sw", "Southwest")
    ]

    static func regionName(_ code: String) -> String { regions.first { $0.code == code }?.name ?? code }

    /// Every image path for one download, with the GFA products for `region`.
    static func allPaths(region: String) -> [String] {
        all.flatMap { p in p.hours.map { p.path($0, region: region) } }
    }
}

// MARK: - Store

struct HTTPStatusError: LocalizedError {
    let code: Int
    var errorDescription: String? {
        code == 429 || code >= 500 ? "aviationweather.gov is busy (HTTP \(code)). Try again in a while." : "HTTP \(code)"
    }
}

/// Live/Cached mode, the offline download, and the on-disk image cache.
@MainActor
final class WxChartStore: ObservableObject {
    static let shared = WxChartStore()
    private static let d = UserDefaults.standard
    static let base = URL(string: "https://aviationweather.gov/data/products/")!

    enum Mode: String, CaseIterable, Identifiable {
        case live, cached
        var id: String { rawValue }
        var title: String { self == .live ? "Live" : "Saved (offline)" }
    }

    @Published var mode = Mode(rawValue: d.string(forKey: "wxChartMode") ?? "") ?? .live {
        didSet { Self.d.set(mode.rawValue, forKey: "wxChartMode") }
    }
    @Published private(set) var downloading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var status: String?
    @Published private(set) var savedAt = d.object(forKey: "wxChartSavedAt") as? Date
    @Published private(set) var savedRegion = d.string(forKey: "wxChartSavedRegion")
    private var cancelled = false

    nonisolated static var directory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("wxcharts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func file(_ path: String) -> URL {
        directory.appendingPathComponent(path.replacingOccurrences(of: "/", with: "_"))
    }

    /// A saved image and when it was downloaded.
    func saved(_ path: String) -> (image: UIImage, date: Date)? {
        let f = Self.file(path)
        guard let data = try? Data(contentsOf: f), let img = UIImage(data: data) else { return nil }
        let date = (try? FileManager.default.attributesOfItem(atPath: f.path)[.modificationDate] as? Date) ?? Date.distantPast
        return (img, date)
    }

    /// Downloads one chart, saves it (so live viewing also refreshes the offline copy) and returns it.
    func fetchLive(_ path: String) async throws -> UIImage {
        try NetGate.requireOnline()
        let data = try await Self.download(path, timeout: NetGate.slowLink ? 90 : 30)
        guard let img = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
        return img
    }

    /// Download every chart and time step for offline use (about 10 MB).
    func downloadAll(region: String) async {
        guard !downloading else { return }
        guard NetGate.online else { status = "No internet connection."; return }
        guard !NetGate.constrained else {
            status = "Not on a satellite or constrained network (about 10 MB). Save the charts on Wi-Fi or cellular before you go."
            return
        }
        // Be a good citizen: aviationweather.gov rate-limits clients. Don't re-download the same set
        // within 15 minutes (the products update hourly at most).
        if let at = savedAt, savedRegion == region, Date().timeIntervalSince(at) < 15 * 60 {
            status = "Already saved \(WxChartCacheSection.age(at)) ago. Charts update at most hourly; try again later."
            return
        }
        downloading = true
        cancelled = false
        progress = 0
        status = nil
        defer { downloading = false }

        let paths = WxChartCatalog.allPaths(region: region)
        var ok = 0, failed = 0, bytes = 0, serverErrors = 0, throttled = false
        // One request at a time with a pause between, about 50 requests over ~40 s. If the server
        // pushes back (429/5xx), stop rather than keep hitting it.
        for (i, p) in paths.enumerated() {
            if cancelled { break }
            do {
                bytes += try await Self.download(p, timeout: 60).count
                ok += 1
                serverErrors = 0
            } catch let e as HTTPStatusError where e.code == 429 || e.code >= 500 {
                failed += 1
                serverErrors += 1
                if e.code == 429 || serverErrors >= 2 { throttled = true; break }
            } catch {
                failed += 1
            }
            progress = Double(i + 1) / Double(paths.count)
            try? await Task.sleep(nanoseconds: 600_000_000)
        }

        if ok > 0 {
            savedAt = Date()
            savedRegion = region
            Self.d.set(savedAt, forKey: "wxChartSavedAt")
            Self.d.set(region, forKey: "wxChartSavedRegion")
        }
        let mb = String(format: "%.1f MB", Double(bytes) / 1_048_576)
        if throttled {
            status = "aviationweather.gov is busy, so the download stopped to avoid overloading it. Saved \(ok) of \(paths.count) charts (\(mb)). Try again in a while."
        } else if cancelled {
            status = "Stopped: saved \(ok) of \(paths.count) charts (\(mb))."
        } else if failed == 0 {
            status = "Saved all \(ok) charts (\(mb))."
        } else {
            status = "Saved \(ok) charts (\(mb)); \(failed) couldn't be downloaded (they'll show as not saved)."
        }
    }

    func cancel() { cancelled = true }

    func clear() {
        try? FileManager.default.removeItem(at: Self.directory)
        savedAt = nil
        savedRegion = nil
        Self.d.removeObject(forKey: "wxChartSavedAt")
        Self.d.removeObject(forKey: "wxChartSavedRegion")
        status = "Saved charts deleted."
    }

    /// Fetch one image and write it to the cache. Returns its bytes.
    nonisolated static func download(_ path: String, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("METARs-iOS (personal, non-commercial)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw HTTPStatusError(code: http.statusCode) }
        guard (http.value(forHTTPHeaderField: "Content-Type") ?? "").hasPrefix("image/") else {
            throw URLError(.cannotDecodeContentData)
        }
        try data.write(to: file(path), options: .atomic)
        return data
    }
}

// MARK: - Charts tab section

/// Live / Saved toggle and the offline download, shown at the top of the Charts tab.
struct WxChartCacheSection: View {
    @ObservedObject private var store = WxChartStore.shared
    @ObservedObject private var net = NetworkModeStore.shared
    @AppStorage("gfaRegion") private var region = "ne"

    var body: some View {
        Section {
            Picker("Charts", selection: $store.mode) {
                ForEach(WxChartStore.Mode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)

            Picker("GFA region", selection: $region) {
                ForEach(WxChartCatalog.regions, id: \.code) { Text($0.name).tag($0.code) }
            }

            if let at = store.savedAt {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Saved \(at.formatted(date: .abbreviated, time: .shortened)) · \(WxChartCatalog.regionName(store.savedRegion ?? region))")
                        .font(.subheadline)
                    Text("\(Self.age(at)) old" + (Date().timeIntervalSince(at) > 6 * 3600 ? ". Forecasts are getting stale; save again before you fly." : ""))
                        .font(.caption)
                        .foregroundStyle(Date().timeIntervalSince(at) > 6 * 3600 ? .orange : .secondary)
                }
            } else {
                Text("Nothing saved yet").font(.subheadline).foregroundStyle(.secondary)
            }

            if store.downloading {
                VStack(alignment: .leading) {
                    ProgressView(value: store.progress) { Text("Saving charts…").font(.caption) }
                    Button("Stop", role: .destructive) { store.cancel() }.font(.caption)
                }
            } else {
                Button {
                    Task { await store.downloadAll(region: region) }
                } label: {
                    Label(store.savedAt == nil ? "Save all charts for offline (~10 MB, ~1 min)" : "Update saved charts (~10 MB, ~1 min)",
                          systemImage: "arrow.down.circle")
                }
                .disabled(!net.connected)
            }
            if let s = store.status { Text(s).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Weather charts: live or offline")
        } footer: {
            Text("Live downloads each chart when you open it. Saved shows the copies stored on this phone, with every time step, so they work with no connection. Without a connection the app shows saved copies automatically.")
        }
    }

    static func age(_ d: Date) -> String {
        let m = Int(Date().timeIntervalSince(d) / 60)
        if m < 60 { return "\(max(m, 0)) min" }
        if m < 48 * 60 { return "\(m / 60) h \(m % 60) min" }
        return "\(m / 1440) days"
    }
}

// MARK: - Viewer

struct WxChartViewer: View {
    let product: WxChartProduct
    @ObservedObject private var store = WxChartStore.shared
    @ObservedObject private var net = NetworkModeStore.shared
    @AppStorage("gfaRegion") private var region = "ne"
    @State private var hour: Int
    @State private var image: UIImage?
    @State private var source: String?
    @State private var problem: String?
    @State private var loading = false
    @State private var reload = 0
    @State private var force = false      // next load skips the 10-minute reuse (refresh button)

    init(product: WxChartProduct) {
        self.product = product
        _hour = State(initialValue: product.hours.first ?? 0)
    }

    var body: some View {
        VStack(spacing: 8) {
            if product.usesRegion {
                Picker("Region", selection: $region) {
                    ForEach(WxChartCatalog.regions, id: \.code) { Text($0.name).tag($0.code) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(product.hours, id: \.self) { h in
                        Button { hour = h } label: {
                            Text(product.label(h))
                                .font(.caption.bold().monospacedDigit())
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .foregroundStyle(h == hour ? Color.white : Color.primary)
                                .background(h == hour ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.thinMaterial),
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 2)
            }

            ZStack {
                if let image {
                    ZoomableImage(image: image)
                } else if let problem {
                    VStack(spacing: 8) {
                        Image(systemName: "icloud.slash").font(.largeTitle).foregroundStyle(.secondary)
                        Text(problem).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    }
                    .padding()
                }
                if loading { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))

            if let source {
                Text(source).font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal)
        .navigationTitle(product.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if store.mode == .live {
                    Button { force = true; reload += 1 } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(loading || !net.connected)
                }
                Picker("Mode", selection: $store.mode) {
                    ForEach(WxChartStore.Mode.allCases) { Text($0 == .live ? "Live" : "Saved").tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 130)
            }
        }
        .task(id: "\(hour)|\(region)|\(store.mode.rawValue)|\(net.connected)|\(reload)") { await load() }
    }

    private func showSaved(_ path: String, prefix: String) -> Bool {
        guard let s = store.saved(path) else { return false }
        image = s.image
        source = "\(prefix)Saved copy from \(s.date.formatted(date: .abbreviated, time: .shortened)) (\(WxChartCacheSection.age(s.date)) old)"
        problem = nil
        return true
    }

    private func load() async {
        let path = product.path(hour, region: region)
        problem = nil
        if store.mode == .cached || !net.connected || NetGate.constrained {
            let prefix = store.mode == .live ? (net.connected ? "Constrained network · " : "Offline · ") : ""
            if !showSaved(path, prefix: prefix) {
                image = nil
                source = nil
                problem = store.mode == .cached
                    ? "This chart isn't saved on the phone. Use \"Save all charts for offline\" on the Charts tab\(product.usesRegion ? " (saves the selected region)" : "")."
                    : "No connection, and this chart isn't saved on the phone."
            }
            return
        }
        // Reuse a copy fetched in the last 10 minutes (the charts update hourly at most); pull to refresh forces a download.
        let forced = force
        force = false
        if !forced, let s = store.saved(path), Date().timeIntervalSince(s.date) < 600 {
            image = s.image
            source = "Live from aviationweather.gov · fetched \(s.date.formatted(date: .omitted, time: .shortened)) · Tap ↻ to refresh"
            return
        }
        loading = true
        defer { loading = false }
        do {
            image = try await store.fetchLive(path)
            source = "Live from aviationweather.gov · \(Date().formatted(date: .omitted, time: .shortened)) · Pinch to zoom"
        } catch {
            if !showSaved(path, prefix: "Couldn't load live · ") {
                image = nil
                source = nil
                problem = "Couldn't load this chart: \(error.localizedDescription)"
            }
        }
    }
}

/// Pinch-to-zoom, pannable image.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 8
        scroll.bouncesZoom = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.frame = scroll.bounds
        iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(iv)
        context.coordinator.imageView = iv
        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(double)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            scroll.setZoomScale(1, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTapped(_ g: UITapGestureRecognizer) {
            guard let scroll = g.view as? UIScrollView else { return }
            scroll.setZoomScale(scroll.zoomScale > 1.01 ? 1 : 3, animated: true)
        }
    }
}
