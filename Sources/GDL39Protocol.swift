import Foundation

/// GDL 39 Bluetooth protocol (Garmin framing over iAP/RFCOMM), per the community
/// reverse-engineering notes at github.com/daedalus/gdl39. Foundation-only so it can be unit-tested.
enum GDL39 {
    /// Garmin's current third-party protocol (declared by FltPlan Go and Garmin Pilot; the only one
    /// GDL 39 firmware 4.81 offers to iOS).
    static let connext = "com.garmin.connext"
    /// Older GDL 39 session protocols (community-documented; Garmin Pilot still declares them).
    static let protocols = ["com.garmin.gdl39_a", "com.garmin.gdl39_b", "com.garmin.gdl39_c", "com.garmin.gdl39_d"]
    /// Everything declared in project.yml.
    static let declaredProtocols = [connext] + protocols

    /// Best protocol to open a session on, from what the accessory offers.
    static func sessionProtocol(_ offered: [String]) -> String? {
        if offered.contains(connext) { return connext }
        return protocols.first(where: offered.contains)
    }

    static let DLE: UInt8 = 0x10
    static let ETX: UInt8 = 0x03
    static let identityText = Array("Abcdef Ghijk".utf8)

    struct Packet: Equatable {
        let id: UInt8
        let ext: UInt16      // only meaningful when id == 0
        let payload: [UInt8]
        var bigLength = false    // length width the frame actually used (not part of equality)
        var key: String { id == 0 ? "0_\(ext)" : "\(id)_" }
        static func == (a: Packet, b: Packet) -> Bool { a.id == b.id && a.ext == b.ext && a.payload == b.payload }
    }

    // MARK: Framing

    static func encode(id: UInt8, ext: UInt16 = 0, payload: [UInt8], bigLength: Bool) -> [UInt8] {
        var a: [UInt8] = [id]
        let len = payload.count + (id == 0 ? 2 : 0)
        a.append(UInt8(len & 0xFF))
        if bigLength { a.append(UInt8((len >> 8) & 0xFF)) }
        if id == 0 { a.append(UInt8(ext & 0xFF)); a.append(UInt8(ext >> 8)) }
        a += payload
        let sum = a.reduce(0) { ($0 + Int($1)) & 0xFF }
        a.append(UInt8((256 - sum) & 0xFF))
        var out: [UInt8] = [DLE]
        for b in a {
            out.append(b)
            if b == DLE { out.append(DLE) }
        }
        out += [DLE, ETX]
        return out
    }

    /// Incremental decoder (DLE-stuffed frames).
    struct Decoder {
        private var state = 0
        private var body: [UInt8] = []

        mutating func feed(_ bytes: [UInt8], bigLength: Bool) -> [Packet] {
            var out: [Packet] = []
            for c in bytes {
                switch state {
                case 0:
                    if c == DLE { state = 1; body = [] }
                case 1:
                    if c == DLE { state = 2 } else { body.append(c) }
                case 2:
                    if c == DLE { body.append(DLE); state = 1 }          // stuffed 0x10
                    else if c == ETX {
                        if let p = Self.parse(body, bigLength: bigLength) { out.append(p) }
                        state = 0; body = []
                    } else {                                             // lost sync: new frame starts here
                        body = [c]; state = 1
                    }
                default:
                    state = 0
                }
            }
            return out
        }

        /// Parses a frame body, preferring the expected length width but falling back to the other one.
        /// The GDL 39 switches to 2-byte lengths before the host does (its acks of the packet-size
        /// finalize arrive in the new format), and a session restart arrives in whichever format
        /// the device is using, so we accept whichever width is self-consistent.
        static func parse(_ b: [UInt8], bigLength: Bool) -> Packet? {
            if let p = parseExact(b, bigLength: bigLength) { return p }
            return parseExact(b, bigLength: !bigLength)
        }

        /// Strict parse: the declared length must account for every byte between header and checksum.
        static func parseExact(_ b: [UInt8], bigLength: Bool) -> Packet? {
            let hdr = bigLength ? 3 : 2
            guard b.count >= hdr + 1 else { return nil }
            let n = Int(b[1]) | (bigLength ? Int(b[2]) << 8 : 0)
            guard hdr + n + 1 == b.count else { return nil }
            if b[0] == 0 && n < 2 { return nil }
            return parseLoose(b, bigLength: bigLength)
        }

