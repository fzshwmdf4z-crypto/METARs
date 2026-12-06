import Foundation

// Compiled on the macOS build runner together with Sources/Blowfish.swift and Sources/GDL39Protocol.swift.
var failures = 0
func check(_ name: String, _ ok: Bool) {
    print((ok ? "PASS " : "FAIL ") + name)
    if !ok { failures += 1 }
}
func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02X", $0) }.joined() }
func bytes(_ h: String) -> [UInt8] {
    var out: [UInt8] = []; var i = h.startIndex
    while i < h.endIndex { let j = h.index(i, offsetBy: 2); out.append(UInt8(h[i..<j], radix: 16)!); i = j }
    return out
}

// Standard Blowfish vectors (16 rounds)
check("bf zero", hex(ReducedBlowfish(key: [UInt8](repeating: 0, count: 8))!.encrypt([UInt8](repeating: 0, count: 8))) == "4EF997456198DD78")
check("bf ff", hex(ReducedBlowfish(key: [UInt8](repeating: 0xFF, count: 8))!.encrypt([UInt8](repeating: 0xFF, count: 8))) == "51866FD5B85ECB8A")
check("bf 0123", hex(ReducedBlowfish(key: bytes("0123456789ABCDEF"))!.encrypt(bytes("1111111111111111"))) == "61F9C3802281B096")

// Handshake vs reference computed from the Perl implementation's algorithm
let hs = GDL39.handshake(remoteVersion: [0x42, 0x00, 0x13, 0x00] + [UInt8](repeating: 0, count: 10),
                         traffic: (0..<40).map { UInt8($0) },
                         remoteID: [0xDE, 0xAD, 0xBE, 0xEF], p305: [0x00, 0x00, 0x1C, 0x00])
check("handshake", hs.map(hex) == "0EBEE31B80764439")

// Real exchange captured from a GDL 39 (fw 4.81, no GPS fix so the traffic date bytes are zero):
// the device accepted this 0/34 signature and replied with its own.
let real = GDL39.handshake(remoteVersion: [0x3F, 0x05, 0xE1, 0x01], traffic: [UInt8](repeating: 0, count: 116),
                           remoteID: [0x3B, 0x26, 0x42, 0xEA], p305: [0x01, 0x00, 0x72, 0x01, 0x00, 0x00])
check("handshake (device-accepted)", real.map(hex) == "B2BCCF2D35E140B4")

// The device's acks of the packet-size finalize arrive with 2-byte lengths while the host still
// expects 1-byte ones; the decoder must accept either width and report which one it saw.
var d3 = GDL39.Decoder()
let mixed = d3.feed(bytes("100602000A00EE1003"), bigLength: false)
check("ack in 2-byte format while expecting 1-byte", mixed == [GDL39.Packet(id: 6, ext: 0, payload: [0x0A, 0x00])] && mixed.first?.bigLength == true)
let wake = d3.feed(bytes("100A02B200421003"), bigLength: true)
check("wake in 1-byte format while expecting 2-byte", wake == [GDL39.Packet(id: 10, ext: 0, payload: [0xB2, 0x00])] && wake.first?.bigLength == false)

// Framing round trip incl. DLE stuffing, both length modes
for big in [false, true] {
    let payload: [UInt8] = [0x10, 0x01, 0x10, 0x10, 0x03, 0xFF]
    var dec = GDL39.Decoder()
    let a = dec.feed(GDL39.encode(id: 0, ext: 306, payload: payload, bigLength: big), bigLength: big)
    check("frame ext big=\(big)", a == [GDL39.Packet(id: 0, ext: 306, payload: payload)])
    let b = dec.feed(GDL39.encode(id: 10, payload: [0xB2, 0x00], bigLength: big), bigLength: big)
    check("frame id big=\(big)", b == [GDL39.Packet(id: 10, ext: 0, payload: [0xB2, 0x00])])
}
// Known raw frame from the notes: packet-size finalize = id 10 in 2-byte-length format, payload 3A 00
var d2 = GDL39.Decoder()
check("raw finalize", d2.feed(GDL39.packetSizeFinalizeRaw, bigLength: true).first?.payload == [0x3A, 0x00])
check("encode finalize", GDL39.encode(id: 10, payload: [0x3A, 0x00], bigLength: true) == GDL39.packetSizeFinalizeRaw)

// NMEA
var fix = GDL39.Fix()
GDL39.parseNMEA("$GPRMC,123519,A,4303.044,N,07351.698,W,095.0,084.4,291126,003.1,W*6A", into: &fix)
check("nmea rmc", abs((fix.lat ?? 0) - 43.0507) < 0.001 && abs((fix.lon ?? 0) + 73.8616) < 0.001 && fix.trackTrue == 84.4)

// MARK: Connext (the channel that carries attitude)

// MD5 (pure-Swift impl) against standard vectors
check("md5 empty", hex(MD5.digest([])) == "D41D8CD98F00B204E9800998ECF8427E")
check("md5 abc", hex(MD5.digest(Array("abc".utf8))) == "900150983CD24FB0D6963F7D28E17F72")

// AUTH_RESPONSE = MD5(token ‖ challenge). Verified live against a GDL 39 3D; here with a dummy token.
check("connext auth response",
      hex(Connext.authResponse(token: [UInt8](repeating: 0x11, count: 48),
                               challenge: [UInt8](repeating: 0x22, count: 16)))
      == "001B4B3E7C7AED00CB17ED0A8B251BA7")

