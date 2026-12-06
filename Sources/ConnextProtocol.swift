import Foundation

/// Garmin **Connext** protocol for the GDL 39 (the `com.garmin.connext` iAP channel) — the channel
/// that carries **attitude/AHRS**, GPS, pressure altitude, traffic and FIS‑B.
///
/// This is Foundation‑only so it can be unit‑tested on the CI runner (see tools/selftest). It was
/// reverse‑engineered by emulating Garmin's own `libDCI_CONNEXT.so` and driving a real GDL 39 3D;
/// every constant here was verified live. See docs/GDL39-Bonding-ECDH-notes.md for the derivation.
///
/// Layering (low → high):
///   transport  C0 01 | len16 | type | flags | seq | hdrCk | payload | ck   (SYNC / DATA / ACK, ARQ)
///   app        01 | len16 | type | cxpId32 | body                           (concatenated per frame)
///   messages   attitude (0x2100), pressure altitude (0x2200), product (0x1000), GPS, traffic …
///
/// Auth is an app‑layer MD5 challenge/response: the device sends CXP_ID_AUTH_CHALLENGE (0x2) with a
/// 16‑byte nonce; the client replies CXP_ID_AUTH_RESPONSE (0x3) = MD5(token[48] ‖ challenge[16]).
enum Connext {

    // MARK: - CxpId message types (16‑bit ids from the library's CxpIdType enum)

    enum CxpId {
        static let authUser: UInt32      = 0x0001
        static let authChallenge: UInt32 = 0x0002
        static let authResponse: UInt32  = 0x0003
        static let product: UInt32       = 0x1000
        static let gpgga1Hz: UInt32      = 0x2000
        static let gprmc1Hz: UInt32      = 0x2002
        static let gpgga5Hz: UInt32      = 0x2001   // same $GPGGA as 0x2000, 5 Hz variant
        static let gprmc5Hz: UInt32      = 0x2003   // same $GPRMC as 0x2002, 5 Hz variant
        static let gpgsa1Hz: UInt32      = 0x2004
        static let gpgsa5Hz: UInt32      = 0x2005   // $GPGSA 5 Hz variant (sats-in-use, 2D/3D fix, DOP)
        static let pvt: UInt32           = 0x2010   // position/velocity/time (binary; Garmin Pilot subscribes)
        static let productMeta: UInt32   = 0x1003   // product/control metadata (supported-msgs descriptor + ack)
        static let attitude5Hz: UInt32   = 0x2100
        static let attitude10Hz: UInt32  = 0x2101
        static let attitudeSource: UInt32 = 0x2110
        static let pressureAlt: UInt32   = 0x2200
        static let baro: UInt32          = 0x2201
        static let adsbTraffic: UInt32   = 0x3000
        static let adsbTrafficUnfiltered: UInt32 = 0x3001
        static let fisbUplink: UInt32    = 0x3010
        // Detailed traffic target (Garmin's modern 32-bit ICD id, one target per record). Carries the
        // fields the compact 0x3000 report omits: Mode-3/A squawk, N/S & E/W velocity, vertical speed,
        // geometric altitude. Garmin Pilot subscribes this over iAP; so can we (iOS is iAP too). It is
        // NOT available on the plain RFCOMM serial channel — that surface only streams the compact 0x3000.
        static let adsbTrafficDetailed: UInt32 = 0x20000102
    }

