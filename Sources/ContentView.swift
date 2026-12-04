import SwiftUI

struct ContentView: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @State private var errorMessage: String?
    @State private var search = ""
    /// One airport, navaid or fix typed on its own (no route): METARs within 50 NM of it.
    @State private var singleEntry: NASRIndexEntry?
    @State private var reload = 0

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
                    Text("Enter one airport, navaid or fix for nearby METARs, or two or more to plan a route (e.g. 5B2 BED).")
                }

                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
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

                // METARs only for what's being planned: the route, or the single airport/navaid/fix.
                RouteMetarsSection(route: app.route,
                                   single: app.route.count >= 2 ? nil : (app.route.first ?? singleEntry),
                                   reloadToken: reload)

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
            }
            .navigationTitle("Route")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { AboutButton() }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { reload += 1 } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .refreshable { reload += 1 }
            // A route built or edited anywhere replaces a single-station lookup.
            .onChange(of: app.route.map(\.id)) { ids in
                if !ids.isEmpty { singleEntry = nil }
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
            errorMessage = "Enter identifiers like KGFL, 5B2 or BED."
            return
        }
        // Airports, navaids, fixes and user waypoints all work in a route; only airports report METARs.
        let entries = AeroStore.shared.resolveRoute(tokens)
        if let first = entries.first(where: \.isAirport) { app.setFocus(first) }
        if tokens.count == 1 {
            app.route = []
            singleEntry = entries.first ?? nasr.resolve(tokens[0])
            errorMessage = singleEntry == nil ? "Couldn't find \(tokens[0])." : nil
        } else {
            singleEntry = nil
            if entries.count == tokens.count {
                app.route = entries
                errorMessage = nil
            } else {
                let found = Set(entries.flatMap { [$0.id, $0.icao, "K" + $0.id] })
                let missing = tokens.filter { !found.contains($0) }
                errorMessage = "Couldn't find \(missing.joined(separator: ", ")); route not changed."
            }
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