        static func parseLoose(_ b: [UInt8], bigLength: Bool) -> Packet? {
            guard b.count >= 3 else { return nil }   // id, len, checksum
            let id = b[0]
            var start: Int
            var ext: UInt16 = 0
            // body layout: id, len (1 or 2 bytes), [ext lo, ext hi if id == 0], payload, checksum
            if id == 0 {
                if bigLength {
                    guard b.count >= 6 else { return nil }
                    ext = UInt16(b[3]) | (UInt16(b[4]) << 8); start = 5
                } else {
                    guard b.count >= 5 else { return nil }
                    ext = UInt16(b[2]) | (UInt16(b[3]) << 8); start = 4
                }
            } else {
                start = bigLength ? 3 : 2
            }
            // last byte is the checksum
            guard b.count - 1 >= start else { return nil }
            return Packet(id: id, ext: ext, payload: Array(b[start..<(b.count - 1)]), bigLength: bigLength)
        }
    }

    // MARK: Messages

    static func ackPayload(for p: Packet) -> [UInt8] {
        p.id == 0 ? [0, 0, UInt8(p.ext & 0xFF), UInt8(p.ext >> 8)] : [p.id, 0]
    }

    /// Packets the host acknowledges.
    static let ackKeys: Set<String> = ["255_", "10_", "253_", "249_", "0_305", "0_32", "0_33", "0_34", "0_309"]

    static let identityPayload: [UInt8] = [0x42, 0x00, 0x13, 0x00] + identityText + [0x00]

    /// File request ("00 00 CE 02 00 00 <type> 00..." + path).
    static func fileRequest(type: UInt8, path: String) -> [UInt8] {
        [0x00, 0x00, 0xCE, 0x02, 0x00, 0x00, type, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00] + Array(path.utf8)
    }

    static let packetSizeFinalizeRaw: [UInt8] = [0x10, 0x0A, 0x02, 0x00, 0x3A, 0x00, 0xBA, 0x10, 0x03]

    /// Handshake response (packet 0,34).
    static func handshake(remoteVersion: [UInt8], traffic dt: [UInt8], remoteID: [UInt8], p305: [UInt8]) -> [UInt8]? {
        guard remoteVersion.count >= 4, dt.count >= 29, remoteID.count >= 4, p305.count >= 4 else { return nil }
        let base: [UInt8] = Array(remoteVersion[2...3]) + [dt[24], dt[25], dt[22], dt[23], dt[26], dt[28]]
            + Array(remoteID[0...3]) + Array(remoteVersion[0...1]) + Array(p305[2...3])
        guard let bf = ReducedBlowfish(key: base, rounds: 16) else { return nil }
        var text = identityText
        while text.count < 56 { text.append(165) }
        var cipher: [UInt8] = []
        for i in stride(from: 0, to: 56, by: 8) {
            let block = Array(text[i..<(i + 8)].reversed())
            cipher += bf.encrypt(block).reversed()
        }
        guard let bf2 = ReducedBlowfish(key: cipher, rounds: 11) else { return nil }
        let key1: [UInt8] = [90, 107, 15, 126, 0xCB, 50, 85, 0xAA]
        return Array(bf2.encrypt(Array(key1.reversed())).reversed())
    }

    // MARK: Decompression (zlib streams start 78 5E)

    static func inflate(_ data: [UInt8]) -> [UInt8]? {
        guard data.count > 6, data[0] == 0x78 else { return nil }
        let raw = Data(data.dropFirst(2))
        if let out = try? (raw as NSData).decompressed(using: .zlib) { return [UInt8](out as Data) }
        if let out = try? (Data(raw.dropLast(4)) as NSData).decompressed(using: .zlib) { return [UInt8](out as Data) }
        return nil
    }

    // MARK: Binary reader

