import Foundation
import ExternalAccessory
import CoreLocation
import SwiftUI

/// Bluetooth GPS receivers that stream NMEA over an iAP (External Accessory) session:
/// Bad Elf GPS (com.bad-elf.gps) and Dual XGPS170/170D (com.dualav.xgps170).
///
/// Only the GPS position is used. The XGPS170's ADS-B traffic and weather use a different binary
/// format and aren't decoded yet; non-NMEA bytes are simply skipped. Connects automatically when iOS
/// reports one of these devices, and stays out of the way while a GDL 39 is providing position.
@MainActor
final class ExternalGPSManager: NSObject, ObservableObject, StreamDelegate {
    static let shared = ExternalGPSManager()

    static let protocols: [(id: String, name: String)] = [
        ("com.bad-elf.gps", "Bad Elf"),
        ("com.dualav.xgps170", "Dual XGPS")
    ]

    @Published private(set) var deviceName: String?
    @Published private(set) var status = "No external GPS connected" {
        didSet { if status != oldValue { AppLog.shared.log("EXTGPS", status) } }
    }
    @Published private(set) var fix = GDL39.Fix()
    @Published private(set) var lastFix: Date?
    @AppStorage("extGPSEnabled") var enabled = true

    private var session: EASession?
    private var sourceName = "External GPS"
    private var lineBuffer: [UInt8] = []
    private var watchdog: Task<Void, Never>?

