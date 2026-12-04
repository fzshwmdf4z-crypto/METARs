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

}

struct ChartsView: View {
    var body: some View {
        NavigationStack {
            List {
                WxChartCacheSection()

                Section("Charts (live or saved)") {
                    ForEach(WxChartCatalog.all) { p in
                        NavigationLink {
                            WxChartViewer(product: p)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label(p.title, systemImage: p.systemImage)
                                Text(p.subtitle + " · " + p.hours.map(p.label).joined(separator: " "))
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }

                Section {
                    link(AWC.progChart)
                    ForEach(AWC.gfaLayers) { link($0) }
                } header: {
                    Text("Interactive (live only)")
                } footer: {
                    Text("The interactive aviationweather.gov pages, including turbulence, temperature and winds aloft, draw their maps in the browser from live data, so they can't be saved for offline use.")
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