    struct Reader {
        let b: [UInt8]
        var i = 0
        init(_ b: [UInt8]) { self.b = b }
        var remaining: Int { b.count - i }
        mutating func u8() -> UInt8? { guard remaining >= 1 else { return nil }; defer { i += 1 }; return b[i] }
        mutating func u16() -> UInt16? {
            guard remaining >= 2 else { return nil }; defer { i += 2 }
            return UInt16(b[i]) | UInt16(b[i + 1]) << 8
        }
        mutating func u32() -> UInt32? {
            guard remaining >= 4 else { return nil }; defer { i += 4 }
            return UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
        }
        mutating func f32() -> Float? { u32().map { Float(bitPattern: $0) } }
        mutating func f64() -> Double? {
            guard remaining >= 8 else { return nil }
            var v: UInt64 = 0
            for k in 0..<8 { v |= UInt64(b[i + k]) << (8 * UInt64(k)) }
            i += 8
            return Double(bitPattern: v)
        }
        mutating func str(_ n: Int) -> String? {
            guard remaining >= n else { return nil }; defer { i += n }
            return String(bytes: b[i..<(i + n)].filter { $0 >= 32 && $0 < 127 }, encoding: .ascii)?
                .trimmingCharacters(in: .whitespaces)
        }
        mutating func skip(_ n: Int) -> Bool { guard remaining >= n else { return false }; i += n; return true }
    }

    // MARK: Traffic (/RAM/TRAFFIC_STATE)

    struct Ownship {
        var lat = 0.0, lon = 0.0           // degrees
        var groundSpeed: Float = 0, track: Float = 0, heading: Float = 0
        var pressureAlt: Float = 0, geoAlt: Float = 0
        var callsign = ""
    }

    struct Target: Identifiable, Hashable {
        let id: UInt32
        let address: UInt32
        let lat: Double, lon: Double       // degrees
        let pressureAlt: Float, geoAlt: Float, relativeAlt: Float
        let track: Float, groundSpeed: Float, verticalSpeed: Float
        let distanceNM: Float
        let isTISB: Bool
        let airborne: Bool
        let alert: UInt8
        let emitterCategory: UInt8
        let callsign: String
        let stateAge: Float
        var squawk: String = ""        // Mode-3/A, from the detailed iAP record (0x20000102) when present
        var hasDetail: Bool = false    // true once enriched by a detailed-traffic record
    }

    struct Traffic {
        var timeBytes: [UInt8] = []        // first 30 bytes (used by the handshake)
        var ownship = Ownship()
        var targets: [Target] = []
    }

    static func parseTraffic(_ t: [UInt8]) -> Traffic? {
        var r = Reader(t)
        var out = Traffic()
        out.timeBytes = Array(t.prefix(30))
        // header (30 bytes)
        guard r.skip(30) else { return nil }
        // ownship
        guard let lat = r.f64(), let lon = r.f64(), let spd = r.f32(), let trk = r.f32(), let hdg = r.f32(),
              let palt = r.f32(), let galt = r.f32() else { return out }
        _ = r.f32(); _ = r.f32(); _ = r.f32(); _ = r.f32()       // ac len, wid, hfom, crab
        _ = r.u32(); _ = r.u8()                                  // addr, unk
        let call = r.str(8) ?? ""
        _ = r.str(8)                                             // flight id
        _ = r.u8(); _ = r.u8(); _ = r.u8(); _ = r.u32(); _ = r.u8(); _ = r.u8()
        out.ownship = Ownship(lat: lat * 180 / .pi, lon: lon * 180 / .pi, groundSpeed: spd, track: trk,
                              heading: hdg, pressureAlt: palt, geoAlt: galt, callsign: call)
        guard r.remaining >= 4, let _ = r.u32() else { return out }   // target count
        while r.remaining > 4 {
            guard let id = r.u32(), let addr = r.u32(),
                  r.skip(1), let link = r.u8(), r.skip(1), let airborne = r.u8(),
                  let stateAge = r.f32(), r.skip(4),                     // id age
                  r.skip(3), r.skip(2), r.skip(1),                        // caps, prio, unk
                  let tlat = r.f64(), let tlon = r.f64(),
                  r.skip(4),                                              // closure
                  let tpalt = r.f32(), let tgalt = r.f32(), let ralt = r.f32(),
                  r.skip(4),                                              // rel dir
                  let ttrk = r.f32(), let dist = r.f32(), r.skip(4),      // rel brg
                  let tspd = r.f32(), r.skip(8),                          // ew/ns speed
                  let fpm = r.f32(), r.skip(16),                          // rel spd/deg, cpa nm/sec
                  r.skip(5),                                              // rel alt src .. vv dir
                  let alert = r.u8(), let emitter = r.u8(), r.skip(4),    // emerg prio .. corr stat
                  let tisb = r.u8(), r.skip(8),                           // ac len/wid
                  let tcall = r.str(8), r.skip(8), r.skip(4)              // flt id, valid flags
            else { break }
            _ = link
            out.targets.append(Target(id: id, address: addr, lat: tlat * 180 / .pi, lon: tlon * 180 / .pi,
                                      pressureAlt: tpalt, geoAlt: tgalt, relativeAlt: ralt, track: ttrk,
                                      groundSpeed: tspd, verticalSpeed: fpm, distanceNM: dist,
                                      isTISB: tisb != 0, airborne: airborne != 0, alert: alert,
                                      emitterCategory: emitter, callsign: tcall, stateAge: stateAge))
        }
        return out
    }