// Transport frame encode == real SYNC frame captured on the wire (checksums must match the device's)
let syncPayload = bytes("0103010004DC059600201300 00".replacingOccurrences(of: " ", with: ""))
let syncFrame = Connext.encodeFrame(Connext.Frame(type: .sync, flags: 1, seq: 0, payload: syncPayload))
check("connext sync frame", hex(syncFrame) == "C0011600030100250103010004DC059600201300004D")

// Transport de-frame round trip (incl. header + payload checksum validation)
var fr = Connext.FrameReader()
let parsed = fr.feed(syncFrame)
check("connext frame parse", parsed == [Connext.Frame(type: .sync, flags: 1, seq: 0, payload: syncPayload)])
// split the stream and feed in two halves — the reader must reassemble
var fr2 = Connext.FrameReader()
_ = fr2.feed(Array(syncFrame.prefix(5)))
check("connext frame split", fr2.feed(Array(syncFrame.dropFirst(5))).count == 1)

// App message framing: a real DATA payload carrying attitude (0x2100) then pressure (0x2200)
let appPayload = bytes("0118000C002100000364 3F328E3828000D00000 0FBFF0000".replacingOccurrences(of: " ", with: ""))
    + bytes("010C000C00220000D69F9643")
let msgs = Connext.splitApp(appPayload)
check("connext split app count", msgs.count == 2)
check("connext split app ids", msgs.first?.cxpId == 0x2100 && msgs.last?.cxpId == 0x2200)

// Attitude decode (verified: unit sitting flat → ~0 pitch/roll, converged, all-valid)
if let att = Connext.decodeAttitude(msgs[0].body) {
    check("att stage", att.stage == 3 && att.stagePercent == 100)
    check("att pitch", abs(att.pitchDeg - 0.2197265625) < 1e-6)
    check("att roll", abs(att.rollDeg - 0.0714111328125) < 1e-6)
    check("att heading", abs(att.headingDeg - 79.530029296875) < 1e-4)
    check("att turn rate", att.turnRateDegPerSec == 0)
    check("att validity", att.pitchValid && att.rollValid && att.trackValid && att.turnRateValid && !att.hardwareFail)
} else { check("att decode", false) }

// Pressure altitude decode (float32 LE, feet)
if let ft = Connext.decodePressureAltFeet(msgs[1].body) {
    check("pressure alt", abs(ft - 301.24872) < 0.01)
} else { check("pressure decode", false) }

// Traffic decode (verified live: FedEx 6174 / ICAO ABFE45 at FL360, from flight log gdl39-20261206-031959).
// Address+callsign match Garmin Pilot; lat/lon scale calibrated off the device ownship field.
let trafBody = bytes("00000000ef88007015ff29800000008000000000000000000000004800ffff01" +
                     "0045feabfa88006514ffc89500a10100a605464458363137340000")
let trgs = Connext.decodeTraffic(trafBody)
check("traffic count", trgs.count == 1)
if let t = trgs.first {
    check("traffic address", t.icaoAddress == 0xABFE45)
    check("traffic callsign", t.callsign == "FDX6174")
    check("traffic alt", t.pressureAltFeet == 36000)
    check("traffic lat", abs(t.latitudeDeg - 43.1007) < 0.01)
    check("traffic lon", abs(t.longitudeDeg - (-74.1350)) < 0.01)
    check("traffic gs", t.groundSpeedKt == 417)                 // GDL90 packing, cross-checked vs iAP detail
    check("traffic track", abs(t.trackDeg - 233.4) < 0.1)
} else { check("traffic decode", false) }

// Detailed traffic decode (cxpId 0x20000102, iAP record for N1989F / ICAO A1897C). Byte-exact vector
// from iphone-bt-20261206-111631.pcapng; validated against Garmin Pilot (N/S 157, E/W 517, VV -1408,
// squawk "0563"). Confirms squawk/velocity/vertical-speed/geo-alt decode.
let detBody = bytes("020102007c89a1003470d3928708e83f1e6b1fba846ff4bf00b2094700230c4700001d43004001440000b0c40000000001020001000000000000000000000000000000000000000000000000000030353633000000004e3139383946202000020800090202030000b81e4540")
if let d = Connext.decodeTrafficDetailed(detBody) {
    check("detail address", d.icaoAddress == 0xA1897C)
    check("detail callsign", d.callsign == "N1989F")
    check("detail squawk", d.squawk == "0563")
    check("detail ns vel", d.nsVelocityKt == 157)
    check("detail ew vel", d.ewVelocityKt == 517)
    check("detail vs", d.verticalSpeedFPM == -1408)
    check("detail palt", d.pressureAltFeet == 35250)
    check("detail galt", d.geoAltFeet == 35875)
    check("detail gs", abs(d.groundSpeedKt - 540.3) < 0.5)
    check("detail track", abs(d.trackDeg - 73.1) < 0.2)
} else { check("detail decode", false) }

// App message round-trip
let rt = Connext.encodeApp(Connext.AppMessage(type: 0x0c, cxpId: 0x2200, body: [0xD6, 0x9F, 0x96, 0x43]))
check("connext app encode", Connext.splitApp(rt) == [Connext.AppMessage(type: 0x0c, cxpId: 0x2200, body: [0xD6, 0x9F, 0x96, 0x43])])

exit(failures == 0 ? 0 : 1)
