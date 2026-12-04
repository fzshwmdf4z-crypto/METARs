import Foundation
import ExternalAccessory
import CoreLocation
import SwiftUI

/// Talks to a Garmin GDL 39 over Bluetooth (iAP External Accessory session), following
/// the community-documented protocol. Experimental and not supported by Garmin.
@MainActor
final class GDL39Manager: NSObject, ObservableObject, StreamDelegate {
    static let shared = GDL39Manager()

    enum Status: Equatable {
        case idle, connecting, handshake(String), connected, failed(String)
        var text: String {
            switch self {
            case .idle: return "Not connected"
            case .connecting: return "Connecting…"
            case .handshake(let s): return "Handshake: \(s)"
            case .connected: return "Connected"
            case .failed(let s): return s
            }
        }
        var isConnected: Bool { self == .connected }
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var accessoryInfo: String?
    @Published private(set) var fix = GDL39.Fix()
    @Published private(set) var lastFix: Date?
    @Published private(set) var targets: [GDL39.Target] = []
    @Published private(set) var lastTraffic: Date?
    @Published private(set) var groundStations: Int?
    @Published private(set) var fisbText: [String: [String]] = [:]
    @Published private(set) var fisbUpdated: [String: Date] = [:]
    @Published private(set) var log: [String] = []
    @Published var verboseLog = false
    @AppStorage("gdlUseGPS") var useGPS = true

    private var session: EASession?
    private var decoder = GDL39.Decoder()
    private var bigLength = false
    private var outBuffer: [UInt8] = []
    private var stage = 0          // handshake stages, then 10 = packet-size phase, 20 = running
    private var seen = Set<String>()
    private var remoteVersion: [UInt8] = []
    private var remoteID: [UInt8] = []
    private var p305: [UInt8] = []
    private var trafficBytes: [UInt8]?
    private var finalizeAcks = 0
    private var transfers: [UInt8: (type: UInt8, size: Int, data: [UInt8], seen: Set<[UInt8]>)] = [:]
    private var completed: [UInt8: Date] = [:]    // handle -> completion time (to drop late retransmits)
    private var pending: [UInt8: Date] = [:]      // file type -> last request time
    private var handshakeStarted = Date()
    private var lastWakeReply = Date.distantPast
    private var loopTask: Task<Void, Never>?

    static let fisbFiles: [(type: UInt8, path: String, title: String)] = [
        (7, "/RAM/METAR", "METARs"), (11, "/RAM/TAF", "TAFs"), (10, "/RAM/PIREP", "PIREPs"),
        (5, "/RAM/AIRMET", "AIRMETs"), (6, "/RAM/SIGMET", "SIGMETs"), (9, "/RAM/NOTAM", "NOTAMs/TFRs"),
        (4, "/RAM/W_T_ALOFT", "Winds aloft")
    ]
    private static let trafficType: UInt8 = 21
    private static let groundStationType: UInt8 = 20