    /// Reference catalog of GDL 39 / Connext cxpIds found in the Garmin Pilot APK (`com.digcy.gdl39.*`
    /// handlers / `CXP_ID_*` names) but NOT used by this client. **Documentation only.** Do NOT add any
    /// of these to a stream request or `ingest()` until its numeric id is confirmed (APK decompile or a
    /// live capture) AND verified on-wire ONE AT A TIME — the GDL 39 rejects the entire request if it
    /// dislikes a single entry (see the build #105 regression). `nil` = id not yet reverse-engineered
    /// (the APK's `CXP_ID_*` enum is alphabetical with no id↔value table in strings, and no decompiler
    /// was available to read the enum initializers).
    enum CxpIdReference {
        // Receive streams, GDL 39-applicable (each backed by a com.digcy.gdl39.data.*Dispatcher):
        static let batteryStatus: UInt32?          = nil  // CXP_ID_BATTERY_STATUS — GDL 39 3D battery level
        static let grndStationUplinkCount: UInt32? = nil  // CXP_ID_GRND_STATION_UPLINK_CNT_PERIOD_0DOT2HZ — FIS-B uplink counter @0.2 Hz (best in-air FIS-B reception-health signal)
        static let grndUplinkLogPriority1: UInt32? = nil  // CXP_ID_GRND_UPLINK_LOG_PRIORITY_1 — raw UAT uplink log (high priority)
        static let grndUplinkLogPriority2: UInt32? = nil  // CXP_ID_GRND_UPLINK_LOG_PRIORITY_2
        static let grndUplinkLogPriority3: UInt32? = nil  // CXP_ID_GRND_UPLINK_LOG_PRIORITY_3
        static let uatGrndUplinkLog1Hz: UInt32?    = nil  // CXP_ID_UAT_GRND_UPLINK_LOG_1HZ — raw UAT frames @1 Hz
        static let systemCurrentDateTime: UInt32?  = nil  // CXP_ID_SYSTEM_CURRENT_DATE_TIME — device clock
        static let pressureSensorStatus: UInt32?   = nil  // CXP_ID_PRESSURE_SENSOR_STATUS
        static let connectivityInfo: UInt32?       = nil  // CXP_ID_CONNECTIVITY_INFO
        static let deviceLog: UInt32?              = nil  // CXP_ID_DEVICE_LOG
        // Commands (device WRITES) — kept as comments on purpose so they can't be wired to a request.
        // Observation-only; never send without explicit per-command sign-off + SDK-exact bytes.
        //   CXP_ID_AHRS_ZERO_ATTITUDE              — "Reset pitch/roll"
        //   CXP_ID_AHRS_SET_HEADING_CALIBRATION
        //   CXP_ID_ENABLE_DISABLE_PRESSURE_SENSOR
        //   CXP_ID_CLEAR_DEVICE_LOG
        //   CXP_ID_REBOOT_UNIT_CMD                 — reboot (capture candidate: 32-bit ICD id 0x20001103, UNVERIFIED)
        // FIS-B products are NOT device streams — Garmin Pilot decodes the 0x3010 UAT uplink locally via
        // libDCI_FISBIG.so: CXP_ID_ENHANCED_FISB_{METAR_SPECI, GRAPHICAL_METAR_SPECI, TAF_AMEND, SIGMET,
        // AIRMET, PIREP, NOTAM, SUA_STATUS, WINDS_TEMPS_ALOFT, CONUS_NEXRAD, REGIONAL_NEXRAD}.
    }

    /// CxpModeType: how a message is requested.
    enum Mode: UInt32 { case off = 0, periodic = 1, request = 2, continuous = 3 }

    // MARK: - Transport framing (ARQ layer)

    enum FrameType: UInt8 { case data = 0x02, sync = 0x03 }

    struct Frame: Equatable {
        var type: FrameType
        var flags: UInt8        // cumulative ACK: next sequence number the sender expects
        var seq: UInt8          // this frame's sequence number
        var payload: [UInt8]
    }

    static let magic0: UInt8 = 0xC0
    static let magic1: UInt8 = 0x01

