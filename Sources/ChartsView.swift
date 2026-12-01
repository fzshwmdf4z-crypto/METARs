import SwiftUI
import WebKit

struct ChartLink: Identifiable, Hashable {
    let id: String
    let title: String
    let systemImage: String
    let url: URL
}

enum AWC {
    static func gfa(_ anchor: String) -> URL {
        URL(string: "https://aviationweather.gov/gfa/#\(anchor)")!
    }

    static let progChart = ChartLink(id: "progchart", title: "Prog Charts",
                                     systemImage: "map", url: gfa("progchart"))

    static let gfaLayers: [ChartLink] = [
        .init(id: "cigvis", title: "Ceiling & Visibility", systemImage: "cloud.fog", url: gfa("cigvis")),
        .init(id: "clouds", title: "Clouds", systemImage: "cloud", url: gfa("clouds")),
        .init(id: "pcpn", title: "Precipitation", systemImage: "umbrella", url: gfa("pcpn")),
        .init(id: "thunder", title: "Thunderstorms", systemImage: "cloud.bolt", url: gfa("thunder")),
        .init(id: "temps", title: "Temperature", systemImage: "thermometer.medium", url: gfa("temps")),
        .init(id: "winds", title: "Winds", systemImage: "wind", url: gfa("winds")),
        .init(id: "turb", title: "Turbulence", systemImage: "water.waves", url: gfa("turb")),
        .init(id: "ice", title: "Icing", systemImage: "snowflake", url: gfa("ice"))
    ]

    /// Documented static GFA image pattern: data/products/gfa/FHH_gfa_[sfc|clouds]_[region].png
    static func staticGFA(product: String, region: String, hour: Int) -> URL {
        let hh = String(format: "%02d", hour)
        return URL(string: "https://aviationweather.gov/data/products/gfa/F\(hh)_gfa_\(product)_\(region).png")!
    }
}

struct ChartsView: View {
    var body: some View {
        NavigationStack {
            List {
                Section("Prognostic") {
                    link(AWC.progChart)
                }
                Section("GFA Forecast") {
                    ForEach(AWC.gfaLayers) { link($0) }
                }
                Section {
                    NavigationLink {
                        StaticGFAView()
                    } label: {
                        Label("Static GFA Images", systemImage: "photo")
                    }
                } footer: {
                    Text("Charts load live from aviationweather.gov. Pinch to zoom.")
                }
            }
            .navigationTitle("Charts")
            .toolbar { ToolbarItem(placement: .topBarLeading) { AboutButton() } }
        }
    }

    private func link(_ chart: ChartLink) -> some View {
        NavigationLink {
            WebChartView(title: chart.title, url: chart.url)
        } label: {
            Label(chart.title, systemImage: chart.systemImage)
        }
    }
}

struct WebChartView: View {
    let title: String
    let url: URL
    @State private var reloadToken = 0
    @State private var isLoading = true

    var body: some View {
        WebView(url: url, reloadToken: reloadToken, isLoading: $isLoading)
            .overlay { if isLoading { ProgressView() } }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button { reloadToken += 1 } label: { Image(systemName: "arrow.clockwise") }
                    Link(destination: url) { Image(systemName: "safari") }
                }
            }
    }
}

struct StaticGFAView: View {
    @AppStorage("gfaRegion") private var region = "ne"
    @AppStorage("gfaProduct") private var product = "clouds"
    @State private var hour = 3
    @State private var reloadToken = 0
    @State private var isLoading = true

    private static let regions: [(code: String, name: String)] = [
        ("us", "CONUS"), ("ne", "Northeast"), ("e", "East"), ("se", "Southeast"),
        ("nc", "North Central"), ("c", "Central"), ("sc", "South Central"),
        ("nw", "Northwest"), ("w", "West"), ("sw", "Southwest")
    ]

    private var url: URL { AWC.staticGFA(product: product, region: region, hour: hour) }

    var body: some View {
        VStack(spacing: 8) {
            Picker("Product", selection: $product) {
                Text("Clouds").tag("clouds")
                Text("Surface").tag("sfc")
            }
            .pickerStyle(.segmented)

            HStack {
                Picker("Region", selection: $region) {
                    ForEach(Self.regions, id: \.code) { Text($0.name).tag($0.code) }
                }
                Spacer()
            }

            Picker("Forecast hour", selection: $hour) {
                ForEach([3, 6, 9, 12, 15], id: \.self) { Text("+\($0)h").tag($0) }
            }
            .pickerStyle(.segmented)

            WebView(url: url, reloadToken: reloadToken, isLoading: $isLoading)
                .overlay { if isLoading { ProgressView() } }
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(.horizontal)
        .navigationTitle("Static GFA")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { reloadToken += 1 } label: { Image(systemName: "arrow.clockwise") }
            }
        }
    }
}

/// WKWebView wrapper: loads a URL, reloads when reloadToken changes, reports loading state.
struct WebView: UIViewRepresentable {
    let url: URL
    let reloadToken: Int
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.backgroundColor = .systemBackground
        context.coordinator.lastURL = url
        context.coordinator.lastToken = reloadToken
        load(web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastURL != url || context.coordinator.lastToken != reloadToken {
            context.coordinator.lastURL = url
            context.coordinator.lastToken = reloadToken
            load(web)
        }
    }

    private func load(_ web: WKWebView) {
        guard NetGate.allows(.webPages) else {
            web.loadHTMLString("<html><body style='font:-apple-system-body;padding:24px;color:gray'><h3>Off in Constrained network mode</h3><p>Web pages use too much data on a satellite or constrained link. Change this in About → Constrained network.</p></body></html>", baseURL: nil)
            return
        }
        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: WebView
        var lastURL: URL?
        var lastToken = 0

        init(_ parent: WebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { setLoading(true) }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { setLoading(false) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { setLoading(false) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { setLoading(false) }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }

        private func setLoading(_ value: Bool) {
            DispatchQueue.main.async { self.parent.isLoading = value }
        }
    }
}
