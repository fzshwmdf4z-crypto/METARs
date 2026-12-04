import SwiftUI

struct ContentView: View {
    @AppStorage("stations") private var stationsRaw = "KGFL,K5B2,KALB"
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @ObservedObject private var datis = DATISStore.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var net = NetworkModeStore.shared
    @State private var datisStation: StationID?
    /// METARs were wanted while offline; pull them when a connection comes back.
    @State private var metarsWaiting = false
    @State private var metars: [Metar] = []
    @State private var errorMessage: String?
    @State private var loading = false
    @State private var search = ""
    @State private var lastUpdated: Date?
    @State private var singleAirport: NASRIndexEntry?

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
                    Text("Enter one station, or two or more to plan a route (e.g. 5B2 BED).")
                }

                if app.route.count >= 2 {
                    RoutePlanSection()
                } else {
                    Section {
                        NavigationLink {
                            RouteEditorView()
                        } label: {
                            Label(app.route.isEmpty ? "Build a route (airports, navaids, fixes)" : "Continue route: \(app.route.map(\.id).joined(separator: " "))",
                                  systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                        }
                    }
                }

                if !favorites.routes.isEmpty {
                    Section("Favorite routes") {
                        ForEach(favorites.routes) { f in
                            Button { openFavorite(f) } label: {
                                HStack {
                                    Image(systemName: "star.fill").foregroundStyle(.yellow)
                                    VStack(alignment: .leading) {
                                        Text(f.name).foregroundStyle(.primary)
                                        Text(f.ids.joined(separator: " → ")).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .onDelete { favorites.routes.remove(atOffsets: $0) }
                    }
                }

                RouteMetarsSection(route: app.route, single: app.route.count >= 2 ? nil : (app.route.first.flatMap { $0.isAirport ? $0 : nil } ?? singleAirport))

                if metarsWaiting {
                    Section {
                        Label(net.connected ? "Connection is back." : "No internet connection. Your route works offline; METARs will be pulled when a connection is available.",
                              systemImage: net.connected ? "wifi" : "wifi.slash")
                            .font(.subheadline)
                        Button { Task { await load() } } label: {
                            Label("Pull METARs", systemImage: "arrow.clockwise")
                        }
                        .disabled(!net.connected || loading)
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
            .navigationTitle("Route")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { AboutButton() }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { Task { await load() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading)
                }
            }
            .refreshable { await load() }
            .task { await load() }
            .onChange(of: net.connected) { online in
                if online && metarsWaiting { Task { await load() } }
            }
            // Same route everywhere: edits on the map or in the editor bring their airports' METARs here too.
            .onChange(of: app.route.map(\.id)) { _ in
                let ids = app.route.filter(\.isAirport).map(NASRStore.metarID)
                guard !ids.isEmpty, ids.contains(where: { !stations.contains($0) }) else { return }
                stationsRaw = (ids + stations.filter { !ids.contains($0) }).joined(separator: ",")
                Task { await load() }
            }
            .sheet(item: $datisStation) { s in
                NavigationStack {
                    DATISView(station: s.id)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Done") { datisStation = nil } }
                        }
                }
                .presentationDetents([.medium, .large])
            }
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
                    Text(loading ? (net.ultraConstrained ? "Loading over satellite…" : "Loading…")
                         : metarsWaiting ? "Waiting for a connection" : "No recent METAR")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        HStack(alignment: .top) {
            if let e = entry(for: id) {
                NavigationLink {
                    AirportInfoView(entry: e, nasr: nasr, tpp: tpp)
                } label: { content }
            } else {
                content
            }
            if datis.has(id) {
                Button { datisStation = StationID(id: id) } label: {
                    Text("D-ATIS")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.borderless)
                .padding(.top, 2)
            }
        }
    }

    private func openFavorite(_ f: FavoriteRoute) {
        search = f.ids.joined(separator: " ")
        submit()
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
        // Airports, navaids, fixes and user waypoints all work in a route; only airports get METARs.
        let entries = AeroStore.shared.resolveRoute(tokens)
        let ids = tokens.compactMap { t -> String? in
            if let e = entries.first(where: { $0.id == t || $0.icao == t || "K\($0.id)" == t }) {
                return e.isAirport ? NASRStore.metarID(e) : nil
            }
            return nasr.resolve(t).map(NASRStore.metarID) ?? NASRStore.guessMetarID(t)
        }

        var list = stations
        for id in ids where !list.contains(id) { list.insert(id, at: 0) }
        // Searched stations go to the top, in the order typed.
        list = ids + list.filter { !ids.contains($0) }
        stationsRaw = list.joined(separator: ",")

        if let first = entries.first(where: \.isAirport) { app.setFocus(first) }
        app.route = entries.count >= 2 && entries.count == tokens.count ? entries : []
        singleAirport = tokens.count == 1 ? (entries.first(where: \.isAirport) ?? nasr.resolve(tokens[0])) : nil
        errorMessage = nil
        Task { await load() }
    }

    /// Pulls METARs for the saved stations. Never blocks the route: callers run it in a Task, and with
    /// no connection it returns at once and leaves a "Pull METARs" button (auto-retried on reconnect).
    /// On a satellite link it still tries, in the background, with a longer timeout.
    private func load() async {
        guard !stations.isEmpty else { metars = []; return }
        guard net.connected else {
            metarsWaiting = true
            errorMessage = nil
            return
        }
        loading = true
        defer { loading = false }
        do {
            metars = try await MetarService.fetch(stations)
            errorMessage = nil
            metarsWaiting = false
            lastUpdated = Date()
        } catch is NetGate.Offline {
            metarsWaiting = true
        } catch let err as URLError where [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                                           .cannotConnectToHost, .dataNotAllowed, .internationalRoamingOff].contains(err.code) {
            metarsWaiting = true      // connection is unusable right now; offer the retry button
            errorMessage = nil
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
