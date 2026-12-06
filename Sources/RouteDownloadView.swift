import SwiftUI

/// Progress screen for "Download route" — one row per dataset with a live progress bar, plus an overall
/// bar. Start pulls everything the route needs for offline use; Cancel stops after the current item.
struct RouteDownloadView: View {
    @ObservedObject private var dl = RouteDownloader.shared
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var net = NetworkModeStore.shared

    private var route: [NASRIndexEntry] { app.route }

    var body: some View {
        List {
            Section {
                if dl.running {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: dl.overall)
                        Text("\(Int(dl.overall * 100))% · downloading…").font(.caption).foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) { dl.cancel() } label: { Label("Cancel", systemImage: "stop.circle") }
                } else {
                    Button { dl.start(route: route) } label: {
                        Label(dl.finishedAt == nil ? "Download everything for this route" : "Download again",
                              systemImage: "arrow.down.circle.fill").fontWeight(.semibold)
                    }
                    .disabled(route.count < 1 || !net.connected)
                    if !net.connected {
                        Label("No internet connection — connect to download.", systemImage: "wifi.slash")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if let f = dl.finishedAt {
                        Label("Finished \(f.formatted(date: .omitted, time: .shortened))", systemImage: "checkmark.circle.fill")
                            .font(.caption).foregroundStyle(.green)
                    }
                }
            } header: {
                Text(route.count >= 2 ? "\(route.first?.id ?? "?") → \(route.last?.id ?? "?")" : "Route")
            } footer: {
                Text("Downloads VFR/IFR charts and terrain/obstacles along a 50 NM corridor, all airport & navigation data, instrument procedures and AOPA kneeboards for the departure and destination, and a fresh pull of all route weather. Weather is cached and shown expired once past its validity window; static charts and data stay on their own cycles. Run this while you have service so everything is on the phone if you lose it.")
            }

            if !dl.steps.isEmpty {
                Section("Items") {
                    ForEach(dl.steps) { step in row(step) }
                }
            }
        }
        .navigationTitle("Download route")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func row(_ step: RouteDownloader.Step) -> some View {
        HStack(alignment: .top, spacing: 10) {
            icon(step.state)
            VStack(alignment: .leading, spacing: 3) {
                Text(step.title)
                if case .running = step.state, let p = step.progress {
                    ProgressView(value: p)
                }
                if !step.detail.isEmpty {
                    Text(step.detail).font(.caption).foregroundStyle(detailColor(step.state))
                }
            }
            Spacer()
        }
    }

    @ViewBuilder private func icon(_ s: RouteDownloader.State) -> some View {
        switch s {
        case .pending:  Image(systemName: "circle").foregroundStyle(.secondary)
        case .running:  ProgressView()
        case .done:     Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .skipped:  Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        case .failed:   Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private func detailColor(_ s: RouteDownloader.State) -> Color {
        if case .failed = s { return .orange }
        return .secondary
    }
}
