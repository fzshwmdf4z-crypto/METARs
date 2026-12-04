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

exit(failures == 0 ? 0 : 1)