    override init() {
        super.init()
        EAAccessoryManager.shared().registerForLocalNotifications()
        NotificationCenter.default.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.start() }
        }
        NotificationCenter.default.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] n in
            let acc = n.userInfo?[EAAccessoryKey] as? EAAccessory
            Task { @MainActor in
                guard let self, let s = self.session,
                      acc == nil || acc?.connectionID == s.accessory?.connectionID else { return }
                self.close(status: "\(self.deviceName ?? "External GPS") disconnected")
            }
        }
    }

    private func supported(_ acc: EAAccessory) -> (proto: String, name: String)? {
        for p in Self.protocols where acc.protocolStrings.contains(p.id) { return (p.id, p.name) }
        return nil
    }

    /// Called at app launch and whenever an accessory connects.
    func start() {
        guard enabled, session == nil else { return }
        guard let acc = EAAccessoryManager.shared().connectedAccessories.first(where: { supported($0) != nil }),
              let match = supported(acc) else { return }
        guard let s = EASession(accessory: acc, forProtocol: match.proto) else {
            status = "iOS refused a session with \(acc.name). Close other apps using it and reopen AeroPulse."
            return
        }
        session = s
        sourceName = match.name
        deviceName = "\(acc.name) (\(acc.modelNumber), fw \(acc.firmwareRevision))"
        AppLog.shared.log("EXTGPS", "session on \(match.proto): \(acc.name) by \(acc.manufacturer), model \(acc.modelNumber), fw \(acc.firmwareRevision)")
        status = "Connected, waiting for a GPS fix"
        lineBuffer = []
        for st in [s.inputStream, s.outputStream].compactMap({ $0 }) as [Stream] {
            st.delegate = self
            st.schedule(in: .main, forMode: .default)
            st.open()
        }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                // Give the position back to the iPhone (or GDL 39) if this device goes quiet.
                if let t = self.lastFix, Date().timeIntervalSince(t) > 5, self.session != nil {
                    self.status = "Connected, no GPS fix"
                    if LocationTracker.shared.source == self.sourceName { LocationTracker.shared.setExternal(nil, track: nil) }
                }
            }
        }
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        if on { start() } else { close(status: "Off") }
    }

    private func close(status text: String) {
        watchdog?.cancel()
        watchdog = nil
        if let s = session {
            for st in [s.inputStream, s.outputStream].compactMap({ $0 }) as [Stream] {
                st.close()
                st.remove(from: .main, forMode: .default)
                st.delegate = nil
            }
        }
        session = nil
        deviceName = nil
        status = text
        if LocationTracker.shared.source == sourceName { LocationTracker.shared.setExternal(nil, track: nil) }
    }

    nonisolated func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .hasBytesAvailable:
            guard let input = aStream as? InputStream else { return }
            var buf = [UInt8](repeating: 0, count: 2048)
            var data: [UInt8] = []
            while input.hasBytesAvailable {
                let n = input.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data += buf[0..<n]
            }
            if !data.isEmpty { Task { @MainActor in self.ingest(data) } }
        case .errorOccurred, .endEncountered:
            Task { @MainActor in self.close(status: "Connection to \(self.deviceName ?? "external GPS") ended") }
        default:
            break
        }
    }

    /// Split the byte stream into NMEA sentences ($…\r\n); anything else (e.g. binary ADS-B) is dropped.
    private func ingest(_ bytes: [UInt8]) {
        for b in bytes {
            if b == UInt8(ascii: "$") { lineBuffer = [b]; continue }
            guard !lineBuffer.isEmpty else { continue }
            if b == 10 || b == 13 {
                if let s = String(bytes: lineBuffer, encoding: .ascii) { handleSentence(s) }
                lineBuffer = []
            } else if b >= 32 && b < 127 && lineBuffer.count < 120 {
                lineBuffer.append(b)
            } else {
                lineBuffer = []      // binary data or overlong line
            }
        }
    }

    private func handleSentence(_ s: String) {
        guard Self.checksumOK(s) else { return }
        GDL39.parseNMEA(s, into: &fix)
        guard let lat = fix.lat, let lon = fix.lon, (fix.quality ?? 1) > 0 else { return }
        lastFix = Date()
        status = "GPS fix"
        // The GDL 39 takes priority when it's providing position.
        if LocationTracker.shared.source == "GDL 39" { return }
        let loc = CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                             altitude: fix.altitudeM ?? 0, horizontalAccuracy: 10, verticalAccuracy: 15,
                             course: fix.trackTrue ?? -1, speed: (fix.speedKts ?? 0) * 0.514444, timestamp: Date())
        LocationTracker.shared.setExternal(loc, track: fix.trackTrue, source: sourceName)
    }

    /// NMEA checksum: XOR of the characters between '$' and '*'. Sentences without one are accepted.
    static func checksumOK(_ s: String) -> Bool {
        guard let star = s.lastIndex(of: "*") else { return true }
        let body = s[s.index(after: s.startIndex)..<star]
        let given = s[s.index(after: star)...].prefix(2)
        guard let want = UInt8(given, radix: 16) else { return false }
        return body.utf8.reduce(0, ^) == want
    }
}

/// About screen row.
struct ExternalGPSSection: View {
    @ObservedObject private var ext = ExternalGPSManager.shared
    @ObservedObject private var tracker = LocationTracker.shared

    var body: some View {
        Section {
            Toggle("Use Bad Elf / Dual XGPS GPS", isOn: Binding(get: { ext.enabled }, set: { ext.setEnabled($0) }))
            HStack {
                Text("Status").foregroundStyle(.secondary)
                Spacer()
                Text(ext.status).multilineTextAlignment(.trailing)
            }
            .font(.subheadline)
            if let d = ext.deviceName {
                Text(d).font(.caption).foregroundStyle(.secondary)
            }
            if let lat = ext.fix.lat, let lon = ext.fix.lon, ext.lastFix != nil {
                HStack {
                    Text("Position").foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.4f, %.4f", lat, lon))
                }
                .font(.subheadline)
            }
            HStack {
                Text("App is using").foregroundStyle(.secondary)
                Spacer()
                Text(tracker.source)
            }
            .font(.subheadline)
        } header: {
            Text("External GPS")
        } footer: {
            Text("Bad Elf and Dual XGPS170 receivers connect automatically once paired in iPhone Settings → Bluetooth. Only GPS position is used (not XGPS ADS-B traffic yet). The GDL 39 takes priority when it has a fix.")
        }
    }
}
