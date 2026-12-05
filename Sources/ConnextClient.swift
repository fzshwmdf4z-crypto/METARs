import Foundation

/// Drives a GDL 39 Connext session end-to-end: transport ARQ (SYNC + sequenced DATA with cumulative
/// ACKs and retransmit), the app-layer handshake (hello → advertise → MD5 auth → provision/E-blob →
/// stream requests), and decode of the streamed sensor messages.
///
/// The byte sequences here were captured verbatim from Garmin's own library driving a real GDL 39 3D
/// (see docs/GDL39-Connext-exchange.log). The client is transport-aware (seq/ack/retransmit) and
/// drives the handshake reactively off received content, so it tolerates the device's retransmits.
///
/// Usage (from GDL39Manager): call `start()` once to get the opening SYNC; feed every chunk from the
/// input stream to `receive(_:)`; call `tick()` on a short timer for retransmit/keepalive. Each returns
/// `Output` with bytes to write and any decoded events.
final class ConnextClient {

    struct Output {
        var send: [UInt8] = []
        var attitude: Connext.Attitude?
        var pressureAltFeet: Float?
        var log: [String] = []
        var statusText: String?
        var authenticated = false
        var streaming = false
    }

    enum Stage: String { case idle, synced, helloed, advertised, authed, provisioned, streaming }

    private(set) var stage: Stage = .idle
    private var reader = Connext.FrameReader()

    // ARQ state
    private var txSeq: UInt8 = 1              // next DATA seq to send (SYNC is seq 0)
    private var rxExpected: UInt8 = 1         // next device DATA seq we expect
    private var outstanding: (seq: UInt8, bytes: [UInt8], sentAt: Date)?
    private var queue: [[UInt8]] = []         // app-frame payloads waiting to go out (stop-and-wait)
    private var lastChallenge: [UInt8]?
    private var sawDeviceData = false
    private var requestsSent = false
    private var attitudeCount = 0
    private var syncBytes: [UInt8] = []
    private var lastSyncAt = Date.distantPast
    private var gotAnything = false

    private let token: [UInt8]
    private let eBlob: [UInt8]

    init(token: [UInt8] = ConnextCredential.token, eBlob: [UInt8] = ConnextCredential.e) {
        self.token = token
        self.eBlob = eBlob
    }

    // MARK: Public driver API

    /// Opening SYNC frame. Params mirror the library's (MTU 1500, window 150).
    func start() -> [UInt8] {
        stage = .idle
        txSeq = 1; rxExpected = 1; outstanding = nil; queue = []
        sawDeviceData = false; requestsSent = false; attitudeCount = 0
        let ms = UInt16(truncatingIfNeeded: Int(Date().timeIntervalSince1970 * 1000))
        sawDeviceData = false; gotAnything = false
        let payload: [UInt8] = [0x01, 0x03, 0x01, 0x00, 0x04, 0xDC, 0x05, 0x96, 0x00,
                                UInt8(ms & 0xFF), UInt8(ms >> 8), 0x00, 0x00]
        syncBytes = Connext.encodeFrame(Connext.Frame(type: .sync, flags: 1, seq: 0, payload: payload))
        lastSyncAt = Date()
        return syncBytes
    }

    /// Feed bytes from the device; returns bytes to send plus any decoded events.
    func receive(_ bytes: [UInt8]) -> Output {
        var out = Output()
        if !bytes.isEmpty { gotAnything = true }
        for frame in reader.feed(bytes) {
            handle(frame, &out)
        }
        pumpQueue(&out)
        return out
    }

    /// Call periodically (~0.2 s): retransmit an unacked frame, or nudge the queue.
    func tick() -> Output {
        var out = Output()
        // Until the device responds at all, keep re-sending our SYNC ~1 Hz. Over RFCOMM the device
        // broadcasts SYNC continuously so this is moot, but over iOS iAP a freshly-opened session may
        // wait for us, and a single lost SYNC would otherwise strand the link until the device times out.
        if !gotAnything, Date().timeIntervalSince(lastSyncAt) > 1.0 {
            lastSyncAt = Date()
            out.send += syncBytes
            out.log.append("Connext: no response yet — re-sending transport SYNC")
            return out
        }
        if let o = outstanding, Date().timeIntervalSince(o.sentAt) > 0.4 {
            outstanding?.sentAt = Date()
            out.send += o.bytes
        } else {
            pumpQueue(&out)
        }
        return out
    }

    // MARK: Transport

    private func handle(_ f: Connext.Frame, _ out: inout Output) {
        // The device's `flags` is the next seq it expects from us → everything below it is acked.
        if let o = outstanding, f.flags != o.seq { // flags advanced past our frame → acked
            if seqGE(f.flags, o.seq &+ 1) { outstanding = nil }
        }

        if f.type == .sync {
            // (re)start of a transport session
            rxExpected = 1
            if stage == .idle || stage == .streaming {
                out.log.append("Connext: transport SYNC (device params \(hex(f.payload)))")
            }
            if stage == .idle {
                stage = .synced
                enqueueHello()
            } else {
                // device re-synced mid-session: restart the handshake
                stage = .synced
                txSeq = 1; outstanding = nil; queue = []
                enqueueHello()
                out.statusText = "Connext: re-syncing"
            }
            // ack the SYNC
            out.send += ackFrame()
            return
        }

        // DATA frame
        var acceptedPayload = false
        if !f.payload.isEmpty {
            if f.seq == rxExpected {
                acceptedPayload = true
                rxExpected = rxExpected &+ 1
                process(appMessages: Connext.splitApp(f.payload), &out)
            } else {
                // duplicate/retransmit — re-ack, don't reprocess
            }
        }
        // ack device data if it carried payload and we have nothing queued to piggyback on
        if acceptedPayload && queue.isEmpty && outstanding == nil {
            out.send += ackFrame()
        }
    }

