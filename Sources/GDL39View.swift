import SwiftUI

/// About → Garmin GDL 39
struct GDL39View: View {
    @ObservedObject private var gdl = GDL39Manager.shared
    @ObservedObject private var tracker = LocationTracker.shared

    var body: some View {
        List {
            Section {
                HStack {
                    Circle().fill(statusColor).frame(width: 10, height: 10)
                    Text(gdl.status.text).font(.subheadline)
                }
                if let info = gdl.accessoryInfo { Text(info).font(.caption).foregroundStyle(.secondary) }
                if gdl.status.isConnected {
                    Button("Disconnect", role: .destructive) { gdl.disconnect(reason: nil) }
                } else {
                    Button("Connect") { gdl.connect() }
                    Button("Pair a GDL 39…") { gdl.showPairing() }
                }
            } header: {
                Text("Connection")
            } footer: {
                Text("Pair the GDL 39 in iPhone Settings → Bluetooth first. Only one app can use it at a time — close Garmin Pilot or ForeFlight before connecting.")
            }

            Section("GPS") {
                Toggle("Use GDL 39 GPS for my position", isOn: $gdl.useGPS)
                row("Position source", tracker.source)
                if let lat = gdl.fix.lat, let lon = gdl.fix.lon {
                    row("Position", String(format: "%.4f, %.4f", lat, lon))
                    if let k = gdl.fix.speedKts { row("Ground speed", "\(Int(k.rounded())) kt") }
                    if let t = gdl.fix.trackTrue { row("Track", String(format: "%03.0f° true", t)) }
                    if let a = gdl.fix.altitudeM { row("GPS altitude", "\(Int((a * 3.28084).rounded())) ft") }
                } else {
                    row("Position", gdl.status.isConnected ? "Waiting for fix…" : "—")
                }
            }

            Section {
                row("Targets", "\(gdl.targets.count) (\(gdl.targets.filter(\.isTISB).count) TIS-B)")
                if let t = gdl.lastTraffic { row("Updated", t.formatted(date: .omitted, time: .standard)) }
                if let g = gdl.groundStations { row("FIS-B ground stations", "\(g)") }
                ForEach(gdl.targets.sorted { $0.distanceNM < $1.distanceNM }.prefix(15)) { t in
                    HStack {
                        Text(t.callsign.isEmpty ? String(format: "%06X", t.address) : t.callsign)
                            .font(.subheadline.monospaced())
                        if t.isTISB { Text("TIS-B").font(.caption2.bold()).foregroundStyle(.purple) }
                        Spacer()
                        Text(String(format: "%.1f nm · %+.0f ft · %03.0f°", t.distanceNM, t.relativeAlt, t.track))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Traffic (ADS-B / TIS-B)")
            } footer: {
                Text("Traffic appears on the Map tab while connected (☰ Show → ADS-B traffic).")
            }

            Section {
                ForEach(GDL39Manager.fisbFiles, id: \.type) { f in
                    NavigationLink {
                        FISBTextView(title: f.title, lines: gdl.fisbText[f.title] ?? [], updated: gdl.fisbUpdated[f.title])
                    } label: {
                        HStack {
                            Text(f.title)
                            Spacer()
                            Text(gdl.fisbText[f.title].map { "\($0.count)" } ?? "—").foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("FIS-B weather (experimental)")
            } footer: {
                Text("Garmin's weather file format is only partly documented, so this shows the readable text found in each product. Radar and graphical products aren't decoded yet.")
            }

            Section {
                Toggle("Log packets", isOn: $gdl.verboseLog)
                DisclosureGroup("Log (\(gdl.log.count))") {
                    ForEach(Array(gdl.log.suffix(150).enumerated().reversed()), id: \.offset) { _, line in
                        Text(line).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                    }
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("Uses the community-documented GDL 39 protocol (github.com/daedalus/gdl39). Not supported or endorsed by Garmin; for situational awareness only.")
            }
        }
        .navigationTitle("Garmin GDL 39")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var statusColor: Color {
        switch gdl.status {
        case .connected: return .green
        case .failed: return .red
        case .idle: return .gray
        default: return .orange
        }
    }

    private func row(_ l: String, _ v: String) -> some View {
        HStack { Text(l).foregroundStyle(.secondary); Spacer(); Text(v) }.font(.subheadline)
    }
}

struct FISBTextView: View {
    let title: String
    let lines: [String]
    let updated: Date?

    var body: some View {
        List {
            if lines.isEmpty {
                Text("Nothing received yet. FIS-B products arrive over a few minutes once the GDL 39 is receiving a ground station (usually in flight).")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                Text(l).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let updated {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Text(updated.formatted(date: .omitted, time: .shortened)).font(.caption)
                }
            }
        }
    }
}
