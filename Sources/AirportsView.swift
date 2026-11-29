import SwiftUI
import PDFKit
import WebKit

struct AirportsView: View {
    @StateObject private var store = TPPStore()
    @StateObject private var nasr = NASRStore()
    @State private var query = ""
    @State private var showNOTAMSettings = false

    var body: some View {
        NavigationStack {
            List {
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
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "BED, 5B2, Saratoga…")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.characters)
            .navigationTitle("Airports")
            .sheet(isPresented: $showNOTAMSettings) { NOTAMSettingsView() }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { showNOTAMSettings = true } label: { Image(systemName: "key") }
                }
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
                if nasr.index.isEmpty { await nasr.loadIndex() }
                if store.airports.isEmpty { await store.load() }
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
                         url: TPPCycle.chartURL(cycle: cycle, pdf: chart.pdf))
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

    @State private var document: PDFDocument?
    @State private var pdfData: Data?
    @State private var errorMessage: String?
    @State private var needsLogin = false
    @State private var showLogin = false

    var body: some View {
        Group {
            if let document {
                PDFKitView(document: document)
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
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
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

    private func load() async {
        errorMessage = nil
        needsLogin = false
        do {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            if usesAOPALogin {
                let cookies = await Self.webCookies().filter { $0.domain.contains("aopa.org") }
                for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) { req.setValue(v, forHTTPHeaderField: k) }
                req.setValue("application/pdf,*/*", forHTTPHeaderField: "Accept")
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let isPDF = data.prefix(5) == Data("%PDF-".utf8)
            guard status == 200, isPDF, let doc = PDFDocument(data: data) else {
                if usesAOPALogin && (status == 200 || status == 401 || status == 403 || status == 302) {
                    needsLogin = true
                    errorMessage = "AOPA didn't return a PDF. The kneeboard may require signing in to aopa.org."
                } else {
                    errorMessage = status == 200 ? "The file wasn't a readable PDF." : "The server returned HTTP \(status)."
                }
                return
            }
            pdfData = data
            document = doc
        } catch let err {
            errorMessage = err.localizedDescription
        }
    }

    @MainActor
    private static func webCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
    }
}

struct PDFKitView: UIViewRepresentable {
    let document: PDFDocument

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
    }
}
