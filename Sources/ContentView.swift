import SwiftUI

struct ContentView: View {
    @AppStorage("stations") private var stationsRaw = "KGFL,K5B2,KALB"
    @State private var metars: [Metar] = []
    @State private var errorMessage: String?
    @State private var loading = false
    @State private var newStation = ""
    @State private var lastUpdated: Date?

    private var stations: [String] {
        stationsRaw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("Add station (e.g. KJFK)", text: $newStation)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .onSubmit(addStation)
                        Button("Add", action: addStation)
                            .disabled(newStation.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }

                Section {
                    ForEach(stations, id: \.self) { id in
                        if let m = metars.first(where: { $0.icaoId == id }) {
                            MetarRow(metar: m)
                        } else {
                            VStack(alignment: .leading) {
                                Text(id).font(.headline.monospaced())
                                Text(loading ? "Loading…" : "No recent METAR")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        var s = stations
                        s.remove(atOffsets: offsets)
                        stationsRaw = s.joined(separator: ",")
                    }
                } footer: {
                    if let lastUpdated {
                        Text("Updated \(lastUpdated.formatted(date: .omitted, time: .shortened)) · Pull to refresh · Swipe to delete")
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

    private func addStation() {
        let id = newStation.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        newStation = ""
        guard (3...4).contains(id.count), id.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            errorMessage = "Enter a 3–4 character station ID like KGFL."
            return
        }
        if !stations.contains(id) {
            stationsRaw = (stations + [id]).joined(separator: ",")
        }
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
