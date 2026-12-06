import SwiftUI

/// Traffic tab: a live list of ADS-B / TIS-B targets from the GDL 39 (Connext over iAP). Tap a row to
/// see the full decode for that aircraft — including the fields that only arrive in the detailed record
/// (Mode-3/A squawk, N/S & E/W velocity, vertical speed, geometric altitude).
struct TrafficView: View {
    @ObservedObject private var gdl = GDL39Manager.shared

    private var sorted: [GDL39.Target] {
        gdl.targets.sorted {
            if $0.distanceNM != $1.distanceNM { return $0.distanceNM < $1.distanceNM }
            return $0.address < $1.address
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if gdl.targets.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "airplane.circle")
                            .font(.system(size: 52)).foregroundStyle(.secondary)
                        Text("No traffic").font(.title3.weight(.semibold))
                        Text(statusLine)
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(sorted) { t in
                                NavigationLink { TrafficDetailView(target: t) } label: { TrafficRow(target: t) }
                            }
                        } header: {
                            Text("\(gdl.targets.count) target\(gdl.targets.count == 1 ? "" : "s")"
                                 + (detailCount > 0 ? " · \(detailCount) with squawk/velocity" : ""))
                        } footer: {
                            Text(statusLine)
                        }
                    }
                }
            }
            .navigationTitle("Traffic")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if let u = gdl.lastTraffic {
                        Text(u.formatted(date: .omitted, time: .standard))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var detailCount: Int { gdl.targets.filter(\.hasDetail).count }

    private var statusLine: String {
        if gdl.status.isConnected {
            return "GDL 39 connected. Squawk, velocity vector, vertical speed and geometric altitude come from the detailed Connext record (iAP); ground speed and track also decode from the standard report."
        }
        return "Connect a GDL 39 to receive ADS-B / TIS-B traffic. (Status: \(gdl.status.text))"
    }
}

/// One row: identity on the left, the at-a-glance kinematics on the right.
private struct TrafficRow: View {
    let target: GDL39.Target
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: TrafficFormat.icon(target.emitterCategory))
                .foregroundStyle(.blue)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(target.callsign.isEmpty ? TrafficFormat.hex(target.address) : target.callsign)
                        .font(.body.monospaced().weight(.semibold))
                    if target.isTISB {
                        Text("TIS-B").font(.caption2.bold()).foregroundStyle(.purple)
                    }
                    if !target.squawk.isEmpty {
                        Text(target.squawk).font(.caption2.monospaced())
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 3))
                    }
                }
                Text(TrafficFormat.hex(target.address) + (target.callsign.isEmpty ? "" : "  ·  \(TrafficFormat.emitter(target.emitterCategory))"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(target.distanceNM > 0 ? String(format: "%.1f nm", target.distanceNM) : "—")
                    .font(.subheadline.monospacedDigit())
                Text(TrafficFormat.altLine(target))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Full per-aircraft decode.
private struct TrafficDetailView: View {
    let target: GDL39.Target
    @ObservedObject private var gdl = GDL39Manager.shared

    // Follow live updates: re-read this address from the manager each render.
    private var t: GDL39.Target {
        gdl.targets.first { $0.address == target.address } ?? target
    }

    var body: some View {
        List {
            Section("Identity") {
                row("ICAO address", TrafficFormat.hex(t.address))
                row("Callsign / Flight ID", t.callsign.isEmpty ? "—" : t.callsign)
                row("Squawk (Mode 3/A)", t.squawk.isEmpty ? "— (needs detailed record)" : t.squawk)
                row("Category", TrafficFormat.emitter(t.emitterCategory))
                row("Source", t.isTISB ? "TIS-B" : "ADS-B")
            }
            Section("Position") {
                row("Latitude", String(format: "%.5f°", t.lat))
                row("Longitude", String(format: "%.5f°", t.lon))
                row("Distance", t.distanceNM > 0 ? String(format: "%.1f nm", t.distanceNM) : "—")
                row("Pressure altitude", String(format: "%.0f ft", t.pressureAlt))
                row("Geometric altitude", t.hasDetail && t.geoAlt != 0 ? String(format: "%.0f ft", t.geoAlt) : "— (iAP detail)")
                row("Relative altitude", t.relativeAlt != 0 ? String(format: "%+.0f ft", t.relativeAlt) : "—")
            }
            Section {
                row("Ground speed", t.groundSpeed > 0 ? String(format: "%.0f kt", t.groundSpeed) : "—")
                row("Track", String(format: "%03.0f°", t.track))
                row("Vertical speed", t.hasDetail ? String(format: "%+.0f fpm", t.verticalSpeed) : "— (iAP detail)")
            } header: {
                Text("Velocity")
            } footer: {
                Text(t.hasDetail
                     ? "Squawk, velocity vector, vertical speed and geometric altitude decoded from the detailed Connext record (cxpId 0x20000102) over iAP."
                     : "Ground speed and track come from the standard ADS-B report. Squawk, vertical speed and geometric altitude appear once a detailed record (0x20000102) is received for this aircraft.")
            }
        }
        .navigationTitle(t.callsign.isEmpty ? TrafficFormat.hex(t.address) : t.callsign)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.body.monospacedDigit())
        }
    }
}

enum TrafficFormat {
    static func hex(_ a: UInt32) -> String { String(format: "%06X", a) }

    static func altLine(_ t: GDL39.Target) -> String {
        var parts: [String] = []
        if t.relativeAlt != 0 { parts.append(String(format: "%+.0f ft", t.relativeAlt)) }
        else { parts.append(String(format: "%.0f ft", t.pressureAlt)) }
        if t.groundSpeed > 0 { parts.append(String(format: "%.0f kt", t.groundSpeed)) }
        parts.append(String(format: "%03.0f°", t.track))
        return parts.joined(separator: " · ")
    }

    /// ADS-B emitter category → readable label.
    static func emitter(_ c: UInt8) -> String {
        switch c {
        case 1: return "Light"
        case 2: return "Small"
        case 3: return "Large"
        case 4: return "High-vortex large"
        case 5: return "Heavy"
        case 6: return "High performance"
        case 7: return "Rotorcraft"
        case 9: return "Glider"
        case 10: return "Lighter-than-air"
        case 11: return "Parachutist"
        case 12: return "Ultralight"
        case 14: return "UAV"
        case 15: return "Space"
        case 17, 18, 19: return "Surface vehicle"
        case 20: return "Obstacle"
        default: return "Unknown"
        }
    }

    static func icon(_ c: UInt8) -> String {
        switch c {
        case 7: return "helicopter"
        case 14, 15: return "paperplane"
        case 17, 18, 19, 20: return "mappin.circle"
        default: return "airplane"
        }
    }
}