    /// Two's‑complement checksum (sum of bytes negated, mod 256) — the GDL 39's header and payload checks.
    static func checksum<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        UInt8((256 - (bytes.reduce(0) { ($0 + Int($1)) & 0xFF })) & 0xFF)
    }

    /// Serialize one transport frame: `C0 01 len16LE type flags seq hdrCk payload ck`.
    static func encodeFrame(_ f: Frame) -> [UInt8] {
        let total = 8 + f.payload.count + 1        // 8‑byte header incl. hdrCk, payload, 1‑byte ck
        var hdr: [UInt8] = [magic0, magic1,
                            UInt8(total & 0xFF), UInt8((total >> 8) & 0xFF),
                            f.type.rawValue, f.flags, f.seq]
        hdr.append(checksum(hdr))                   // hdrCk over the 7 header bytes
        var out = hdr + f.payload
        out.append(checksum(f.payload))             // ck over the payload
        return out
    }

    /// Incremental transport de‑framer. Call `feed` with whatever arrives from the stream; it returns
    /// whole, checksum‑valid frames and keeps any partial frame buffered.
    struct FrameReader {
        private var buf: [UInt8] = []

        mutating func feed(_ bytes: [UInt8]) -> [Frame] {
            buf += bytes
            var out: [Frame] = []
            while true {
                // find the C0 01 magic
                while buf.count >= 2 && !(buf[0] == magic0 && buf[1] == magic1) { buf.removeFirst() }
                guard buf.count >= 8 else { break }
                let total = Int(buf[2]) | (Int(buf[3]) << 8)
                guard total >= 9, total <= 4096 else { buf.removeFirst(); continue }
                guard buf.count >= total else { break }         // wait for the rest
                let frame = Array(buf[0..<total])
                buf.removeFirst(total)
                if let f = Self.parse(frame) { out.append(f) }
            }
            return out
        }

        static func parse(_ b: [UInt8]) -> Frame? {
            guard b.count >= 9, b[0] == magic0, b[1] == magic1 else { return nil }
            let total = Int(b[2]) | (Int(b[3]) << 8)
            guard total == b.count else { return nil }
            guard b[7] == checksum(b[0..<7]) else { return nil }        // header checksum
            let payload = Array(b[8..<(b.count - 1)])
            guard b[b.count - 1] == checksum(payload) else { return nil }   // payload checksum
            guard let t = FrameType(rawValue: b[4]) else { return nil }
            return Frame(type: t, flags: b[5], seq: b[6], payload: payload)
        }
    }

    // MARK: - App message framing (within a DATA frame payload)

    struct AppMessage: Equatable {
        var type: UInt8          // 0x0c = data message, 0x02 = control/hello/request
        var cxpId: UInt32
        var body: [UInt8]
    }

    static let appMarker: UInt8 = 0x01

    /// Build one app message: `01 len16LE type cxpId32LE body`. `len` is the whole record length.
    static func encodeApp(_ m: AppMessage) -> [UInt8] {
        let total = 8 + m.body.count
        var out: [UInt8] = [appMarker,
                            UInt8(total & 0xFF), UInt8((total >> 8) & 0xFF),
                            m.type,
                            UInt8(m.cxpId & 0xFF), UInt8((m.cxpId >> 8) & 0xFF),
                            UInt8((m.cxpId >> 16) & 0xFF), UInt8((m.cxpId >> 24) & 0xFF)]
        out += m.body
        return out
    }

    /// Split a DATA frame payload into its concatenated app messages.
    static func splitApp(_ payload: [UInt8]) -> [AppMessage] {
        var out: [AppMessage] = []
        var i = 0
        while i + 8 <= payload.count {
            guard payload[i] == appMarker else { i += 1; continue }
            let total = Int(payload[i + 1]) | (Int(payload[i + 2]) << 8)
            guard total >= 8, i + total <= payload.count else { break }
            let type = payload[i + 3]
            let cxpId = UInt32(payload[i + 4]) | (UInt32(payload[i + 5]) << 8)
                | (UInt32(payload[i + 6]) << 16) | (UInt32(payload[i + 7]) << 24)
            let body = Array(payload[(i + 8)..<(i + total)])
            out.append(AppMessage(type: type, cxpId: cxpId, body: body))
            i += total
        }
        return out
    }

    // MARK: - Auth

    /// AUTH_RESPONSE = MD5(token ‖ challenge). Verified live: the on‑wire response equals this exactly.
    static func authResponse(token: [UInt8], challenge: [UInt8]) -> [UInt8] {
        MD5.digest(token + challenge)
    }

    // MARK: - Decoded sensor messages

    /// `ConnextMessageAHRS` (CXP_ID_ATTITUDE_OUT_5HZ 0x2100 / 10HZ 0x2101), 16 bytes, little‑endian.
    /// Field order and scale factors taken from the decompiled Java and verified against live frames.
    struct Attitude: Equatable {
        var stage: UInt8            // AHRS convergence stage
        var stagePercent: UInt8     // 0…100 (100 = fully converged)
        var status: UInt16          // validity/status bitfield
        var headingDeg: Double      // track angle / heading
        var pitchDeg: Double
        var rollDeg: Double
        var lateralAccel: Double    // body lateral acceleration (device units ×0.01)
        var normalAccel: Double     // body normal acceleration
        var turnRateDegPerSec: Double

        // status bits
        var trackValid: Bool  { status & 0x0001 != 0 }
        var pitchValid: Bool  { status & 0x0002 != 0 }
        var rollValid: Bool   { status & 0x0004 != 0 }
        var turnRateValid: Bool { status & 0x0020 != 0 }
        var hardwareFail: Bool { status & 0x0040 != 0 }
        var noGPS: Bool       { status & 0x0100 != 0 }
        var magneticHeading: Bool { status & 0x1000 != 0 }
        var trueTrack: Bool   { status & 0x0800 != 0 }
    }

    /// i16 → radians, from RADIAN_TO_S16_SCALE_FACTOR (double) in ConnextMessageAHRS.
    static let radianPerCount = 9.587379924285257e-05
    static let turnRatePerCount: Double = 1.0 / 1024.0     // TURN_RATE_SCALE_FACTOR (0x3A800000)
    static let accelPerCount = 0.009999999776482582        // ACCELERATION_SCALE_FACTOR (0x3C25EC8A)
    private static let radToDeg = 180.0 / Double.pi

    static func decodeAttitude(_ body: [UInt8]) -> Attitude? {
        guard body.count >= 16 else { return nil }
        func i16(_ o: Int) -> Int16 { Int16(bitPattern: UInt16(body[o]) | (UInt16(body[o + 1]) << 8)) }
        func u16(_ o: Int) -> UInt16 { UInt16(body[o]) | (UInt16(body[o + 1]) << 8) }
        return Attitude(
            stage: body[0],
            stagePercent: body[1],
            status: u16(2),
            headingDeg: Double(i16(4)) * radianPerCount * radToDeg,
            pitchDeg: Double(i16(6)) * radianPerCount * radToDeg,
            rollDeg: Double(i16(8)) * radianPerCount * radToDeg,
            lateralAccel: Double(i16(10)) * accelPerCount,
            normalAccel: Double(i16(12)) * accelPerCount,
            turnRateDegPerSec: Double(i16(14)) * turnRatePerCount)
    }

    /// CXP_ID_PRESSURE_ALT (0x2200): a single little‑endian float32, feet.
    static func decodePressureAltFeet(_ body: [UInt8]) -> Float? {
        guard body.count >= 4 else { return nil }
        let bits = UInt32(body[0]) | (UInt32(body[1]) << 8) | (UInt32(body[2]) << 16) | (UInt32(body[3]) << 24)
        return Float(bitPattern: bits)
    }

    // MARK: - Traffic (0x3000 filtered / 0x3001 unfiltered)

    /// One ADS‑B / TIS‑B / ADS‑R target decoded from a Connext traffic report.
    /// Fields marked (unverified) are not yet reverse‑engineered — see `decodeTraffic`.
    struct TrafficTarget: Equatable {
        var icaoAddress: UInt32      // 24‑bit participant address
        var latitudeDeg: Double
        var longitudeDeg: Double
        var pressureAltFeet: Int     // GDL‑90 style: count·25 − 1000
        var callsign: String         // flight id / tail (may be empty when not yet received)
        var status: UInt8            // rel0 flags (alert / airborne — layout unverified)
        var groundSpeedKt: Int?      // rel13 | (rel14 & 0x0F)<<8 (knots; nil when 0xFFF "no data")
        var trackDeg: Double         // rel16 · 360/256
        var emitterCategory: UInt8   // rel17
    }

    /// Detailed traffic target from cxpId `adsbTrafficDetailed` (0x20000102), available over iAP only.
    /// Superset of `TrafficTarget`: adds squawk, the N/S & E/W velocity components, vertical speed and
    /// geometric altitude. Validated byte‑exact against Garmin Pilot (N1989F/A1897C: N/S 157, E/W 517,
    /// VV −1408 fpm, squawk "0563"; N569FL, EJA252/SWA2467/EJA306 also match).
    struct DetailedTarget: Equatable {
        var icaoAddress: UInt32
        var latitudeDeg: Double
        var longitudeDeg: Double
        var pressureAltFeet: Float
        var geoAltFeet: Float
        var nsVelocityKt: Float       // +north
        var ewVelocityKt: Float       // +east
        var verticalSpeedFPM: Float   // +up
        var squawk: String            // Mode‑3/A, 4 ASCII digits (e.g. "0563"/"1200")
        var callsign: String
        var groundSpeedKt: Double {
            let ns = Double(nsVelocityKt), ew = Double(ewVelocityKt)
            return (ns * ns + ew * ew).squareRoot()
        }
        var trackDeg: Double {
            let t = atan2(Double(ewVelocityKt), Double(nsVelocityKt)) * 180.0 / .pi
            return t < 0 ? t + 360 : t
        }
    }

    /// Degrees per count for the 24‑bit signed lat/lon fields.
    /// Calibrated live against the GDL 39's own ownship field vs. a simultaneous `$GPGGA`
    /// (35055 counts ↔ N43.0984°, −60048 ↔ W73.8241°) — matches latitude and longitude to
    /// 5 significant figures. Equivalent to 180/2²³ rad per count (same RADIAN_TO_Sxx family
    /// as the AHRS scale factors). Cross‑checked kinematically: a decoded FedEx target traced a
    /// straight FL360 track at 409 kt / 233°.
    static let trafficDegPerCount = 0.00122913

    /// Connext traffic report = ownship block + `count` byte (offset 31) + `count` × 27‑byte target
    /// blocks starting at offset 32. Target block (rel offsets): rel0 status/flags, rel1‑3 ICAO
    /// address (24‑bit LE), rel4‑6 latitude (s24 LE × `trafficDegPerCount`), rel7‑9 longitude (same),
    /// rel10‑11 pressure altitude (12‑bit: rel10 | (rel11 & 0x0F)<<8, then ·25 − 1000 ft),
    /// rel18‑25 callsign (8 ASCII). rel12 and rel13‑17 (velocity / vertical speed / geometric
    /// altitude) and the per‑target source bit (ADS‑B vs TIS‑B vs ADS‑R) are **not yet decoded**.
    static func decodeTraffic(_ body: [UInt8]) -> [TrafficTarget] {
        guard body.count >= 32 else { return [] }
        let count = Int(body[31])
        var out: [TrafficTarget] = []
        out.reserveCapacity(count)
        func s24(_ o: Int) -> Int {
            var v = Int(body[o]) | (Int(body[o + 1]) << 8) | (Int(body[o + 2]) << 16)
            if v >= 0x800000 { v -= 0x1000000 }
            return v
        }
        for k in 0..<count {
            let b = 32 + 27 * k
            guard b + 27 <= body.count else { break }
            let addr = UInt32(body[b + 1]) | (UInt32(body[b + 2]) << 8) | (UInt32(body[b + 3]) << 16)
            let altCount = Int(body[b + 10]) | ((Int(body[b + 11]) & 0x0F) << 8)
            let csBytes = body[(b + 18)..<(b + 26)].filter { $0 >= 0x20 && $0 < 0x7F }
            let callsign = String(decoding: csBytes, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            // GDL‑90 style velocity packing (validated against the detailed iAP record and Garmin Pilot:
            // A3370B hvel 383 == detailed GS 383 exactly; track within ~3° on three aircraft).
            let hvel = Int(body[b + 13]) | ((Int(body[b + 14]) & 0x0F) << 8)
            out.append(TrafficTarget(
                icaoAddress: addr,
                latitudeDeg: Double(s24(b + 4)) * trafficDegPerCount,
                longitudeDeg: Double(s24(b + 7)) * trafficDegPerCount,
                pressureAltFeet: altCount * 25 - 1000,
                callsign: callsign,
                status: body[b],
                groundSpeedKt: hvel == 0xFFF ? nil : hvel,
                trackDeg: Double(body[b + 16]) * 360.0 / 256.0,
                emitterCategory: body[b + 17]))
        }
        return out
    }

    /// Decode one detailed traffic record (cxpId `adsbTrafficDetailed`, 0x20000102). One target per body.
    /// Body offsets: [0:4] sub‑header, [4:8] ICAO address u32 LE (type in high byte), [8:16] f64 latitude
    /// (radians), [16:24] f64 longitude (radians), [24:28] f32 pressure alt (ft), [28:32] f32 geo alt
    /// (ft), [32:36] f32 N/S velocity (kt), [36:40] f32 E/W velocity (kt), [40:44] f32 vertical speed
    /// (fpm), [78:86] squawk (8 ASCII), [86:94] callsign (8 ASCII).
    static func decodeTrafficDetailed(_ body: [UInt8]) -> DetailedTarget? {
        guard body.count >= 44 else { return nil }
        func f32(_ o: Int) -> Float {
            let bits = UInt32(body[o]) | (UInt32(body[o+1]) << 8) | (UInt32(body[o+2]) << 16) | (UInt32(body[o+3]) << 24)
            return Float(bitPattern: bits)
        }
        func f64(_ o: Int) -> Double {
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(body[o + i]) << (8 * i) }
            return Double(bitPattern: v)
        }
        func ascii(_ o: Int, _ n: Int) -> String {
            guard o + n <= body.count else { return "" }
            let bytes = body[o..<(o + n)].filter { $0 >= 0x20 && $0 < 0x7F }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        let addr = (UInt32(body[4]) | (UInt32(body[5]) << 8) | (UInt32(body[6]) << 16) | (UInt32(body[7]) << 24)) & 0xFFFFFF
        return DetailedTarget(
            icaoAddress: addr,
            latitudeDeg: f64(8) * 180.0 / .pi,
            longitudeDeg: f64(16) * 180.0 / .pi,
            pressureAltFeet: f32(24), geoAltFeet: f32(28),
            nsVelocityKt: f32(32), ewVelocityKt: f32(36), verticalSpeedFPM: f32(40),
            squawk: ascii(78, 8), callsign: ascii(86, 8))
    }
}

