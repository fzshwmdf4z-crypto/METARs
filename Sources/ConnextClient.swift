import Foundation

/// Drives a GDL 39 Connext session end-to-end: transport ARQ (SYNC + sequenced DATA with cumulative
/// ACKs and retransmit) over RFCOMM, the app-layer handshake (hello → advertise → provision/E-blob →
/// MD5 auth → stream requests), the stop-and-wait receive-confirm, and decode of the sensor messages.
///
/// The handshake is driven reactively off received CONTENT, so it works for both message orderings the
/// device uses and tolerates retransmits. Two findings proven emulator-free against a real GDL 39 3D
/// (fw 4.81) via tools/gdl39/pyconnext.py and documented in docs/GDL39-Protocol.md §10.4.1:
///   • PROVISION-BEFORE-CHALLENGE: when the device advertises auth without the cxp0002 challenge, send
///     our provisioning (GRM_SALT E-blob) first to make it issue the challenge. (Don't provision twice.)
///   • RECEIVE-CONFIRM: reply to each sensor frame with an app-layer "04 <cxpId32LE>" list of the ids
///     received; the device waits for this (stop-and-wait) before sending the next frame.
/// These are app-layer, so they apply to iOS/iAP too (which just omits the C0/ARQ transport wrapper).
///
/// Usage (from GDL39Manager): call `start()` once to get the opening SYNC; feed every chunk from the
/// input stream to `receive(_:)`; call `tick()` on a short timer for retransmit/keepalive. Each returns
/// `Output` with bytes to write and any decoded events.
final class ConnextClient {

    struct Output {
        var send: [UInt8] = []
        var attitude: Connext.Attitude?
        var pressureAltFeet: Float?
        var nmea: [String] = []            // GPGGA/GPRMC/GPGSA sentences (cxp 0x2000/0x2002/0x2004)
        var trafficBodies: [[UInt8]] = []  // raw ADS-B/TIS-B bodies (cxp 0x3000)
        var detailBodies: [[UInt8]] = []   // raw detailed-traffic bodies (cxp 0x20000102, iAP only)
        var fisbBodies: [[UInt8]] = []     // raw FIS-B uplink bodies (cxp 0x3010)
        var allMessages: [Connext.AppMessage] = []  // EVERY app record this batch, raw, for flight capture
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
    private var provTried = false            // sent provisioning early to unlock the auth challenge
    private var attitudeCount = 0
    private var syncBytes: [UInt8] = []
    private var lastSyncAt = Date.distantPast
    private var gotAnything = false

    /// Over iOS iAP (External Accessory, `com.garmin.connext`) the device speaks the **app layer
    /// directly** — there is NO `C0` transport/ARQ wrapper, no SYNC and no seq/ack. (Verified live:
    /// the device's first reply was a bare app record `01 0f00 02 00000000 00 00 00 00 00 01 14`, its
    /// hello, with no leading C0.) The EA session is already a reliable ordered stream, so we send and
    /// parse plain app records. The transport path below is kept for the RFCOMM/SPP case.
    private let iap: Bool
    private var appBuf: [UInt8] = []        // incoming app-record bytes (iap mode), buffered across reads
    private var helloSent = false

    private let token: [UInt8]
    private let eBlob: [UInt8]

    init(token: [UInt8] = ConnextCredential.token, eBlob: [UInt8] = ConnextCredential.e, iap: Bool = true) {
        self.token = token
        self.eBlob = eBlob
        self.iap = iap
    }

    // MARK: Public driver API

    /// Opening SYNC frame. Params mirror the library's (MTU 1500, window 150).
    func start() -> [UInt8] {
        stage = .idle
        txSeq = 1; rxExpected = 1; outstanding = nil; queue = []
        sawDeviceData = false; requestsSent = false; attitudeCount = 0; provTried = false
        gotAnything = false; appBuf = []; helloSent = false

        if iap {
            // No transport layer: open with our app-layer hello (same record the device sends us).
            stage = .synced
            enqueueHello()
            helloSent = true
            lastSyncAt = Date()
            var out = Output()
            pumpQueue(&out)
            return out.send
        }

        let ms = UInt16(truncatingIfNeeded: Int(Date().timeIntervalSince1970 * 1000))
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
        if iap {
            appBuf += bytes
            let msgs = drainAppMessages()
            if !msgs.isEmpty {
                if stage != .streaming {
                    let ids = msgs.map { String(format: "0x%04X", $0.cxpId) }.joined(separator: ",")
                    out.log.append("Connext: device sent app msgs [\(ids)] @ stage \(stage.rawValue)")
                }
                process(appMessages: msgs, &out)
            }
            pumpQueue(&out)
            return out
        }
        for frame in reader.feed(bytes) {
            handle(frame, &out)
        }
        pumpQueue(&out)
        return out
    }