    private func ackFrame() -> [UInt8] {
        Connext.encodeFrame(Connext.Frame(type: .data, flags: rxExpected, seq: txSeq &- 1, payload: []))
    }

    /// Send the next queued app-frame if the link is free (stop-and-wait).
    private func pumpQueue(_ out: inout Output) {
        guard outstanding == nil, !queue.isEmpty else { return }
        let payload = queue.removeFirst()
        let frame = Connext.encodeFrame(Connext.Frame(type: .data, flags: rxExpected, seq: txSeq, payload: payload))
        outstanding = (txSeq, frame, Date())
        txSeq = txSeq &+ 1
        out.send += frame
    }

    /// Queue one DATA frame carrying one or more app messages.
    private func enqueue(_ messages: [Connext.AppMessage]) {
        queue.append(messages.flatMap { Connext.encodeApp($0) })
    }

    // MARK: App handshake (templates captured from the library)

    private func enqueueHello() {
        stage = .helloed
        enqueue([Connext.AppMessage(type: 0x02, cxpId: 0, body: [0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x14])])
    }

    private func process(appMessages msgs: [Connext.AppMessage], _ out: inout Output) {
        for m in msgs {
            switch m.cxpId {
            case Connext.CxpId.authChallenge:
                lastChallenge = m.body
                let resp = Connext.authResponse(token: token, challenge: m.body)
                out.log.append("Connext: AUTH_CHALLENGE \(hex(m.body)) → response \(hex(resp))")
                // AUTH_RESPONSE body: 01 00 00 00 | md5(16) | 0x78 padding(16)
                var body: [UInt8] = [0x01, 0x00, 0x00, 0x00]
                body += resp
                body += [UInt8](repeating: 0x78, count: 16)
                enqueue([Connext.AppMessage(type: 0x0c, cxpId: Connext.CxpId.authResponse, body: body)])
                stage = .authed
                out.authenticated = true
                out.statusText = "Connext: authenticated"
            case Connext.CxpId.attitude5Hz, Connext.CxpId.attitude10Hz:
                if let att = Connext.decodeAttitude(m.body) {
                    out.attitude = att
                    attitudeCount += 1
                    if stage != .streaming { stage = .streaming; out.statusText = "Connext: streaming" }
                    out.streaming = true
                }
            case Connext.CxpId.pressureAlt:
                if let ft = Connext.decodePressureAltFeet(m.body) { out.pressureAltFeet = ft; out.streaming = true }
            default:
                break
            }
        }

        // Drive the handshake forward off milestones in what the device sent.
        if stage == .helloed, !sawDeviceData {
            // device's first data burst → advertise our auth identity
            sawDeviceData = true
            enqueueAdvertise()
        }
        // Once authed, after the device sends its capability directory, provision (echo + E blob)
        // then request the streams. Trigger on seeing the device's directory message (cxpId 4 / the
        // large cxpId-0 list) which arrives right after it accepts auth.
        if stage == .authed, msgs.contains(where: { $0.cxpId == 0x0004 || ($0.cxpId == 0 && $0.body.count > 100) }) {
            enqueueProvision()
            stage = .provisioned
            out.log.append("Connext: provisioning (directory echo + license) and requesting streams")
        }
        if stage == .provisioned, !requestsSent {
            requestsSent = true
            enqueueRequests()
        }
    }

    private func enqueueAdvertise() {
        stage = .advertised
        enqueue([
            Connext.AppMessage(type: 0x02, cxpId: 0,
                body: [0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x01, 0x13, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x13]),
            Connext.AppMessage(type: 0x0c, cxpId: 0,
                body: [0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]),
        ])
    }

    private func enqueueProvision() {
        let directoryEcho: [UInt8] = [
            0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00,
            0x00, 0x10, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x02, 0x20, 0x00, 0x00,
            0x00, 0x21, 0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x00, 0x30, 0x00, 0x00, 0x10, 0x30, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]
        enqueue([
            Connext.AppMessage(type: 0x02, cxpId: 0, body: [0x04, 0x00, 0x00, 0x00, 0x00]),
            Connext.AppMessage(type: 0x0c, cxpId: 0, body: directoryEcho),
            Connext.AppMessage(type: 0x0c, cxpId: Connext.CxpId.authUser, body: eBlob),
        ])
    }

    private func enqueueRequests() {
        // Batched request list (cxpId + mode), captured from the library for our stream set:
        // product, GPGGA, GPRMC, attitude 5Hz, pressure alt, traffic, FIS-B.
        let body: [UInt8] = [
            0x01,
            0x00, 0x10, 0x00, 0x00,              // 0x1000 product
            0x00, 0x00, 0x20, 0x00, 0x00, 0x01,  // 0x2000 GPGGA periodic
            0x00, 0x00, 0x02, 0x20, 0x00, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x21, 0x00, 0x00, 0x01,  // 0x2100 attitude periodic
            0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x01,  // 0x2200 pressure periodic
            0x00, 0x01, 0x00, 0x30, 0x00, 0x00, 0x01,  // 0x3000 traffic
            0x10, 0x30, 0x00, 0x00]
        enqueue([Connext.AppMessage(type: 0x02, cxpId: 0, body: body)])
    }

    // MARK: helpers

    /// Unsigned "a >= b" on the 8-bit sequence ring (within a half-window).
    private func seqGE(_ a: UInt8, _ b: UInt8) -> Bool { UInt8(a &- b) < 0x80 }

    private func hex<S: Sequence>(_ b: S) -> String where S.Element == UInt8 {
        b.map { String(format: "%02X", $0) }.joined()
    }
}
