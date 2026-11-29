import SwiftUI

struct ContentView: View {
    @AppStorage("stations") private var stationsRaw = "KGFL,K5B2,KALB"
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @State private var metars: [Metar] = []
    @State private var errorMessage: String?
    @State private var loading = false
    @State private var search = ""
    @State private var lastUpdated: Date?

    private var stations: [String] {
        stationsRaw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    private func entry(for station: String) -> NASRIndexEntry? { nasr.resolve(station) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("Stations or route, e.g. 5B2 BED", text: $search)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .onSubmit(submit)
                        Button("Go", action: submit)
                            .disabled(search.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } footer: {
                    Text("Enter one station, or two or more to plan a route.")
                }

                if app.route.count >= 2 {
                    Section("Route") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.route.map(\.id).joined(separator: " → ")).font(.headline.monospaced())
                            Text(RouteMath.summary(app.route)).font(.subheadline).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button { app.showRouteOnMap() } label: { Label("Show on map", systemImage: "map") }
                            Spacer()
                            Button("Clear", role: .destructive) { app.route = [] }
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }

                Section {
                    ForEach(stations, id: \.self) { id in
                        stationRow(id)
                    }
                    .onDelete { offsets in
                        var s = stations
                        s.remove(atOffsets: offsets)
                        stationsRaw = s.joined(separator: ",")
                    }
                } footer: {
                    if let lastUpdated {
                        Text("Updated \(lastUpdated.formatted(date: .omitted, time: .shortened)) · Pull to refresh · Swipe to delete · Tap for airport info")
                    }
                }
            }
            .navigationTitle("METARs")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { Task { await load() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading)
                }
            }
            .refreshable { await load() }
            .task { await load() }
        }
    }

    @ViewBuilder private func stationRow(_ id: String) -> some View {
        let m = metars.first(where: { $0.icaoId == id })
        let content = Group {
            if let m {
                MetarRow(metar: m)
            } else {
                VStack(alignment: .leading) {
                    Text(id).font(.headline.monospaced())
                    Text(loading ? "Loading…" : "No recent METAR")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if let e = entry(for: id) {
            NavigationLink {
                AirportInfoView(entry: e, nasr: nasr, tpp: tpp)
            } label: { content }
        } else {
            content
        }
    }

    private func submit() {
        let tokens = search.uppercased()
            .split(whereSeparator: { $0 == " " || $0 == "," || $0 == "-" || $0 == ">" })
            .map(String.init)
            .filter { (2...5).contains($0.count) && $0.allSatisfy { $0.isLetter || $0.isNumber } }
        search = ""
        guard !tokens.isEmpty else {
            errorMessage = "Enter station IDs like KGFL, 5B2 or BED."
            return
        }
        let entries = tokens.compactMap { nasr.resolve($0) }
        let ids = tokens.map { t in nasr.resolve(t).map(NASRStore.metarID) ?? NASRStore.guessMetarID(t) }

        var list = stations
        for id in ids where !list.contains(id) { list.insert(id, at: 0) }
        // Searched stations go to the top, in the order typed.
        list = ids + list.filter { !ids.contains($0) }
        stationsRaw = list.joined(separator: ",")

        if let first = entries.first { app.setFocus(first) }
        app.route = entries.count >= 2 && entries.count == tokens.count ? entries : []
        errorMessage = nil
        Task { await load() }
    }

    private func load() async {
        guard !stations.isEmpty else { metars = []; return }
        loading = true
        defer { loading = false }
        do {
            metars = try await MetarService.fetch(stations)
            errorMessage = nil
            lastUpdated = Date()
        } catch let err {
            errorMessage = err.localizedDescription
        }
    }
}

struct MetarRow: View {
    let metar: Metar

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(metar.icaoId).font(.headline.monospaced())
                if let cat = metar.flightCategory {
                    Text(cat)
                        .font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(color(for: cat))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }
                Spacer()
                if let d = metar.observed {
                    (Text(d, style: .relative) + Text(" ago"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let name = metar.name {
                Text(name).font(.caption).foregroundStyle(.secondary)
            }
            Text(metar.rawOb ?? "")
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
            HStack(spacing: 14) {
                Label(metar.windText, systemImage: "wind")
                if let v = metar.visibilityText { Label(v, systemImage: "eye") }
                if let a = metar.altimeterInHg { Label(String(format: "%.2f", a), systemImage: "gauge") }
                if let t = metar.temp?.number {
                    let dp = metar.dewp?.number.map { String(format: "/%.0f", $0) } ?? ""
                    Label(String(format: "%.0f", t) + dp + "°C", systemImage: "thermometer")
                }
            }
            .font(.caption)
            .labelStyle(.titleAndIcon)
        }
        .padding(.vertical, 4)
    }

    private func color(for cat: String) -> Color {
        switch cat {
        case "VFR": return .green
        case "MVFR": return .blue
        case "IFR": return .red
        case "LIFR": return .purple
        default: return .gray
        }
    }
}