    /// Extract whole app records (`01 len16 type cxpId32 body`) from `appBuf`, keeping any trailing
    /// partial record buffered for the next read.
    private func drainAppMessages() -> [Connext.AppMessage] {
        var out: [Connext.AppMessage] = []
        var i = 0
        while i + 8 <= appBuf.count {
            guard appBuf[i] == Connext.appMarker else { i += 1; continue }
            let total = Int(appBuf[i + 1]) | (Int(appBuf[i + 2]) << 8)
            if total < 8 { i += 1; continue }
            if i + total > appBuf.count { break }   // record not fully arrived yet
            let type = appBuf[i + 3]
            let cxpId = UInt32(appBuf[i + 4]) | (UInt32(appBuf[i + 5]) << 8)
                | (UInt32(appBuf[i + 6]) << 16) | (UInt32(appBuf[i + 7]) << 24)
            let body = Array(appBuf[(i + 8)..<(i + total)])
            out.append(Connext.AppMessage(type: type, cxpId: cxpId, body: body))
            i += total
        }
        if i > 0 { appBuf.removeFirst(i) }
        return out
    }

    /// Call periodically (~0.2 s): retransmit an unacked frame, or nudge the queue.
    func tick() -> Output {
        var out = Output()
        if iap {
            // No transport retransmit over iAP (reliable EA stream). If the device hasn't answered our
            // hello after a second, re-send it once in case our first write raced the session opening.
            if !gotAnything, helloSent, stage == .helloed,
               Date().timeIntervalSince(lastSyncAt) > 1.5 {
                lastSyncAt = Date()
                enqueueHello()
                out.log.append("Connext: no reply yet — re-sending app-layer hello")
            }
            pumpQueue(&out)
            return out
        }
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
        if iap {
            // No framing, no stop-and-wait: flush every queued app record straight to the stream.
            while !queue.isEmpty { out.send += queue.removeFirst() }
            return
        }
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
        var dataIds: [UInt32] = []                 // sensor/data ids received this batch (>= 0x1000)
        for m in msgs {
            out.allMessages.append(m)              // capture every record verbatim (flight dump)
            if m.cxpId >= 0x1000 { dataIds.append(m.cxpId) }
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
                    out.attitude = att                 // always surface the decoded value for display
                    attitudeCount += 1
                    // Do NOT flip to .streaming on an early/stray sensor frame. Over iAP the device
                    // emits a leftover attitude frame BEFORE the handshake; jumping to .streaming here
                    // skips advertise/auth/provision (which gate on .helloed/.advertised/.authed), so the
                    // device waits for auth and then drops us. Only "stream" once requests have gone out.
                    if requestsSent {
                        if stage != .streaming { stage = .streaming; out.statusText = "Connext: streaming" }
                        out.streaming = true
                    }
                }
            case Connext.CxpId.pressureAlt:
                if let ft = Connext.decodePressureAltFeet(m.body) {
                    out.pressureAltFeet = ft
                    if requestsSent { out.streaming = true }
                }
            case Connext.CxpId.gpgga1Hz, Connext.CxpId.gprmc1Hz, Connext.CxpId.gpgsa1Hz,
                 Connext.CxpId.gpgga5Hz, Connext.CxpId.gprmc5Hz, Connext.CxpId.gpgsa5Hz:
                // Connext GPS is plain NMEA ASCII ("$GPGGA,…"); hand it to the shared NMEA parser.
                // 0x2001/0x2003/0x2005 are the 5 Hz variants of 0x2000/0x2002/0x2004 — identical sentences,
                // same parser. 0x2005 ($GPGSA) carries sats-in-use, 2D/3D fix and PDOP/HDOP/VDOP.
                if let s = String(bytes: m.body.filter { $0 >= 32 && $0 < 127 }, encoding: .ascii),
                   s.contains("$") { out.nmea.append(s) }
            case Connext.CxpId.adsbTraffic, Connext.CxpId.adsbTrafficUnfiltered:
                out.trafficBodies.append(m.body)
            case Connext.CxpId.adsbTrafficDetailed:
                out.detailBodies.append(m.body)
            case Connext.CxpId.fisbUplink:
                out.fisbBodies.append(m.body)
            case Connext.CxpId.pvt, Connext.CxpId.productMeta:
                // Subscribed to mirror Garmin Pilot, but not decoded: 0x2010 (PVT binary) only ever sent a
                // 2-byte control frame on the bench, and 0x1003 is a product/control metadata descriptor,
                // not aviation data. Kept explicit (rather than falling to default) to document intent.
                break
            default:
                break
            }
        }

