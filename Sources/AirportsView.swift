import SwiftUI
import PDFKit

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
    @State private var document: PDFDocument?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let document {
                PDFKitView(document: document)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Text(errorMessage).multilineTextAlignment(.center)
                    Button("Retry") { Task { await load() } }
                }
                .padding()
            } else {
                ProgressView("Downloading chart…")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                ShareLink(item: url)
            }
        }
        .task { if document == nil { await load() } }
    }

    private func load() async {
        errorMessage = nil
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                errorMessage = "The FAA server returned HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)."
                return
            }
            guard let doc = PDFDocument(data: data) else {
                errorMessage = "The downloaded file wasn't a readable PDF."
                return
            }
            document = doc
        } catch let err {
            errorMessage = err.localizedDescription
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
