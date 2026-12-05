import SwiftUI

/// About → Garmin GDL 39
struct GDL39View: View {
    @ObservedObject private var gdl = GDL39Manager.shared
    @ObservedObject private var tracker = LocationTracker.shared
    @ObservedObject private var appLog = AppLog.shared

    var body: some View {
        List {
            Section {
                HStack(alignment: .top) {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Circle().fill(statusColor).frame(width: 10, height: 10).padding(.top, 5)
                    }
                    Text(gdl.status.text)
                        .font(.subheadline)
                        .foregroundStyle(isFailed ? .red : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let info = gdl.accessoryInfo, gdl.status.isConnected {
                    Text(info).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Text("GDL 39 seen by iPhone").foregroundStyle(.secondary)
                    Spacer()
                    if let d = gdl.detectedAccessory {
                        Label(d, systemImage: "checkmark.circle.fill").foregroundStyle(.green).labelStyle(.titleAndIcon)
                    } else {
                        Label("No", systemImage: "xmark.circle").foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)

                if gdl.status.isConnected {
                    Button("Disconnect", role: .destructive) { gdl.userDisconnect() }
                } else {
                    Button {
                        gdl.userConnect()
                    } label: {
                        HStack {
                            Text(isFailed ? "Retry" : "Connect")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy)
                }
                if let a = gdl.lastAttempt {
                    Text(a).font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Connect automatically", isOn: $gdl.autoConnect)
            } header: {
                Text("Connection")
            } footer: {
                Text("""
                1. Pair the GDL 39 once in iPhone Settings → Bluetooth.
                2. Make sure it shows "Connected" there. If it says "Not Connected", tap it.
                3. The app connects by itself whenever the GDL 39 is connected. Use Connect only to retry.

                The GDL 39 talks to one device at a time. Disconnect it from other phones, tablets and PCs, and close Garmin Pilot or ForeFlight.
                """)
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
                Toggle("Use GDL 39 AHRS for attitude & heading", isOn: $gdl.useAHRS)
                row("Status", gdl.connextStreaming ? "Streaming" : (gdl.connextAuthenticated ? "Authenticated" : "—"))
                if let a = gdl.attitude {
                    row("Roll", String(format: "%+.1f°", a.rollDeg))
                    row("Pitch", String(format: "%+.1f°", a.pitchDeg))
                    row("Heading", String(format: "%.1f° %@", a.headingDeg, a.magneticHeading ? "mag" : (a.trueTrack ? "true" : "")))
                    row("Turn rate", String(format: "%+.1f°/s", a.turnRateDegPerSec))
                    row("G (normal / lateral)", String(format: "%+.2f / %+.2f", a.normalAccel, a.lateralAccel))
                    row("Convergence", "\(a.stagePercent)%\(a.hardwareFail ? " · HW FAIL" : "")")
                }
                if let p = gdl.pressureAltFeet {
                    row("Pressure altitude", "\(Int(p)) ft")
                    if let t = gdl.lastPressure { row("Updated", t.formatted(date: .omitted, time: .standard)) }
                }
                if !gdl.connextMessageCounts.isEmpty {
                    row("Messages", gdl.connextMessageCounts.sorted { $0.key < $1.key }
                        .map { "\($0.key.lowercased()) \($0.value)" }.joined(separator: " · "))
                }
                NavigationLink {
                    ConnextStreamView(gdl: gdl)
                } label: { Label("Live data stream", systemImage: "waveform.path.ecg") }
            } header: {
                Text("Attitude & sensors (Connext)")
            } footer: {
                Text("With “Use GDL 39 AHRS” on, the attitude indicator and HSI use the GDL 39’s pitch, roll, heading, slip and pressure altitude instead of the phone’s sensors. Advisory only — not certified and not for use as a primary flight instrument.")
            }

            Section {
                Toggle("Show GDL 39 traffic on the map", isOn: $gdl.useTraffic)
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
                Text("When on, ADS-B/TIS-B targets from the GDL 39 are shown on the Map tab (☰ Show → ADS-B traffic) in place of internet traffic. Connext traffic decode is new and not yet confirmed against live targets.")
            }

            Section {
                Toggle("Use GDL 39 FIS-B weather", isOn: $gdl.useWeather)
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
                if let runs = gdl.fisbText["FIS-B (Connext)"] {
                    NavigationLink {
                        FISBTextView(title: "FIS-B (Connext)", lines: runs, updated: gdl.fisbUpdated["FIS-B (Connext)"])
                    } label: {
                        HStack { Text("FIS-B (Connext)"); Spacer(); Text("\(runs.count)").foregroundStyle(.secondary) }
                    }
                }
            } header: {
                Text("FIS-B weather (experimental)")
            } footer: {
                Text("Garmin's weather file format is only partly documented, so this shows the readable text found in each product. Radar and graphical products aren't decoded yet.")
            }

            Section {
                Toggle("Log packets", isOn: $gdl.verboseLog)
                Button {
                    UIPasteboard.general.string = gdl.log.joined(separator: "\n")
                } label: { Label("Copy log", systemImage: "doc.on.doc") }
                    .disabled(gdl.log.isEmpty)
                Toggle("Capture full log to file", isOn: Binding(get: { appLog.capturing },
                                                                  set: { appLog.setCapturing($0) }))
                if let url = appLog.fileURL {
                    ShareLink(item: url) { Label("Share log file", systemImage: "square.and.arrow.up") }
                        .simultaneousGesture(TapGesture().onEnded { appLog.flush() })
                }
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
        .onAppear { gdl.start() }
        .navigationTitle("Garmin GDL 39")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var busy: Bool {
        switch gdl.status {
        case .connecting, .handshake: return true
        default: return false
        }
    }

    private var isFailed: Bool {
        if case .failed = gdl.status { return true }
        return false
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

/// Live, scrolling view of the decoded Connext data stream, with capture/export for later analysis.
struct ConnextStreamView: View {
    @ObservedObject var gdl: GDL39Manager
    @ObservedObject private var appLog = AppLog.shared

    var body: some View {
        List {
            Section {
                Toggle("Capture to file", isOn: Binding(get: { appLog.capturing },
                                                        set: { appLog.setCapturing($0) }))
                if let url = appLog.fileURL {
                    ShareLink(item: url) { Label("Share / email data log", systemImage: "square.and.arrow.up") }
                        .simultaneousGesture(TapGesture().onEnded { appLog.flush() })
                }
                Button {
                    UIPasteboard.general.string = gdl.dataStream.joined(separator: "\n")
                } label: { Label("Copy stream", systemImage: "doc.on.doc") }
                    .disabled(gdl.dataStream.isEmpty)
            } footer: {
                Text("Every decoded message is written to the capture file while capture is on. Share it to Mail or Files to analyze later. The on-screen stream is sampled a few times per second; the file has every frame.")
            }
            Section("Decoded stream (\(gdl.dataStream.count))") {
                if gdl.dataStream.isEmpty {
                    Text(gdl.connextStreaming ? "Waiting for data…" : "Connect over Connext to see live attitude, pressure and GPS here.")
                        .foregroundStyle(.secondary).font(.caption)
                }
                ForEach(Array(gdl.dataStream.enumerated().reversed()), id: \.offset) { _, line in
                    Text(line).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Connext data")
        .navigationBarTitleDisplayMode(.inline)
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