    override init() {
        super.init()
        EAAccessoryManager.shared().registerForLocalNotifications()
        NotificationCenter.default.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] n in
            let acc = n.userInfo?[EAAccessoryKey] as? EAAccessory
            Task { @MainActor in
                guard let self, let s = self.session, acc == nil || acc?.connectionID == s.accessory?.connectionID else { return }
                self.disconnect(reason: "GDL 39 disconnected")
            }
        }
    }

    var gdlAccessory: EAAccessory? {
        EAAccessoryManager.shared().connectedAccessories.first { acc in
            acc.protocolStrings.contains { GDL39.protocols.contains($0) }
        }
    }

    func showPairing() {
        EAAccessoryManager.shared().showBluetoothAccessoryPicker(withNameFilter: nil) { [weak self] _ in
            Task { @MainActor in self?.addLog("Bluetooth picker closed") }
        }
    }

    // MARK: Connect / disconnect

    func connect() {
        disconnect(reason: nil)
        guard let acc = gdlAccessory else {
            status = .failed("No GDL 39 found. Pair it in iPhone Settings → Bluetooth (or tap Pair), make sure Garmin Pilot isn't connected to it, then try again.")
            return
        }
        guard let proto = acc.protocolStrings.first(where: { GDL39.protocols.contains($0) }),
              let s = EASession(accessory: acc, forProtocol: proto) else {
            status = .failed("iOS refused a session with the GDL 39. Close Garmin Pilot/ForeFlight and retry.")
            return
        }
        accessoryInfo = "\(acc.name) · fw \(acc.firmwareRevision) · s/n \(acc.serialNumber)"
        addLog("Session opened on \(proto) (\(acc.name), fw \(acc.firmwareRevision))")
        session = s
        resetProtocolState()
        for st in [s.inputStream, s.outputStream].compactMap({ $0 }) as [Stream] {
            st.delegate = self
            st.schedule(in: .main, forMode: .default)
            st.open()
        }
        status = .handshake("waiting for GDL 39")
        loopTask = Task { [weak self] in await self?.runLoop() }
    }

    func disconnect(reason: String?) {
        loopTask?.cancel()
        loopTask = nil
        if let s = session {
            for st in [s.inputStream, s.outputStream].compactMap({ $0 }) as [Stream] {
                st.close()
                st.remove(from: .main, forMode: .default)
                st.delegate = nil
            }
        }
        session = nil
        if let reason { addLog(reason) }
        status = reason.map { .failed($0) } ?? .idle
        targets = []
        LocationTracker.shared.setExternal(nil, track: nil)
    }

    private func resetProtocolState() {
        decoder = GDL39.Decoder()
        bigLength = false
        outBuffer = []
        stage = 0
        seen = []
        remoteVersion = []; remoteID = []; p305 = []
        trafficBytes = nil
        finalizeAcks = 0
        transfers = [:]
        completed = [:]
        pending = [:]
        handshakeStarted = Date()
        lastWakeReply = .distantPast
    }

    // MARK: Streams

    nonisolated func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .hasBytesAvailable:
            guard let input = aStream as? InputStream else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            var data: [UInt8] = []
            while input.hasBytesAvailable {
                let n = input.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data += buf[0..<n]
            }
            if !data.isEmpty { Task { @MainActor in self.ingest(data) } }
        case .hasSpaceAvailable:
            Task { @MainActor in self.flush() }
        case .errorOccurred:
            Task { @MainActor in self.disconnect(reason: "Bluetooth stream error") }
        case .endEncountered:
            Task { @MainActor in self.disconnect(reason: "GDL 39 closed the connection") }
        default:
            break
        }
    }

    private func flush() {
        guard let out = session?.outputStream else { return }
        while !outBuffer.isEmpty && out.hasSpaceAvailable {
            let n = outBuffer.withUnsafeBufferPointer { out.write($0.baseAddress!, maxLength: $0.count) }
            if n <= 0 { break }
            outBuffer.removeFirst(n)
        }
    }

    private func send(_ id: UInt8, ext: UInt16 = 0, _ payload: [UInt8] = []) {
        if verboseLog { addLog("→ \(id == 0 ? "0_\(ext)" : "\(id)") \(hex(payload.prefix(24)))") }
        outBuffer += GDL39.encode(id: id, ext: ext, payload: payload, bigLength: bigLength)
        flush()
    }

    private func sendRaw(_ bytes: [UInt8]) {
        outBuffer += bytes
        flush()
    }

    private func requestFile(_ type: UInt8, _ path: String) {
        pending[type] = Date()
        send(0, ext: 0, GDL39.fileRequest(type: type, path: path))
    }

    // MARK: Inbound

    private func ingest(_ bytes: [UInt8]) {
        for p in decoder.feed(bytes, bigLength: bigLength) { handle(p) }
    }

    private func handle(_ p: GDL39.Packet) {
        if verboseLog { addLog("← \(p.key) \(hex(p.payload.prefix(24)))") }

        // The GDL 39 sends the 10/178 wake every ~1 s until answered. Seeing it again well after we
        // answered means it dropped our session (e.g. after a Bluetooth stall), so start over.
        if p.id == 10, p.payload.first == 178, stage != 0, Date().timeIntervalSince(lastWakeReply) > 3 {
            addLog("GDL 39 restarted the session; handshaking again")
            resetProtocolState()
            bigLength = p.bigLength      // reply in whatever length format the device is using now
            status = .handshake("waiting for GDL 39")
            targets = []
        }
        if GDL39.ackKeys.contains(p.key) { send(6, GDL39.ackPayload(for: p)) }
        seen.insert(p.key)

        // Always-on dispatch
        switch p.key {
        case "249_": send(255, GDL39.identityPayload)
        case "0_305": p305 = p.payload
        case "0_32": send(0, ext: 33, [0xDE, 0xAD, 0xBE, 0xEF])
        case "0_33": if stage == 2 { remoteID = p.payload }
        case "0_307": handleNMEA(p.payload)
        case "0_1": handleFileHeader(p.payload)
        case "0_2": handleFileData(p.payload)
        case "0_3": handleFileAbort(p.payload)
        case "0_96": break          // periodic (~5 s) one-byte status from the device; meaning unknown
        default: break
        }

        // Handshake / setup sequence
        switch stage {
        case 0:
            if p.id == 10, p.payload.first == 178 {
                lastWakeReply = Date()
                send(10, [0xB2, 0x00])
                send(249)
                stage = 1
                status = .handshake("identifying")
            }
        case 1:
            if p.id == 255 {
                remoteVersion = p.payload
                send(0, ext: 32)
                requestFile(Self.trafficType, "/RAM/TRAFFIC_STATE")
                stage = 2
                status = .handshake("authenticating")
            }
        case 2, 3:
            tryAuthenticate()
        case 4:
            if p.key == "0_34" {
                addLog("Authenticated")
                stage = 10
                status = .handshake("negotiating packet size")
                send(0, ext: 16, [0x00, 0x08])
            }
        case 10:
            if p.key == "0_17" {
                send(6, GDL39.ackPayload(for: p))
                sendRaw(GDL39.packetSizeFinalizeRaw)
                stage = 11
            }
        case 11:
            if p.id == 6, p.payload.count >= 2, p.payload[1] == 10 || p.payload[0] == 10 {
                finalizeAcks += 1
            }
            if finalizeAcks >= 4 {
                bigLength = true
                stage = 20
                status = .connected
                addLog("Connected; enabling GPS and traffic")
                send(0, ext: 309, [0x01])
                send(0, ext: 306, [0x01, 0x03])          // 1 Hz, GPGGA + GPRMC
                requestFile(Self.trafficType, "/RAM/TRAFFIC_STATE")
            } else {
                sendRaw(GDL39.packetSizeFinalizeRaw)
            }
        default:
            break
        }
    }

    private func tryAuthenticate() {
        guard stage == 2 || stage == 3, let t = trafficBytes,
              seen.contains("249_"), seen.contains("0_32"), seen.contains("0_305") else { return }
        guard let sig = GDL39.handshake(remoteVersion: remoteVersion, traffic: t, remoteID: remoteID, p305: p305) else {
            disconnect(reason: "Handshake data incomplete (version \(remoteVersion.count)B, id \(remoteID.count)B, 305 \(p305.count)B)")
            return
        }
        send(0, ext: 34, sig)
        stage = 4
    }

    /// True if `handle` finished recently, so a 0_1/0_2 for it is a late retransmit, not a new transfer.
    /// (Handles are one byte and wrap, so only treat it as a duplicate for a short window.)
    private func recentlyCompleted(_ handle: UInt8) -> Bool {
        completed[handle].map { Date().timeIntervalSince($0) < 15 } ?? false
    }

    private func handleFileHeader(_ m: [UInt8]) {
        guard m.count >= 17 else { return }
        let type = m[14], handle = m[16]
        let size = Int(UInt32(m[2]) | UInt32(m[3]) << 8 | UInt32(m[4]) << 16 | UInt32(m[5]) << 24)
        guard size > 0 else {
            if verboseLog { addLog("File \(type) unavailable") }
            pending[type] = nil
            return
        }
        // The device resends the header when it hasn't seen our ack. Always re-ack, but don't wipe
        // a transfer that's already under way or restart one that just finished.
        let ack: [UInt8] = [0x01, 0x00, handle, 0, 0, 0, 0, 0]
        if let tr = transfers[handle], tr.type == type, tr.size == size {
            if verboseLog { addLog("Duplicate header for handle \(handle)") }
            send(0, ext: 8, ack)
            return
        }
        if recentlyCompleted(handle) {
            send(0, ext: 8, ack)
            return
        }
        transfers[handle] = (type, size, [], [])
        send(0, ext: 8, ack)
    }

    private func handleFileData(_ m: [UInt8]) {
        guard m.count >= 6 else { return }
        send(0, ext: 8, [0x02, 0x00] + Array(m[0..<6]))
        let handle = m[0]
        guard var tr = transfers[handle] else { return }
        // Bytes 0-5 are handle, 0, and a 4-byte position. A retransmitted chunk repeats them exactly;
        // appending it again would corrupt the file, so drop it.
        let chunkID = Array(m[0..<6])
        guard !tr.seen.contains(chunkID) else {
            if verboseLog { addLog("Duplicate data for handle \(handle)") }
            return
        }
        tr.seen.insert(chunkID)
        tr.data += m[6...]
        if tr.data.count < tr.size { transfers[handle] = tr; return }
        transfers[handle] = nil
        completed[handle] = Date()
        pending[tr.type] = nil
        fileComplete(type: tr.type, raw: Array(tr.data.prefix(tr.size)))
    }

    /// 0_3: the device gave up on a transfer (payload: handle, 0, type, 0..., path). Free the request
    /// so the periodic loop asks again instead of waiting for data that won't come.
    private func handleFileAbort(_ m: [UInt8]) {
        guard m.count >= 3 else { return }
        let handle = m[0], type = m[2]
        if verboseLog { addLog("Transfer aborted: handle \(handle), type \(type)") }
        transfers[handle] = nil
        pending[type] = nil
    }

    private func fileComplete(type: UInt8, raw: [UInt8]) {
        switch type {
        case Self.trafficType:
            guard let plain = GDL39.inflate(raw) else { addLog("Traffic: couldn't decompress"); return }
            if trafficBytes == nil {
                trafficBytes = plain
                tryAuthenticate()
            }
            if let t = GDL39.parseTraffic(plain) {
                targets = t.targets.filter { abs($0.lat) > 0.01 || abs($0.lon) > 0.01 }
                lastTraffic = Date()
            }
        case Self.groundStationType:
            groundStations = GDL39.parseGroundStations(GDL39.inflate(raw) ?? raw)
        default:
            if let f = Self.fisbFiles.first(where: { $0.type == type }) {
                fisbText[f.title] = GDL39.textRuns(fromSegmented: raw)
                fisbUpdated[f.title] = Date()
            }
        }
    }

    private func handleNMEA(_ m: [UInt8]) {
        guard let s = String(bytes: m.filter { $0 >= 32 && $0 < 127 }, encoding: .ascii) else { return }
        for sentence in s.components(separatedBy: "$").filter({ !$0.isEmpty }) {
            GDL39.parseNMEA("$" + sentence, into: &fix)
        }
        guard let lat = fix.lat, let lon = fix.lon, (fix.quality ?? 1) > 0 else { return }
        lastFix = Date()
        let loc = CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                             altitude: fix.altitudeM ?? 0, horizontalAccuracy: 10, verticalAccuracy: 15,
                             course: fix.trackTrue ?? -1, speed: (fix.speedKts ?? 0) * 0.514444,
                             timestamp: Date())
        if useGPS { LocationTracker.shared.setExternal(loc, track: fix.trackTrue) }
    }

    // MARK: Periodic requests

    private func runLoop() async {
        var lastGround = Date.distantPast
        var lastFisb = Date.distantPast
        var fisbIndex = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !status.isConnected {
                if stage == 11 { sendRaw(GDL39.packetSizeFinalizeRaw) }   // keep nudging until acked (as in the reference client)
                if Date().timeIntervalSince(handshakeStarted) > 25, case .handshake(let s) = status {
                    disconnect(reason: "Handshake timed out (\(s)). Make sure no other app is connected to the GDL 39 and its firmware is 4.0 or later.")
                    return
                }
                continue
            }
            let now = Date()
            if pending[Self.trafficType].map({ now.timeIntervalSince($0) > 3 }) ?? true {
                requestFile(Self.trafficType, "/RAM/TRAFFIC_STATE")
            }
            if now.timeIntervalSince(lastGround) > 10 {
                lastGround = now
                requestFile(Self.groundStationType, "/RAM/GROUND_STATION_LOG")
            }
            if now.timeIntervalSince(lastFisb) > 8 {
                lastFisb = now
                let f = Self.fisbFiles[fisbIndex % Self.fisbFiles.count]
                fisbIndex += 1
                requestFile(f.type, f.path)
            }
            if let t = lastFix, now.timeIntervalSince(t) > 5 { LocationTracker.shared.setExternal(nil, track: nil) }
        }
    }

    // MARK: Log

    func addLog(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("\(f.string(from: Date())) \(s)")
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }

    private func hex<S: Sequence>(_ b: S) -> String where S.Element == UInt8 {
        b.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
