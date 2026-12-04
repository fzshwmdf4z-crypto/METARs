import SwiftUI

struct AboutView: View {
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @ObservedObject private var offline = OfflineStore.shared
    @ObservedObject private var gdl = GDL39Manager.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @ObservedObject private var datis = DATISStore.shared
    @ObservedObject private var pilot = PilotStore.shared
    @ObservedObject private var netMode = NetworkModeStore.shared
    @ObservedObject private var chartDL = ChartDownloadStore.shared
    @State private var refreshTick = 0
    @State private var confirmClearAll = false

    private let info = Bundle.main.infoDictionary ?? [:]
    private var buildNumber: String { info["CFBundleVersion"] as? String ?? "?" }
    private var version: String { info["CFBundleShortVersionString"] as? String ?? "?" }
    private var commit: String { info["BuildCommit"] as? String ?? "?" }
    private var buildDate: String {
        guard let raw = info["BuildTimestamp"] as? String,
              let d = ISO8601DateFormatter().date(from: raw) else { return info["BuildTimestamp"] as? String ?? "?" }
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        let z = DateFormatter()
        z.dateFormat = "HH:mm'Z'"
        z.timeZone = TimeZone(identifier: "UTC")
        return "\(f.string(from: d)) (\(z.string(from: d)))"
    }

