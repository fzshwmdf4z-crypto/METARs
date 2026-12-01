import SwiftUI
import PDFKit
import WebKit

struct AirportsView: View {
    @ObservedObject private var store = TPPStore.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var offline = OfflineStore.shared
    @ObservedObject private var app = AppState.shared
    private var query: String { app.airportsQuery }

    var body: some View {
        NavigationStack {
            List {
                if query.trimmingCharacters(in: .whitespaces).isEmpty && !offline.packages.isEmpty {
                    Section("Downloaded for offline") {
                        ForEach(offline.sorted) { pkg in
                            NavigationLink {
                                AirportInfoView(entry: pkg.entry, nasr: nasr, tpp: store)
                            } label: {
                                HStack {
                                    NASRRow(entry: pkg.entry)
                                    Spacer()
                                    Text(pkg.isExpired ? "EXPIRED" : "\(pkg.files.count) charts")
                                        .font(.caption2.bold())
                                        .foregroundStyle(pkg.isExpired ? .red : .green)
                                }
                            }
                        }
                    }
                }
                if nasr.index.isEmpty {
                    Section {
                        if nasr.loading {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text(nasr.status ?? "Loading…").foregroundStyle(.secondary)
                            }
                        } else {
                            Text(nasr.status ?? "No airport data yet.")
                            Button("Retry") { Task { await nasr.loadIndex(force: true) } }
                        }
                    }
                } else if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    Section {
                        Text("Search by identifier (BED, 5B2, KBED), airport name, or city.")
                            .foregroundStyle(.secondary)
                    } footer: {
                        footer
                    }
                } else {
                    let results = nasr.search(query)
                    if results.isEmpty {
                        Text("No airports match \"\(query)\".").foregroundStyle(.secondary)
                    }
                    ForEach(results) { entry in
                        NavigationLink {
                            AirportInfoView(entry: entry, nasr: nasr, tpp: store)
                        } label: {
                            NASRRow(entry: entry)
                        }
                    }
                }
            }
            .searchable(text: $app.airportsQuery, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "BED, 5B2, Saratoga…")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.characters)
            .navigationTitle("Airports")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { AboutButton() }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task {
                            await nasr.loadIndex(force: true)
                            await store.load(force: true)
                        }
                    } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(nasr.loading || store.loading)
                }
            }
            .task {
                if nasr.index.isEmpty && !nasr.loading { await nasr.loadIndex() }
                if store.airports.isEmpty && !store.loading { await store.load() }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let eff = nasr.effective {
                Text("Airport data: FAA NASR effective \(eff) · \(nasr.index.count.formatted()) airports")
            }
            if let cycle = store.cycle {
                Text("Charts: FAA d-TPP cycle \(cycle)\(store.validity.map { " · \($0)" } ?? "")")
            } else if store.loading {
                Text(store.status ?? "Loading chart index…")
            }
        }
    }
}

