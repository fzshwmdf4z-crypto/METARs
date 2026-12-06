import SwiftUI
import UIKit

/// About → Garmin GDL 39
struct GDL39View: View {
    @ObservedObject private var gdl = GDL39Manager.shared
    @ObservedObject private var tracker = LocationTracker.shared
    @ObservedObject private var capture = ConnextCapture.shared
    @State private var sessions: [URL] = []
    @State private var shareItem: ShareItem?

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

            // The one "ultimate log": capture everything the GDL 39 sends, share it as a .zip.
            Section {
                if capture.active {
                    HStack {
                        Image(systemName: "record.circle.fill").foregroundStyle(.red)
                        Text("Recording").fontWeight(.semibold)
                        Spacer()
                        if let s = capture.startedAt {
                            Text(Self.elapsed(since: s)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    row("Captured", "\(ByteCountFormatter.string(fromByteCount: Int64(capture.rawBytes), countStyle: .file)) · \(capture.messageCount) records")
                    captureTiles
                    Button(role: .destructive) { gdl.stopCapture(); refreshSessions() } label: {
                        Label("Stop recording", systemImage: "stop.circle.fill")
                    }
                } else {
                    Button { gdl.startCapture() } label: {
                        Label("Start flight capture", systemImage: "record.circle").fontWeight(.semibold)
                    }
                    .disabled(!gdl.status.isConnected)
                }
            } header: {
                Text("Flight data capture")
            } footer: {
                Text("The one log that captures EVERYTHING the GDL 39 sends — raw FIS-B, TIS-B, ADS-R traffic, GPS, AHRS and pressure — byte-for-byte for offline decoding. Start before flying, fly within FIS-B/ground-station coverage, Stop, then share the .zip (Mail, AirDrop, Files). Replaces the old packet/log toggles. Community-documented GDL 39 protocol; not endorsed by Garmin.")
            }

            Section {
                Toggle("Read-only capture mode", isOn: $gdl.readOnlyCapture)
                if gdl.readOnlyCapture {
                    Label("Sends nothing to the device — listens and records only.", systemImage: "ear")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("GNX 375 / panel navigator (experimental)")
            } footer: {
                Text("Turn this ON before connecting to a Garmin Connext panel navigator (e.g. GNX 375). The app will open the connection, TRANSMIT NOTHING (no handshake, auth or requests), and auto-record every incoming byte to a capture — so the opening pairing/bonding exchange is captured for offline analysis. This is the safe first-contact mode for certified avionics: it never writes to the device. Pair the navigator in iOS Settings → Bluetooth first. Leave this OFF for the GDL 39.")
            }

            if !sessions.isEmpty {
                Section {
                    ForEach(sessions, id: \.self) { dir in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dir.lastPathComponent).font(.caption.monospaced()).lineLimit(1)
                                Text(ByteCountFormatter.string(fromByteCount: Int64(ConnextCapture.sizeOf(session: dir)), countStyle: .file))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                shareItem = ConnextCapture.zip(session: dir).map { ShareItem(url: $0) }
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .buttonStyle(.borderless)
                        }
                        .swipeActions {
                            Button(role: .destructive) { capture.delete(session: dir); refreshSessions() } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("Saved captures")
                } footer: {
                    Text("Swipe a capture to delete. Tap the share icon to send it as a .zip.")
                }
            }
        }
        .sheet(item: $shareItem) { ShareSheet(items: [$0.url]) }
        .onAppear { gdl.start(); refreshSessions() }
        .onChange(of: capture.active) { _ in refreshSessions() }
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

    /// Live "did we get it?" tiles while recording — green check once a source has been seen.
    private var captureTiles: some View {
        let groups: [(String, [UInt32])] = [
            ("GPS (GGA/RMC/GSA)", [0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005]),
            ("AHRS / attitude",   [0x2100, 0x2101, 0x2110]),
            ("Pressure / baro",   [0x2200, 0x2201]),
            ("Traffic (ADS-B/TIS-B)", [0x3000, 0x3001]),
            ("FIS-B weather",     [0x3010, 0x3011, 0x3012, 0x3013]),
        ]
        return VStack(spacing: 4) {
            ForEach(groups, id: \.0) { name, ids in
                let n = ids.reduce(0) { $0 + (capture.perCxp[$1] ?? 0) }
                HStack {
                    Image(systemName: n > 0 ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(n > 0 ? Color.green : Color.secondary)
                    Text(name).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(n)").monospacedDigit().foregroundStyle(n > 0 ? .primary : .secondary)
                }.font(.subheadline)
            }
        }
    }

    private func refreshSessions() { sessions = ConnextCapture.sessions() }

    private static func elapsed(since: Date) -> String {
        let s = max(0, Int(Date().timeIntervalSince(since)))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }
}

/// Identifiable wrapper so a built-on-demand zip URL can drive `.sheet(item:)`.
struct ShareItem: Identifiable { let id = UUID(); let url: URL }

/// System share sheet (Mail, AirDrop, Files, Messages…) for a file URL.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// Live, scrolling view of the decoded Connext data stream, with capture/export for later analysis.
struct ConnextStreamView: View {
    @ObservedObject var gdl: GDL39Manager
    @ObservedObject private var capture = ConnextCapture.shared

    var body: some View {
        List {
            Section {
                if capture.active {
                    HStack {
                        Image(systemName: "record.circle.fill").foregroundStyle(.red)
                        Text("Flight capture recording").font(.subheadline)
                        Spacer()
                        Text("\(capture.messageCount) records").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Flight capture is off. Start it on the GDL 39 screen to record everything to a shareable .zip.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    UIPasteboard.general.string = gdl.dataStream.joined(separator: "\n")
                } label: { Label("Copy stream", systemImage: "doc.on.doc") }
                    .disabled(gdl.dataStream.isEmpty)
            } footer: {
                Text("A live sample of decoded messages. The full byte-perfect capture (raw FIS-B/TIS-B/GPS/AHRS) is recorded by Flight data capture on the GDL 39 screen and shared as a .zip.")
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