    var body: some View {
        NavigationStack {
            List {
                Section("App") {
                    row("Build", "build-\(buildNumber)")
                    row("Built", buildDate)
                    row("Version", version)
                    row("Commit", commit)
                    Link("Releases on GitHub", destination: URL(string: "https://github.com/fzshwmdf4z-crypto/METARs/releases")!)
                }

                Section {
                    NavigationLink {
                        AircraftListView()
                    } label: {
                        HStack {
                            Label("My aircraft", systemImage: "airplane")
                            Spacer()
                            Text("\(aircraft.profile.name)\(aircraft.aircraft.count > 1 ? " +\(aircraft.aircraft.count - 1)" : "")")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    NavigationLink {
                        PilotEditor()
                    } label: {
                        HStack {
                            Label("My pilot", systemImage: "person.crop.circle")
                            Spacer()
                            Text(pilot.pilot.fullName.isEmpty ? "Not set" : pilot.pilot.fullName)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                } footer: {
                    Text("Aircraft performance drives Route time, fuel and altitude planning; aircraft and pilot details fill the flight plan summary.")
                }

                RouteMetarSettingsSection()

                Section {
                    NavigationLink {
                        ConstrainedNetworkView()
                    } label: {
                        HStack {
                            Label("Constrained network", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            Text(netMode.active ? "On" : (netMode.mode == .off ? "Off" : "Auto"))
                                .foregroundStyle(netMode.active ? .orange : .secondary)
                        }
                    }
                    NavigationLink {
                        RouteColorsView()
                    } label: {
                        Label("Route line colors", systemImage: "paintpalette")
                    }
                    NavigationLink {
                        ChartDownloadsView()
                    } label: {
                        HStack {
                            Label("Chart downloads (VFR / IFR)", systemImage: "map")
                            Spacer()
                            if let e = chartDL.expirySummary {
                                Text(e.text).font(.caption).foregroundStyle(e.warn ? .orange : .secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Satellite and other ultra-constrained links: which sources stay live, and saving data on Wi-Fi beforehand.")
                }

                NOTAMKeysSection()

                LiveTrafficSettingsSection()

                Section {
                    NavigationLink {
                        GDL39View()
                    } label: {
                        HStack {
                            Label("Garmin GDL 39", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            Text(gdl.status.isConnected ? "Connected" : "Off")
                                .font(.caption.bold())
                                .foregroundStyle(gdl.status.isConnected ? .green : .secondary)
                        }
                    }
                } header: {
                    Text("ADS-B receiver")
                } footer: {
                    Text("Experimental: GPS, ADS-B/TIS-B traffic and FIS-B text from a GDL 39 over Bluetooth.")
                }

                ExternalGPSSection()

                LogCaptureSection()

                nasrSection
                datisSection
                AeroDataSection()
                TerrainObstacleSettingsSections()
                tppSection
                offlineSection

                Section {
                    Button("Clear all cached data", role: .destructive) { confirmClearAll = true }
                } footer: {
                    Text("Removes the airport database, chart index and all offline airports. They download again when needed.")
                }
            }
            .id(refreshTick)
            .navigationTitle("About")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { AppState.shared.showAbout = false } } }
            
            .confirmationDialog("Delete all cached and offline data?", isPresented: $confirmClearAll, titleVisibility: .visible) {
                Button("Delete everything", role: .destructive) {
                    nasr.clearCache()
                    tpp.clearCache()
                    offline.removeAll()
                    refreshTick += 1
                }
            }
        }
    }

    // MARK: Sections

    private var nasrSection: some View {
        let cache = nasr.cacheInfo()
        return Section {
            if let eff = nasr.effective {
                row("Effective", eff)
                if let exp = nasr.expires { statusRow("Expires", exp) }
                row("Airports", nasr.index.count.formatted())
            } else {
                row("Status", nasr.loading ? "Loading…" : "Not downloaded")
            }
            row("Cached on phone", "\(cache.files) files · \(bytes(cache.bytes))")
            if !cache.states.isEmpty { row("States with details", cache.states.joined(separator: " ")) }
            if let st = nasr.status { Text(st).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button(nasr.loading ? "Pulling…" : "Re-pull") {
                    Task { await nasr.loadIndex(force: true); refreshTick += 1 }
                }
                .disabled(nasr.loading)
                Spacer()
                Button("Delete cache", role: .destructive) { nasr.clearCache(); refreshTick += 1 }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Airport data (FAA NASR)")
        } footer: {
            Text("Frequencies, runways, services and remarks. A new 28-day cycle is published automatically; Re-pull fetches the latest.")
        }
    }

    private var datisSection: some View {
        Section {
            if let eff = datis.effective {
                row("List cycle", eff)
                row("Airports with D-ATIS", "\(datis.airports.filter { $0.count == 4 }.count)")
                if let f = datis.fetched {
                    statusRow("Next check", f.addingTimeInterval(DATISStore.refreshInterval))
                }
            } else {
                row("Status", "Not downloaded")
            }
            if let st = datis.status { Text(st).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("Re-pull") { Task { await datis.refreshIfNeeded(force: true); refreshTick += 1 } }
                Spacer()
                Button("Delete cache", role: .destructive) { datis.clear(); refreshTick += 1 }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("D-ATIS airport list")
        } footer: {
            Text("Which airports publish Digital ATIS, from FAA NASR. Checked weekly or when a new cycle is published; the ATIS text itself loads live from atis.info.")
        }
    }

    private var tppSection: some View {
        let cache = tpp.cacheInfo()
        return Section {
            if let cycle = tpp.cycle {
                row("Cycle", cycle)
                if let v = tpp.validity { row("Valid", v) }
                statusRow("Expires", TPPCycle.effectiveDate().addingTimeInterval(28 * 86_400))
                row("Airports with charts", tpp.airports.count.formatted())
            } else {
                row("Status", tpp.loading ? "Loading…" : "Not downloaded")
            }
            row("Cached on phone", "\(cache.files) files · \(bytes(cache.bytes))")
            if let st = tpp.status { Text(st).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button(tpp.loading ? "Pulling…" : "Re-pull") {
                    Task { await tpp.load(force: true); refreshTick += 1 }
                }
                .disabled(tpp.loading)
                Spacer()
                Button("Delete cache", role: .destructive) { tpp.clearCache(); refreshTick += 1 }
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Chart index (FAA d-TPP)")
        } footer: {
            Text("Airport diagrams and procedures. The index is per 28-day cycle; charts themselves load live unless an airport is saved offline.")
        }
    }

    private var offlineSection: some View {
        Section {
            if offline.packages.isEmpty {
                Text("No airports saved. Use \"Download for offline use\" on an airport page.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(offline.sorted) { pkg in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(pkg.id).font(.headline.monospaced())
                        Text(pkg.entry.name.capitalized).font(.subheadline).lineLimit(1)
                        Spacer()
                        Text(pkg.isExpired ? "EXPIRED" : "CURRENT")
                            .font(.caption2.bold())
                            .foregroundStyle(pkg.isExpired ? .red : .green)
                    }
                    Text("\(pkg.files.count) charts\(pkg.hasKneeboard ? " + kneeboard" : "") · \(bytes(offline.size(pkg.id))) · cycle \(pkg.cycle ?? "–")")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Downloaded \(dateText(pkg.downloaded)) · \(pkg.isExpired ? "expired" : "expires") \(dateText(pkg.expires))")
                        .font(.caption).foregroundStyle(pkg.isExpired ? .red : .secondary)
                    if let p = offline.progress[pkg.id] {
                        ProgressView(value: p)
                    } else {
                        HStack {
                            Button("Re-pull") { Task { await offline.redownload(pkg) } }
                            Spacer()
                            Button("Delete", role: .destructive) { offline.remove(pkg.id) }
                        }
                        .buttonStyle(.borderless)
                    }
                    if let msg = offline.messages[pkg.id] {
                        Text(msg).font(.caption).foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Offline airports")
        }
    }

    // MARK: Helpers

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func statusRow(_ label: String, _ date: Date) -> some View {
        let expired = Date() >= date
        return HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text("\(dateText(date))\(expired ? " · EXPIRED" : "")")
                .foregroundStyle(expired ? .red : .primary)
        }
        .font(.subheadline)
    }

    private func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d) + "Z"
    }

    private func bytes(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
}


/// About → Route METARs: how far off the route (or around a single station) METARs are shown.
struct RouteMetarSettingsSection: View {
    @AppStorage("metarCorridorNM") private var corridorNM = 25.0

    var body: some View {
        Section {
            Picker("Distance off route", selection: $corridorNM) {
                ForEach(RouteMetarsSection.corridorChoices, id: \.self) { Text("\(Int($0)) NM").tag($0) }
            }
        } header: {
            Text("Route METARs")
        } footer: {
            Text("The Route tab shows METARs within this distance each side of the route (between departure and destination), or around a single airport, navaid or fix.")
        }
    }
}