        // Drive the handshake forward off milestones in what the device sent. Keyed on CONTENT so it
        // works for either message ordering the device uses (see docs/GDL39-Protocol.md §10.4.1).

        // Advertise our auth identity when the device sends its directory message (type 0x0c, cxpId 0 —
        // "I want auth user N"), NOT on the hello echo (type 0x02) or a stray sensor frame. Verified the
        // device sends this directory over iAP too (RX 0114000c…0400000002000000), so the same trigger
        // works on both transports.
        if stage == .helloed, msgs.contains(where: { $0.type == 0x0c && $0.cxpId == 0 }) {
            sawDeviceData = true
            enqueueAdvertise()
        }

        // PROVISION-BEFORE-CHALLENGE (verified live on fw 4.81): the device advertises auth (type 0x02,
        // cxpId 0, body starting 00 03 = it wants AUTH_RESPONSE/AUTH_USER) but withholds the cxp0002
        // challenge and loops. Sending our provisioning (directory echo + GRM_SALT E-blob) up front makes
        // it recognise the user and release the challenge. A challenge-first firmware skips this branch.
        if stage == .advertised, !provTried,
           msgs.contains(where: { $0.type == 0x02 && $0.cxpId == 0 && $0.body.count >= 2 && $0.body[0] == 0x00 && $0.body[1] == 0x03 }),
           !msgs.contains(where: { $0.cxpId == Connext.CxpId.authChallenge }) {
            provTried = true
            enqueueProvision()
            out.log.append("Connext: auth advertised without challenge — provisioning first to unlock it")
        }

        // After auth succeeds, the device sends its capability directory (cxpId 4 / the large cxpId-0
        // list). Provision then request streams — UNLESS we already provisioned above (a duplicate
        // provision desyncs the device and the stream request never goes out).
        if stage == .authed, msgs.contains(where: { $0.cxpId == 0x0004 || ($0.cxpId == 0 && $0.body.count > 100) }) {
            if !provTried { enqueueProvision() }
            stage = .provisioned
            out.log.append("Connext: provisioned — requesting streams")
        }
        if stage == .provisioned, !requestsSent {
            requestsSent = true
            enqueueRequests()
        }

