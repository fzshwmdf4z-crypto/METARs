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
        case idle, connecting, handshake(String), connected, failed(String), unsupported(String)
        var text: String {
            switch self {
            case .idle: return "Not connected"
            case .connecting: return "Connecting…"
            case .handshake(let s): return "Handshake: \(s)"
            case .connected: return "Connected"
            case .failed(let s), .unsupported(let s): return s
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
    // Connext (com.garmin.connext): live attitude/AHRS, pressure altitude and a decoded message stream.
    @Published private(set) var attitude: Connext.Attitude?
    @Published private(set) var lastAttitude: Date?
    @Published private(set) var pressureAltFeet: Float?
    @Published private(set) var lastPressure: Date?
    @Published private(set) var connextAuthenticated = false
    @Published private(set) var connextStreaming = false
    @Published private(set) var connextMessageCounts: [String: Int] = [:]
    /// Rolling decoded data stream for the live view (newest last). Every line is also written to the
    /// AppLog capture file so it can be shared/emailed for later analysis.
    @Published private(set) var dataStream: [String] = []
    private let connext = ConnextClient()
    private var lastStreamUILog = Date.distantPast
    private var connextRawFrames = 0
    private var cxSpaceLogged = false
    private var cxWritesLogged = 0
    @Published private(set) var log: [String] = []
    @Published var verboseLog = false
    /// What iOS currently reports to the app: nil = no GDL 39 visible, else its name.
    @Published private(set) var detectedAccessory: String?
    /// Last thing the Connect button did, shown under it so every tap has visible feedback.
    @Published private(set) var lastAttempt: String?
    @AppStorage("gdlUseGPS") var useGPS = true
    /// Use the GDL 39's AHRS (attitude/heading) for the AI and HSI instead of the phone's sensors.
    @AppStorage("gdlUseAHRS") var useAHRS = false
    /// Show the GDL 39's ADS-B/TIS-B traffic on the map (instead of internet ADS-B).
    @AppStorage("gdlUseTraffic") var useTraffic = true
    /// Use the GDL 39's FIS-B weather (instead of / in addition to internet weather).
    @AppStorage("gdlUseWeather") var useWeather = true
    /// Connect by itself whenever iOS reports the GDL 39 (app launch, or when it comes in range).
    @AppStorage("gdlAutoConnect") var autoConnect = true
    /// READ-ONLY capture mode for a Garmin Connext accessory (GNX 375 / any unknown navigator).
    /// When on, a `com.garmin.connext` session TRANSMITS NOTHING — no hello, no auth, no stream
    /// requests, no transport nudge — it only opens the stream and records every inbound byte, and
    /// a capture is auto-started on connect so the opening bonding handshake isn't missed. This is
    /// the SAFE first-contact posture for a certified panel navigator (see
    /// docs/GNX375-Connext-Support.md, Phase 0). It does not affect the GDL 39's own protocols.
    @AppStorage("gdlReadOnlyCapture") var readOnlyCapture = false
    private var userDisconnected = false   // suppress auto-connect after the user taps Disconnect
    private var autoStartedCapture = false // we started the capture for a read-only session; stop it on disconnect

    private var session: EASession?
    private var decoder = GDL39.Decoder()
    private var bigLength = false
    private var outBuffer: [UInt8] = []
    // Always log the start of each session (raw bytes and packet types) so a new protocol variant,
    // like Connext, can be worked out from a copied log without turning on "Log packets".
    private var rawLogged = 0
    private var packetsLogged = 0
    /// Garmin Connext session (com.garmin.connext). Its message format isn't public and differs from the
    /// community-documented protocol, so for now the app only listens and logs everything it receives.
    private var connextMode = false
    /// How long a Connext session stays open to record data before the app lets the GDL 39 go.
    static let connextWindow: TimeInterval = 10
    private var connextBytes = 0
    private var connextChunks = 0
    private var stage = 0          // handshake stages, then 10 = packet-size phase, 20 = running
    private var seen = Set<String>()
    private var remoteVersion: [UInt8] = []
    private var remoteID: [UInt8] = []
    private var p305: [UInt8] = []
    private var trafficBytes: [UInt8]?
    // Detailed traffic (0x20000102, iAP only) keyed by ICAO address, with the time last seen. Used to
    // enrich the compact 0x3000 targets with squawk / velocity vector / vertical speed / geometric alt.
    private var detailByAddr: [UInt32: (detail: Connext.DetailedTarget, seen: Date)] = [:]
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
        NotificationCenter.default.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: .main) { [weak self] n in
            let acc = n.userInfo?[EAAccessoryKey] as? EAAccessory
            Task { @MainActor in
                guard let self else { return }
                if let acc { self.addLog("iOS reports accessory connected: \(Self.describe(acc))") }
                self.refreshDetection()
                self.autoConnectIfPossible()
            }
        }
        NotificationCenter.default.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] n in
            let acc = n.userInfo?[EAAccessoryKey] as? EAAccessory
            Task { @MainActor in
                guard let self else { return }
                self.refreshDetection()
                guard let s = self.session, acc == nil || acc?.connectionID == s.accessory?.connectionID else { return }
                self.disconnect(reason: "GDL 39 disconnected (Bluetooth link dropped or it was turned off)")
            }
        }
    }

    var gdlAccessory: EAAccessory? {
        EAAccessoryManager.shared().connectedAccessories.first { acc in
            GDL39.sessionProtocol(acc.protocolStrings) != nil || acc.name.uppercased().contains("GDL")
        }
    }

    private static func describe(_ acc: EAAccessory) -> String {
        "\(acc.name) by \(acc.manufacturer), model \(acc.modelNumber), fw \(acc.firmwareRevision), protocols [\(acc.protocolStrings.joined(separator: ", "))]"
    }

    /// Called at app launch and when the GDL 39 screen appears.
    func start() {
        let all = EAAccessoryManager.shared().connectedAccessories
        addLog("iOS lists \(all.count) accessor\(all.count == 1 ? "y" : "ies") to this app\(all.isEmpty ? "" : ": " + all.map(Self.describe).joined(separator: "; "))")
        refreshDetection()
        autoConnectIfPossible()
    }

    func refreshDetection() {
        detectedAccessory = gdlAccessory.map { "\($0.name) (fw \($0.firmwareRevision))" }
    }

    private func autoConnectIfPossible() {
        guard autoConnect, !userDisconnected, session == nil, gdlAccessory != nil else { return }
        switch status {
        case .idle, .failed: break
        default: return
        }
        addLog("GDL 39 available; connecting automatically")
        connect()
    }

    // MARK: Connect / disconnect

    /// User tapped Connect/Retry.
    func userConnect() {
        userDisconnected = false
        connect()
    }

    /// User tapped Disconnect.
    func userDisconnect() {
        userDisconnected = true
        disconnect(reason: nil)
        lastAttempt = "Disconnected. Tap Connect to reconnect."
    }

    func connect() {
        disconnect(reason: nil)
        status = .connecting
        let stamp = Date().formatted(date: .omitted, time: .standard)
        let all = EAAccessoryManager.shared().connectedAccessories
        addLog("Connect: iOS lists \(all.count) accessor\(all.count == 1 ? "y" : "ies")\(all.isEmpty ? "" : ": " + all.map(Self.describe).joined(separator: "; "))")
        refreshDetection()
        guard let acc = gdlAccessory else {
            let msg: String
            if all.isEmpty {
                msg = "iOS isn't reporting any accessory to the app. If Settings → Bluetooth shows the GDL 39 as Connected: force-quit AeroPulse (swipe it away) and reopen it; if that doesn't help, turn the GDL 39 off and on and wait for Settings to say Connected. If it still says this, send the Diagnostics log."
            } else {
                msg = "iOS reports \(all.map(\.name).joined(separator: ", ")) but no GDL 39. Check that the GDL 39 says \"Connected\" in iPhone Settings → Bluetooth."
            }
            status = .failed(msg)
            lastAttempt = "\(stamp): no GDL 39 available"
            addLog("Connect failed: no accessory with a GDL 39 protocol")
            return
        }
        guard let proto = GDL39.sessionProtocol(acc.protocolStrings) else {
            status = .failed("Found \(acc.name) but it offers no Garmin protocol: [\(acc.protocolStrings.joined(separator: ", "))]. Send the Diagnostics log.")
            lastAttempt = "\(stamp): accessory has no usable protocol"
            addLog("Connect failed: no Garmin protocol on \(Self.describe(acc))")
            return
        }
        addLog(proto == GDL39.connext ? "Using Garmin Connext (\(proto))" : "Using legacy GDL 39 protocol \(proto)")
        guard let s = EASession(accessory: acc, forProtocol: proto) else {
            status = .failed("iOS refused a session with the GDL 39. Another app (Garmin Pilot, ForeFlight) may be using it — close that app completely and tap Retry.")
            lastAttempt = "\(stamp): iOS refused the session"
            addLog("Connect failed: EASession refused for \(Self.describe(acc))")
            return
        }
        accessoryInfo = "\(acc.name) · fw \(acc.firmwareRevision) · s/n \(acc.serialNumber)"
        addLog("Session opened on \(proto) (\(acc.name), fw \(acc.firmwareRevision))")
        lastAttempt = "\(stamp): session opened, handshaking…"
        session = s
        connextMode = proto == GDL39.connext
        connextBytes = 0
        connextChunks = 0
        resetProtocolState()
        for st in [s.inputStream, s.outputStream].compactMap({ $0 }) as [Stream] {
            st.delegate = self
            st.schedule(in: .main, forMode: .default)
            st.open()
        }
        let readOnly = connextMode && readOnlyCapture
        status = readOnly ? .handshake("Connext read-only: listening (sending nothing)…")
                          : (connextMode ? .handshake("Garmin Connext: syncing…") : .handshake("waiting for GDL 39"))
        if connextMode {
            attitude = nil; pressureAltFeet = nil
            connextAuthenticated = false; connextStreaming = false; connextMessageCounts = [:]
            connextRawFrames = 0; dataStream = []
            cxSpaceLogged = false; cxWritesLogged = 0
            if readOnly {
                // SAFE first-contact capture (GNX 375 / unknown navigator): transmit NOTHING. Auto-start
                // a capture now so the opening bonding/hello handshake — which arrives immediately — is
                // recorded. No hello, no auth, no requests are sent. See docs/GNX375-Connext-Support.md.
                addLog("Connext session: READ-ONLY capture — listening only, sending nothing. Auto-recording to capture.")
                if !ConnextCapture.shared.active { startCapture(); autoStartedCapture = true }
            } else {
                addLog("Connext session: native client — transport SYNC → MD5 auth → requesting attitude, GPS, pressure, traffic.")
                sendRaw(connext.start())
            }
        }
        loopTask = Task { [weak self] in await self?.runLoop() }
    }

    func disconnect(reason: String?) {
        loopTask?.cancel()
        loopTask = nil
        if autoStartedCapture {
            // Finalize the read-only capture we auto-started so it's written out and shareable.
            autoStartedCapture = false
            if ConnextCapture.shared.active { stopCapture() }
        }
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
        detailByAddr = [:]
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
        rawLogged = 0
        packetsLogged = 0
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
            let which = aStream is OutputStream ? "output" : "input"
            let err = aStream.streamError?.localizedDescription ?? "unknown"
            Task { @MainActor in
                if self.connextMode { self.addLog("cx: \(which) stream error — \(err)") }
                self.disconnect(reason: "Bluetooth stream error")
            }
        case .endEncountered:
            let which = aStream is OutputStream ? "output" : "input"
            Task { @MainActor in
                if self.connextMode { self.addLog("cx: \(which) stream endEncountered (peer closed)") }
                self.disconnect(reason: "GDL 39 closed the connection")
            }
        default:
            break
        }
    }

    private func flush() {
        guard let out = session?.outputStream else { return }
        if connextMode && !cxSpaceLogged && out.hasSpaceAvailable {
            cxSpaceLogged = true
            addLog("cx: output stream ready (hasSpaceAvailable)")
        }
        while !outBuffer.isEmpty && out.hasSpaceAvailable {
            let n = outBuffer.withUnsafeBufferPointer { out.write($0.baseAddress!, maxLength: $0.count) }
            if n <= 0 { break }
            if connextMode && cxWritesLogged < 12 { cxWritesLogged += 1; addLog("cx: wrote \(n) B to GDL 39") }
            outBuffer.removeFirst(n)
        }
    }

    private func send(_ id: UInt8, ext: UInt16 = 0, _ payload: [UInt8] = []) {
        if verboseLog || AppLog.shared.capturing || packetsLogged < 80 { addLog("→ \(id == 0 ? "0_\(ext)" : "\(id)") \(hex(payload.prefix(24)))") }
        outBuffer += GDL39.encode(id: id, ext: ext, payload: payload, bigLength: bigLength)
        flush()
    }

    private func sendRaw(_ bytes: [UInt8]) {
        if connextMode { logConnextRaw("TX", bytes) }
        outBuffer += bytes
        flush()
    }

    /// Raw-byte visibility for the Connext handshake (diagnostic). Logs full hex of the first frames in
    /// each direction so an exported capture shows the exact on-wire framing (crucial for confirming the
    /// iOS iAP frame layout vs. the RFCOMM capture the client was built from). Capped so 5 Hz streaming
    /// doesn't flood once it works.
    private func logConnextRaw(_ dir: String, _ bytes: [UInt8]) {
        guard connextRawFrames < 400 else { return }
        connextRawFrames += 1
        let h = bytes.prefix(256).map { String(format: "%02x", $0) }.joined()
        let more = bytes.count > 256 ? "…" : ""
        AppLog.shared.log("CXRAW", "\(dir)[\(bytes.count)] \(h)\(more)")
        dataStream.append("\(dir) raw[\(bytes.count)] \(h)\(more)")
        if dataStream.count > 600 { dataStream.removeFirst(dataStream.count - 600) }
        // Mirror the first several frames into the MAIN log too, so a copy of the diagnostic log (not
        // just the data-stream view) shows the on-wire bytes.
        if connextRawFrames <= 12 { addLog("cx \(dir)[\(bytes.count)] \(bytes.prefix(48).map { String(format: "%02x", $0) }.joined())\(bytes.count > 48 ? "…" : "")") }
    }

    private func requestFile(_ type: UInt8, _ path: String) {
        pending[type] = Date()
        send(0, ext: 0, GDL39.fileRequest(type: type, path: path))
    }

    // MARK: Inbound

    private func ingest(_ bytes: [UInt8]) {
        if connextMode {
            connextBytes += bytes.count
            logConnextRaw("RX", bytes)
            ConnextCapture.shared.appendRaw(bytes)       // flight capture: byte-perfect inbound stream
            if readOnlyCapture {
                // Read-only: record only. Do NOT feed the client (which would emit auth/requests).
                if !connextStreaming {
                    connextStreaming = true
                    status = .connected
                    addLog("Connext read-only: receiving data (\(bytes.count) B) — recording, not responding.")
                }
                return
            }
            applyConnext(connext.receive(bytes))
            return
        }
        if rawLogged < 1536 {
            let take = Array(bytes.prefix(1536 - rawLogged))
            rawLogged += take.count
            for i in stride(from: 0, to: take.count, by: 48) {
                addLog("raw ← \(hex(take[i..<min(i + 48, take.count)]))")
            }
        }
        for p in decoder.feed(bytes, bigLength: bigLength) { handle(p) }
    }

    private func handle(_ p: GDL39.Packet) {
        if verboseLog || AppLog.shared.capturing || packetsLogged < 80 {
            packetsLogged += 1
            addLog("← \(p.key) \(hex(p.payload.prefix(24)))\(p.payload.count > 24 ? " …(\(p.payload.count) B)" : "")")
        }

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
                lastAttempt = "\(Date().formatted(date: .omitted, time: .standard)): connected"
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
        ingestNMEA([s])
    }

    /// Parse one or more NMEA sentences (legacy `0_307` buffer or Connext GPGGA/GPRMC/GPGSA) into the fix
    /// and, when the GDL 39 GPS is selected, push the position to the shared tracker.
    private func ingestNMEA(_ sentences: [String]) {
        for s in sentences {
            for sentence in s.components(separatedBy: "$").filter({ !$0.isEmpty }) {
                GDL39.parseNMEA("$" + sentence, into: &fix)
            }
        }
        guard let lat = fix.lat, let lon = fix.lon, (fix.quality ?? 1) > 0 else { return }
        lastFix = Date()
        let loc = CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                             altitude: fix.altitudeM ?? 0, horizontalAccuracy: 10, verticalAccuracy: 15,
                             course: fix.trackTrue ?? -1, speed: (fix.speedKts ?? 0) * 0.514444,
                             timestamp: Date())
        if useGPS { LocationTracker.shared.setExternal(loc, track: fix.trackTrue) }
    }

    // MARK: Connext

    private func applyConnext(_ o: ConnextClient.Output) {
        if !o.send.isEmpty { sendRaw(o.send) }
        for m in o.allMessages { ConnextCapture.shared.appendMessage(m) }   // flight capture: every record
        for line in o.log { addLog(line) }
        if o.authenticated { connextAuthenticated = true }
        if let a = o.attitude {
            attitude = a; lastAttitude = Date()
            connextMessageCounts["ATTITUDE", default: 0] += 1
            logData(String(format: "ATT  roll %+6.1f°  pitch %+6.1f°  hdg %5.1f°  turn %+5.1f°/s  accel(n %+.2f lat %+.2f)  conv %d%%  valid[%@%@%@]",
                           a.rollDeg, a.pitchDeg, a.headingDeg, a.turnRateDegPerSec, a.normalAccel, a.lateralAccel,
                           Int(a.stagePercent), a.rollValid ? "R" : "-", a.pitchValid ? "P" : "-", a.trackValid ? "H" : "-"))
            if useAHRS { AttitudeStore.shared.setGDLAttitude(a) }
        }
        if let p = o.pressureAltFeet {
            pressureAltFeet = p; lastPressure = Date()
            connextMessageCounts["PRESSURE", default: 0] += 1
            logData(String(format: "PRES alt %d ft", Int(p)))
            if useAHRS { AttitudeStore.shared.setGDLBaroAltFeet(Double(p)) }
        }
        // GPS (plain NMEA over Connext). Makes "Use GDL 39 GPS" work on iOS, where there is no legacy path.
        if !o.nmea.isEmpty {
            connextMessageCounts["GPS", default: 0] += 1
            ingestNMEA(o.nmea)
        }
        // Detailed traffic (cxp 0x20000102, iAP only): Mode-3/A squawk, N/S & E/W velocity, vertical
        // speed, geometric altitude — one target per record. Stored by ICAO address and used to enrich
        // the compact 0x3000 targets below. (Not on the RFCOMM serial surface; the iOS iAP link carries
        // it, as Garmin Pilot demonstrates.)
        for body in o.detailBodies {
            connextMessageCounts["TRAFFIC_DETAIL", default: 0] += 1
            if let d = Connext.decodeTrafficDetailed(body) { detailByAddr[d.icaoAddress] = (d, Date()) }
        }
        let detailCutoff = Date().addingTimeInterval(-15)   // drop stale squawk/velocity
        detailByAddr = detailByAddr.filter { $0.value.seen >= detailCutoff }

        // ADS-B/TIS-B traffic (cxp 0x3000/0x3001). Compact Connext layout, verified live against real
        // traffic (address+callsign match Garmin Pilot; lat/lon scale calibrated off the device's own
        // ownship field; ground speed/track cross-checked to the detailed iAP record — see
        // Connext.decodeTraffic). Each target is enriched with the detailed record (squawk/velocity
        // vector/vertical speed/geo-alt) when one has arrived for that address over iAP.
        for body in o.trafficBodies {
            connextMessageCounts["TRAFFIC", default: 0] += 1
            AppLog.shared.log("CXTRAFFIC", body.map { String(format: "%02x", $0) }.joined())
            let decoded = Connext.decodeTraffic(body)
            let good: [GDL39.Target] = decoded
                .filter { abs($0.latitudeDeg) > 0.01 || abs($0.longitudeDeg) > 0.01 }
                .map { t in
                    let d = detailByAddr[t.icaoAddress]?.detail
                    let alt = Float(t.pressureAltFeet)
                    let cs = (d?.callsign.isEmpty == false) ? d!.callsign : t.callsign
                    return GDL39.Target(
                        id: t.icaoAddress, address: t.icaoAddress,
                        lat: t.latitudeDeg, lon: t.longitudeDeg,
                        pressureAlt: alt, geoAlt: d?.geoAltFeet ?? 0,
                        relativeAlt: relativeAltFeet(alt),
                        track: Float(d?.trackDeg ?? t.trackDeg),
                        groundSpeed: Float(d?.groundSpeedKt ?? Double(t.groundSpeedKt ?? 0)),
                        verticalSpeed: d?.verticalSpeedFPM ?? 0,
                        distanceNM: distanceNM(toLat: t.latitudeDeg, lon: t.longitudeDeg),
                        isTISB: false, airborne: true, alert: t.status,
                        emitterCategory: t.emitterCategory, callsign: cs, stateAge: 0,
                        squawk: d?.squawk ?? "", hasDetail: d != nil)
                }
            if !good.isEmpty { targets = good; lastTraffic = Date() }
        }
        // FIS-B weather uplink (cxp 0x3010). Likewise best-effort until confirmed against live reception.
        for body in o.fisbBodies {
            connextMessageCounts["FISB", default: 0] += 1
            AppLog.shared.log("CXFISB", body.map { String(format: "%02x", $0) }.joined())
            let runs = GDL39.textRuns(fromSegmented: body)
            if !runs.isEmpty { fisbText["FIS-B (Connext)"] = runs; fisbUpdated["FIS-B (Connext)"] = Date() }
        }
        if o.streaming, !connextStreaming {
            connextStreaming = true
            status = .connected
            lastAttempt = "\(Date().formatted(date: .omitted, time: .standard)): Connext streaming"
            addLog("Connext: authenticated and streaming live data")
        } else if let s = o.statusText, !connextStreaming {
            status = .handshake(s)
        }
    }

    /// Great-circle distance (nm) from the current GPS fix to a target; 0 when we have no own position.
    private func distanceNM(toLat lat: Double, lon: Double) -> Float {
        guard let la = fix.lat, let lo = fix.lon else { return 0 }
        let r = Double.pi / 180
        let dLat = (lat - la) * r, dLon = (lon - lo) * r
        let a = sin(dLat/2)*sin(dLat/2) + cos(la*r)*cos(lat*r)*sin(dLon/2)*sin(dLon/2)
        return Float(3440.065 * 2 * atan2(sqrt(a), sqrt(1-a)))   // earth radius in nm
    }

    /// Target altitude relative to our own pressure altitude (ft); 0 when ownship pressure alt is unknown.
    private func relativeAltFeet(_ targetPressureAltFeet: Float) -> Float {
        guard let own = pressureAltFeet else { return 0 }
        return targetPressureAltFeet - own
    }

    /// Start a flight capture, tagging it with the device identity iOS exposes over iAP (firmware/serial
    /// aren't on the Connext wire — see docs §10.12.1 — but the EAAccessory carries them).
    func startCapture() {
        var info: [String: String] = [:]
        if let a = gdlAccessory {
            info["name"] = a.name
            info["manufacturer"] = a.manufacturer
            info["model"] = a.modelNumber
            info["firmware"] = a.firmwareRevision
            info["serial"] = a.serialNumber
            info["protocols"] = a.protocolStrings.joined(separator: ",")
        }
        ConnextCapture.shared.start(device: info)
    }

    func stopCapture() { ConnextCapture.shared.stop() }

    /// Append one decoded data line to the live stream and the shareable log file.
    private func logData(_ line: String) {
        AppLog.shared.log("CXDATA", line)          // every frame → capture file for later analysis
        let now = Date()
        // keep the on-screen stream readable: cap it and don't update the UI more than ~3×/s
        if now.timeIntervalSince(lastStreamUILog) > 0.33 {
            lastStreamUILog = now
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
            dataStream.append("\(f.string(from: now))  \(line)")
            if dataStream.count > 600 { dataStream.removeFirst(dataStream.count - 600) }
        }
    }

    // MARK: Periodic requests

    private func runLoop() async {
        var lastGround = Date.distantPast
        var lastFisb = Date.distantPast
        var fisbIndex = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if connextMode && readOnlyCapture {
                // Read-only capture: never transmit (no tick/retransmit), never time out. Just keep the
                // stream open and recording for as long as the user leaves it connected.
                continue
            }
            if connextMode {
                applyConnext(connext.tick())        // retransmit unacked frames / nudge the queue
                // Revert the AI/HSI to phone sensors if the AHRS switch is off or attitude has gone stale.
                if !useAHRS || (lastAttitude.map { Date().timeIntervalSince($0) > 3 } ?? true) {
                    AttitudeStore.shared.clearGDL()
                }
                if !connextStreaming, Date().timeIntervalSince(handshakeStarted) > 30 {
                    disconnect(reason: "Connext handshake didn't complete (no data stream). Power-cycle the GDL 39 and tap Retry; close any other app (Garmin Pilot, FltPlan Go) that may be using it.")
                    lastAttempt = "\(Date().formatted(date: .omitted, time: .standard)): Connext handshake timed out"
                    return
                }
                continue
            }
            if !status.isConnected {
                // Some units — and a GDL 39 left mid-session from a prior connection — don't resend
                // the 10/178 wake on a fresh link; they sit quiet or emit only link frames, so a
                // purely reactive client stalls at stage 0 forever. Kick it ourselves with the same
                // wake + inquiry the device would have prompted. (Verified live against a GDL 39 3D.)
                if !connextMode, stage == 0, lastWakeReply == .distantPast,
                   Date().timeIntervalSince(handshakeStarted) > 2 {
                    addLog("No wake from GDL 39; initiating handshake (wake + inquiry)")
                    lastWakeReply = Date()
                    send(10, [0xB2, 0x00])
                    send(249)
                    stage = 1
                    status = .handshake("identifying")
                }
                if stage == 11 { sendRaw(GDL39.packetSizeFinalizeRaw) }   // keep nudging until acked (as in the reference client)
                if !connextMode, Date().timeIntervalSince(handshakeStarted) > 25, case .handshake(let s) = status {
                    disconnect(reason: "Handshake timed out (\(s)). The GDL 39 didn't answer as expected. Make sure no other app or device is connected to it, then tap Retry.")
                    lastAttempt = "\(Date().formatted(date: .omitted, time: .standard)): handshake timed out"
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
        AppLog.shared.log("GDL39", s)
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        log.append("\(f.string(from: Date())) \(s)")
        if log.count > 4000 { log.removeFirst(log.count - 4000) }
    }

    private func hex<S: Sequence>(_ b: S) -> String where S.Element == UInt8 {
        b.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