// MARK: - MD5 (pure Swift, so the protocol stays dependency‑free and unit‑testable)

enum MD5 {
    static func digest(_ message: [UInt8]) -> [UInt8] {
        let s: [UInt32] = [7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
                           5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
                           4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
                           6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21]
        let K: [UInt32] = (0..<64).map { UInt32(truncatingIfNeeded: Int64(floor(abs(sin(Double($0 + 1))) * 4294967296.0))) }
        var a0: UInt32 = 0x67452301, b0: UInt32 = 0xefcdab89, c0: UInt32 = 0x98badcfe, d0: UInt32 = 0x10325476

        var msg = message
        let bitLen = UInt64(message.count) &* 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for i in 0..<8 { msg.append(UInt8((bitLen >> (8 * UInt64(i))) & 0xFF)) }

        func rotl(_ x: UInt32, _ c: UInt32) -> UInt32 { (x << c) | (x >> (32 - c)) }

        for chunk in stride(from: 0, to: msg.count, by: 64) {
            var M = [UInt32](repeating: 0, count: 16)
            for j in 0..<16 {
                let o = chunk + j * 4
                M[j] = UInt32(msg[o]) | (UInt32(msg[o + 1]) << 8) | (UInt32(msg[o + 2]) << 16) | (UInt32(msg[o + 3]) << 24)
            }
            var A = a0, B = b0, C = c0, D = d0
            for i in 0..<64 {
                var F: UInt32, g: Int
                switch i {
                case 0..<16:  F = (B & C) | (~B & D);        g = i
                case 16..<32: F = (D & B) | (~D & C);        g = (5 * i + 1) % 16
                case 32..<48: F = B ^ C ^ D;                 g = (3 * i + 5) % 16
                default:      F = C ^ (B | ~D);              g = (7 * i) % 16
                }
                F = F &+ A &+ K[i] &+ M[g]
                A = D; D = C; C = B
                B = B &+ rotl(F, s[i])
            }
            a0 = a0 &+ A; b0 = b0 &+ B; c0 = c0 &+ C; d0 = d0 &+ D
        }
        var out: [UInt8] = []
        for v in [a0, b0, c0, d0] { for i in 0..<4 { out.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) } }
        return out
    }
}