        // Stop-and-wait receive-confirm: the device waits for an app-layer "I received these ids"
        // acknowledgement before sending the next sensor frame. Reply with one 0x04+cxpId32LE entry per
        // id we got (empty transport ACKs alone are NOT enough — the stream stalls after one frame).
        if !dataIds.isEmpty {
            var body: [UInt8] = []
            for id in dataIds {
                body += [0x04, UInt8(id & 0xFF), UInt8((id >> 8) & 0xFF), UInt8((id >> 16) & 0xFF), UInt8((id >> 24) & 0xFF)]
            }
            enqueue([Connext.AppMessage(type: 0x02, cxpId: 0, body: body)])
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
        // Batched request list, captured from the library for our stream set:
        // product, GPGGA, GPRMC, attitude 5Hz, pressure alt, traffic, FIS-B.
        //
        // This is the EXACT request the GDL 39 accepts and streams sensors from (verified in flight). The
        // only change vs the original is the last two entries: the old blob gave ADS-B traffic (0x3000) a
        // stray `00 01` flag (sensors use `00 00`) and left FIS-B (0x3010) truncated with no flag/mode
        // bytes at all, so the device never armed those two async streams. Both now follow the exact
        // 7-byte shape of the working sensor entries — `00 00 | cxpId(4 LE) | 01` — so traffic and FIS-B
        // are requested identically to the streams that already work. (Do NOT reformat the other entries:
        // the device rejects the whole request if this message's layout changes.)
        let body: [UInt8] = [
            0x01,
            0x00, 0x10, 0x00, 0x00,              // 0x1000 product
            // NOTE: build #105 added 0x1003/0x2005/0x2010 together and the GDL 39 streamed NOTHING
            // (all-or-nothing rejection, like the #100 reformat). We now re-add ONE at a time, verifying
            // on-wire. 0x2005 (GPGSA 5Hz) is under test here; 0x1003 and 0x2010 stay OUT until tested.
            0x00, 0x01, 0x20, 0x00, 0x00, 0x01,  // 0x2001 GPGGA 5Hz (was 0x2000 1Hz)
            0x00, 0x00, 0x03, 0x20, 0x00, 0x00, 0x01,  // 0x2003 GPRMC 5Hz (was 0x2002 1Hz)
            0x00, 0x00, 0x05, 0x20, 0x00, 0x00, 0x01,  // 0x2005 GPGSA 5Hz (sats-in-use + DOP) — VERIFIED #107 (streams 5Hz, decodes)
            0x00, 0x00, 0x01, 0x21, 0x00, 0x00, 0x01,  // 0x2101 attitude 10Hz (was 0x2100 5Hz; ingest decodes both)
            0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x01,  // 0x2200 pressure periodic
            0x00, 0x00, 0x00, 0x30, 0x00, 0x00, 0x01,  // 0x3000 traffic  (was 00 01 …, now 00 00 … like sensors)
            0x00, 0x00, 0x10, 0x30, 0x00, 0x00, 0x01]  // 0x3010 FIS-B   (was truncated 10 30 00 00; now a full entry)

        // 0x1001 pre-subscription, sent FIRST, exactly as FltPlan Go does (its separate first app record):
        //   body = 00 | 01 10 00 00 (0x1001 LE) | 01 0a   (receive-only subscribe, product/control family)
        // Byte-exact replay of a known-good client's message — not a guessed/fuzzed command. NOT required
        // for GPS/attitude/pressure/traffic (AeroPulse streamed all of those without ever sending it);
        // included only to mirror FltPlan Go in case it matters for FIS-B (0x3010), which can't be tested
        // on the bench (no ground-station uplink) — the in-air flight is the decider. ingest() ignores
        // 0x1001 (no case → default). FltPlan packs 0x1001 + the main list into one frame; enqueue()
        // concatenates in array order, reproducing that.
        let productStatus = Connext.AppMessage(type: 0x02, cxpId: 0,
                                               body: [0x00, 0x01, 0x10, 0x00, 0x00, 0x01, 0x0a])

        // Detailed traffic (0x20000102): byte-exact replay of Garmin Pilot's own iAP subscribe message
        // (type 0x02, cxpId 0, body `00 | 02 01 00 20 | 01 | e1` — mode 01 = subscribe; GP uses 00 to
        // cancel). This is the record carrying squawk / N/S+E/W velocity / vertical speed / geometric
        // altitude. iAP ONLY — the plain RFCOMM serial surface never streams it. Sent as its OWN message
        // (not merged into the sensor list above) so it can't disturb the verified sensor request; if a
        // future firmware ever rejects it, streaming of the main list is unaffected. Flight-verify that
        // detailBodies populate; remove this one line to revert.
        let trafficDetailSub = Connext.AppMessage(type: 0x02, cxpId: 0,
                                                  body: [0x00, 0x02, 0x01, 0x00, 0x20, 0x01, 0xe1])
        enqueue([productStatus,
                 Connext.AppMessage(type: 0x02, cxpId: 0, body: body),
                 trafficDetailSub])
    }

    // MARK: helpers

    /// Unsigned "a >= b" on the 8-bit sequence ring (within a half-window).
    private func seqGE(_ a: UInt8, _ b: UInt8) -> Bool { UInt8(a &- b) < 0x80 }

    private func hex<S: Sequence>(_ b: S) -> String where S.Element == UInt8 {
        b.map { String(format: "%02X", $0) }.joined()
    }
}