    // MARK: Ground stations (/RAM/GROUND_STATION_LOG)

    static func parseGroundStations(_ t: [UInt8]) -> Int? {
        t.first.map(Int.init)
    }

    // MARK: Segmented FIS-B files → readable text runs (experimental)

    static func textRuns(fromSegmented raw: [UInt8], minLength: Int = 16) -> [String] {
        var r = Reader(raw)
        guard let _ = r.u32(), let n32 = r.u32() else { return [] }
        let numSeg = Int(n32 & 0xFFFF)
        var runs: [String] = []
        for _ in 0..<min(numSeg, 64) {
            guard let off = r.u32(), let len = r.u32() else { break }
            let o = Int(off), l = Int(len)
            guard o >= 0, l > 0, o + l <= raw.count else { continue }
            let seg = Array(raw[o..<(o + l)])
            let data = inflate(seg) ?? seg
            var cur: [UInt8] = []
            for c in data + [0] {
                if (c >= 32 && c < 127) || c == 10 || c == 13 { cur.append(c) } else {
                    if cur.count >= minLength, let s = String(bytes: cur, encoding: .ascii) {
                        runs.append(s.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    cur = []
                }
            }
        }
        return runs
    }

    // MARK: NMEA ($GPRMC / $GPGGA)

    struct Fix {
        var lat: Double?
        var lon: Double?
        var speedKts: Double?
        var trackTrue: Double?
        var altitudeM: Double?
        var quality: Int?
    }

    static func parseNMEA(_ s: String, into fix: inout Fix) {
        let body = s.split(separator: "*").first.map(String.init) ?? s
        let f = body.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard let tag = f.first else { return }
        func coord(_ v: String, _ hemi: String, degDigits: Int) -> Double? {
            guard v.count > degDigits, let d = Double(v.prefix(degDigits)), let m = Double(v.dropFirst(degDigits)) else { return nil }
            let x = d + m / 60
            return (hemi == "S" || hemi == "W") ? -x : x
        }
        if tag.hasSuffix("RMC"), f.count >= 9 {
            guard f[2] == "A" else { return }
            fix.lat = coord(f[3], f[4], degDigits: 2) ?? fix.lat
            fix.lon = coord(f[5], f[6], degDigits: 3) ?? fix.lon
            fix.speedKts = Double(f[7]) ?? fix.speedKts
            fix.trackTrue = Double(f[8]) ?? fix.trackTrue
        } else if tag.hasSuffix("GGA"), f.count >= 10 {
            fix.quality = Int(f[6])
            if (fix.quality ?? 0) > 0 {
                fix.lat = coord(f[2], f[3], degDigits: 2) ?? fix.lat
                fix.lon = coord(f[4], f[5], degDigits: 3) ?? fix.lon
                fix.altitudeM = Double(f[9]) ?? fix.altitudeM
            }
        }
    }
}