struct NASRRow: View {
    let entry: NASRIndexEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(entry.id).font(.headline.monospaced())
                if !entry.icao.isEmpty && entry.icao != entry.id {
                    Text(entry.icao).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                }
                if entry.tower.hasPrefix("ATCT") {
                    Text("TWR").font(.caption2.bold()).foregroundStyle(.blue)
                }
                if entry.use == "PR" {
                    Text("PVT").font(.caption2.bold()).foregroundStyle(.orange)
                }
                if entry.site != "A" {
                    Text(NASRText.siteType(entry.site)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text(entry.name.capitalized).font(.subheadline)
            Text("\(entry.city.capitalized), \(entry.state)").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct AirportRow: View {
    let airport: TPPAirport

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(airport.ident).font(.headline.monospaced())
                if !airport.icao.isEmpty && airport.icao != airport.ident {
                    Text(airport.icao).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                }
                if airport.military {
                    Text("MIL").font(.caption2.bold()).foregroundStyle(.orange)
                }
            }
            Text(airport.name.capitalized).font(.subheadline)
            Text("\(airport.city.capitalized), \(airport.state)")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct AirportDetailView: View {
    let airport: TPPAirport
    let cycle: String
    @ObservedObject private var offline = OfflineStore.shared

    private static let order = ["IAP", "DP", "ODP", "STAR", "MIN", "HOT", "LAH", "DAU"]
    private static let titles = [
        "IAP": "Approaches", "DP": "Departures", "ODP": "Obstacle Departures",
        "STAR": "Arrivals", "MIN": "Takeoff & Alternate Minimums", "HOT": "Hot Spots",
        "LAH": "Land and Hold Short", "DAU": "Diverse Vector Areas"
    ]

    private var diagrams: [TPPChart] { airport.charts.filter { $0.code == "APD" } }

    private var groups: [(code: String, charts: [TPPChart])] {
        let grouped = Dictionary(grouping: airport.charts.filter { $0.code != "APD" }, by: { $0.code })
        return grouped.keys
            .sorted { (Self.order.firstIndex(of: $0) ?? 99, $0) < (Self.order.firstIndex(of: $1) ?? 99, $1) }
            .map { (code: $0, charts: grouped[$0] ?? []) }
    }

    var body: some View {
        List {
            Section("Airport") {
                LabeledContent("Name", value: airport.name.capitalized)
                LabeledContent("Identifier", value: airport.ident)
                if !airport.icao.isEmpty { LabeledContent("ICAO", value: airport.icao) }
                LabeledContent("City", value: "\(airport.city.capitalized), \(airport.state)")
                LabeledContent("Chart cycle", value: cycle)
            }

            Section("Airport Diagram") {
                if diagrams.isEmpty {
                    Text("No airport diagram is published for this airport.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(diagrams) { chartLink($0) }
                }
            }

            ForEach(groups, id: \.code) { group in
                Section(Self.titles[group.code] ?? group.code) {
                    ForEach(group.charts) { chartLink($0) }
                }
            }
        }
        .navigationTitle(airport.ident)
    }

    private func chartLink(_ chart: TPPChart) -> some View {
        NavigationLink {
            PDFChartView(title: "\(airport.ident) \(chart.name.capitalized)",
                         url: TPPCycle.chartURL(cycle: offline.packages[airport.ident]?.cycle ?? cycle, pdf: chart.pdf),
                         offline: offline.ref(airport.ident, pdf: chart.pdf))
        } label: {
            Label(chart.name.capitalized, systemImage: chart.code == "APD" ? "map" : "doc.richtext")
        }
    }
}

struct PDFChartView: View {
    let title: String
    let url: URL
    /// Send aopa.org sign-in cookies (from the in-app browser) with the request.
    var usesAOPALogin = false
    /// Copy saved on the phone for offline use, if any.
    var offline: OfflineRef? = nil

    @State private var document: PDFDocument?
    @State private var pdfData: Data?
    @State private var errorMessage: String?
    @State private var needsLogin = false
    @State private var showLogin = false
    @State private var banner: (text: String, expired: Bool)?
    @State private var viewports: [GeoViewport] = []
    @State private var showPosition = false
    @ObservedObject private var tracker = LocationTracker.shared

    @ObservedObject private var app = AppState.shared

    private var marker: (point: CGPoint, angle: CGFloat)? {
        guard showPosition, let loc = tracker.location?.coordinate else { return nil }
        for vp in viewports {
            let p = vp.point(for: loc)
            if vp.controlRect.insetBy(dx: -2, dy: -2).contains(p) {
                let north = vp.northAngle(at: loc)
                let heading = CGFloat((tracker.heading ?? 0) * .pi / 180)
                return (p, north - heading - .pi / 2)
            }
        }
        return nil
    }

    private var positionStatus: String? {
        guard showPosition else { return nil }
        if tracker.denied { return "Location access is off. Enable it in Settings → METARs → Location." }
        if viewports.isEmpty { return "The FAA doesn't georeference this chart (airport diagrams aren't), so your position can't be shown." }
        guard tracker.location != nil else { return "Waiting for GPS…" }
        return marker == nil ? "You are outside this chart's georeferenced area." : nil
    }

    var body: some View {
        Group {
            if let document {
                PDFKitView(document: document, marker: marker)
            } else if let errorMessage {
                VStack(spacing: 14) {
                    Text(errorMessage).multilineTextAlignment(.center)
                    if needsLogin {
                        Button("Sign in to AOPA") { showLogin = true }
                            .buttonStyle(.borderedProminent)
                    }
                    Button("Retry") { Task { await load() } }
                }
                .padding()
            } else {
                ProgressView("Downloading…")
            }
        }
        .safeAreaInset(edge: .top) {
            if let banner {
                Text(banner.text)
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(8)
                    .background(banner.expired ? Color.red : Color.green.opacity(0.85))
                    .foregroundStyle(.white)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let status = positionStatus {
                Text(status).font(.caption)
                    .frame(maxWidth: .infinity).padding(8)
                    .background(.ultraThinMaterial)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if document != nil {
                    Button {
                        showPosition.toggle()
                        if showPosition { tracker.start() } else { tracker.stop() }
                    } label: {
                        Image(systemName: showPosition ? "location.fill" : "location")
                    }
                }
                if let pdfData, !viewports.isEmpty {
                    Button { app.overlayOnMap(MapPlate(title: title, data: pdfData)) } label: {
                        Image(systemName: "square.2.layers.3d")
                    }
                }
                if pdfData != nil {
                    Button { printPDF() } label: { Image(systemName: "printer") }
                    if let file = sharedFileURL { ShareLink(item: file) }
                }
            }
        }
        .sheet(isPresented: $showLogin, onDismiss: { Task { await load() } }) {
            NavigationStack {
                WebChartView(title: "AOPA", url: url)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showLogin = false }
                        }
                    }
            }
        }
        .task { if document == nil { await load() } }
        .onDisappear { if showPosition { tracker.stop(); showPosition = false } }
    }

    private var sharedFileURL: URL? {
        guard let pdfData else { return nil }
        let safe = title.replacingOccurrences(of: "/", with: "-")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).pdf")
        try? pdfData.write(to: file, options: .atomic)
        return file
    }

    private func printPDF() {
        guard let pdfData else { return }
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = title
        let controller = UIPrintInteractionController.shared
        controller.printInfo = info
        controller.printingItem = pdfData
        controller.present(animated: true)
    }

    private func show(_ data: Data) -> Bool {
        guard let doc = PDFDocument(data: data) else { return false }
        pdfData = data
        document = doc
        viewports = doc.page(at: 0).map(GeoPDF.viewports(for:)) ?? []
        return true
    }

    private func expiryText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d)
    }

    private func load() async {
        errorMessage = nil
        needsLogin = false
        // 1. A current offline copy needs no internet.
        if let offline, !offline.isExpired, let data = try? Data(contentsOf: offline.file), show(data) {
            banner = ("Offline copy · valid until \(expiryText(offline.expires))", false)
            return
        }
        // 2. Live from the source.
        do {
            let data = try await PDFFetcher.fetch(url, aopa: usesAOPALogin)
            if show(data) {
                banner = offline?.isExpired == true
                    ? ("Showing live chart. Your saved copy expired — redownload the airport.", true) : nil
                return
            }
            errorMessage = "The file wasn't a readable PDF."
        } catch let err {
            // 3. No internet: fall back to an expired saved copy, clearly marked.
            if let offline, let data = try? Data(contentsOf: offline.file), show(data) {
                banner = ("EXPIRED \(expiryText(offline.expires)) — may be out of date. Connect to the internet and redownload, or view live.", true)
                return
            }
            if case PDFFetcher.Failure.needsLogin = err { needsLogin = true }
            errorMessage = err.localizedDescription
        }
    }
}

struct PDFKitView: UIViewRepresentable {
    let document: PDFDocument
    var marker: (point: CGPoint, angle: CGFloat)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
        guard let page = document.page(at: 0) else { return }
        if let old = context.coordinator.annotation {
            page.removeAnnotation(old)
            context.coordinator.annotation = nil
        }
        if let m = marker {
            let plane = PlaneAnnotation(center: m.point, size: 22, angle: m.angle)
            page.addAnnotation(plane)
            context.coordinator.annotation = plane
        }
    }

    final class Coordinator { var annotation: PDFAnnotation? }
}
