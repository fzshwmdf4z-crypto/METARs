"""Pure-Python Connext RFCOMM client for the GDL 39 — NO emulator, NO libDCI_CONNEXT.so.

A faithful port of Sources/ConnextClient.swift (the RFCOMM transport path) + Sources/ConnextProtocol.swift:
transport C0/ARQ framing (SYNC / DATA / ACK, seq + cumulative-ack, stop-and-wait), app-message framing,
MD5 auth, the hello -> advertise -> provision -> auth -> requests handshake, the stop-and-wait
receive-confirm, and attitude/pressure/GPS decode. VERIFIED LIVE end-to-end against a GDL 39 3D (fw 4.81):
authenticates and streams with NO emulator in the loop -- the reference for the iOS client.

Firmware note: this device advertises auth WITHOUT the cxp0002 challenge and only issues it after the host
sends its provisioning (GRM_SALT E-blob) first. We handle both orderings: send MD5 whenever a challenge is
seen; if auth is advertised without one, provision first to unlock it (see _send_provision). See
docs/GDL39-Protocol.md 10.4.1.

Runs under **Windows Python** (needs ws2_32 Bluetooth sockets via btuuid.connect).

    py pyconnext.py [seconds]

SAFETY: only well-known read-only stream ids are requested; no firmware/settings ids; the device is never
fuzzed; every byte is produced by this known protocol code.
"""
import sys, time, json, struct, hashlib
import btuuid

UUID = "58e1f790-aa26-11e3-a5e2-0800200c9a66"
AUTH_JSON = r"C:\Users\tom\gdl39_work\auth.json"

# ---- transport framing ----------------------------------------------------
MAGIC0, MAGIC1 = 0xC0, 0x01
T_DATA, T_SYNC = 0x02, 0x03


def cksum(bs):
    return (256 - (sum(bs) & 0xFF)) & 0xFF


def enc_frame(ftype, flags, seq, payload):
    total = 8 + len(payload) + 1
    hdr = [MAGIC0, MAGIC1, total & 0xFF, (total >> 8) & 0xFF, ftype, flags, seq]
    hdr.append(cksum(hdr))
    return bytes(hdr) + bytes(payload) + bytes([cksum(payload)])


class FrameReader:
    def __init__(self):
        self.buf = bytearray()

    def feed(self, data):
        self.buf += data
        out = []
        while True:
            while len(self.buf) >= 2 and not (self.buf[0] == MAGIC0 and self.buf[1] == MAGIC1):
                del self.buf[0]
            if len(self.buf) < 8:
                break
            total = self.buf[2] | (self.buf[3] << 8)
            if total < 9 or total > 4096:
                del self.buf[0]
                continue
            if len(self.buf) < total:
                break
            frame = bytes(self.buf[:total])
            del self.buf[:total]
            p = self.parse(frame)
            if p:
                out.append(p)
        return out

    @staticmethod
    def parse(b):
        if len(b) < 9 or b[0] != MAGIC0 or b[1] != MAGIC1:
            return None
        total = b[2] | (b[3] << 8)
        if total != len(b):
            return None
        if b[7] != cksum(b[0:7]):
            return None
        payload = b[8:-1]
        if b[-1] != cksum(payload):
            return None
        return {"type": b[4], "flags": b[5], "seq": b[6], "payload": payload}


# ---- app framing ----------------------------------------------------------
def enc_app(mtype, cxp, body):
    total = 8 + len(body)
    return bytes([0x01, total & 0xFF, (total >> 8) & 0xFF, mtype,
                  cxp & 0xFF, (cxp >> 8) & 0xFF, (cxp >> 16) & 0xFF, (cxp >> 24) & 0xFF]) + bytes(body)


def split_app(pl):
    out, _ = parse_app_stream(pl)
    return out


def parse_app_stream(buf):
    """Parse the complete app records from a byte buffer that may span transport frames, returning
    (msgs, remainder). Each record is 01 | len16LE | type | cxpId32LE | body, where len16 counts the
    whole record. A record whose body isn't fully present yet is left in the remainder for the next
    frame to complete -- the GDL 39 fragments large records (e.g. the 264-byte 0x1000 product message,
    and big FIS-B uplinks) across several transport DATA frames, so parsing per-frame would drop them."""
    out, i, n = [], 0, len(buf)
    while i < n:
        if buf[i] != 0x01:
            i += 1
            continue
        if i + 8 > n:
            break                       # header split across frames -> wait for more
        total = buf[i + 1] | (buf[i + 2] << 8)
        if total < 8:
            i += 1
            continue
        if i + total > n:
            break                       # body not fully arrived yet -> keep from here
        typ = buf[i + 3]
        cxp = buf[i + 4] | (buf[i + 5] << 8) | (buf[i + 6] << 16) | (buf[i + 7] << 24)
        out.append((typ, cxp, bytes(buf[i + 8:i + total])))
        i += total
    return out, bytes(buf[i:])


# ---- decode ----------------------------------------------------------------
RAD_PER_COUNT = 9.587379924285257e-05
TURN_PER_COUNT = 1.0 / 1024.0
ACCEL_PER_COUNT = 0.009999999776482582
import math
RAD2DEG = 180.0 / math.pi


def decode_attitude(b):
    if len(b) < 16:
        return None
    def i16(o): return struct.unpack_from('<h', b, o)[0]
    def u16(o): return struct.unpack_from('<H', b, o)[0]
    return {
        "stage": b[0], "pct": b[1], "status": u16(2),
        "hdg": i16(4) * RAD_PER_COUNT * RAD2DEG,
        "pitch": i16(6) * RAD_PER_COUNT * RAD2DEG,
        "roll": i16(8) * RAD_PER_COUNT * RAD2DEG,
        "latAcc": i16(10) * ACCEL_PER_COUNT,
        "norAcc": i16(12) * ACCEL_PER_COUNT,
        "turn": i16(14) * TURN_PER_COUNT,
    }


def decode_pressure(b):
    if len(b) < 4:
        return None
    return struct.unpack_from('<f', b, 0)[0]


# Degrees per count for the 24-bit signed lat/lon fields in a traffic report. Calibrated live against
# the GDL 39's own ownship field vs. a simultaneous $GPGGA (35055 counts <-> N43.0984, -60048 <-> W73.8241);
# matches lat & lon to 5 s.f. (= 180/2**23 rad/count). Verified kinematically (FedEx target: straight
# FL360 track, 409 kt, 233 deg) and vs. Garmin Pilot (ABB6B5->FDX5303 at 34000 ft).
TRAFFIC_DEG_PER_COUNT = 0.00122913


def decode_traffic(b):
    """Compact Connext 0x3000/0x3001 traffic report -> list of target dicts.
    Record = ownship(32B) + count byte at offset 31 + count x 27-byte target blocks from offset 32.
    Target rel offsets (GDL90-style packing):
        0     status
        1-3   ICAO address (24-bit LE)
        4-6   latitude, 7-9 longitude (signed 24-bit x TRAFFIC_DEG_PER_COUNT)
        10-11 pressure altitude (12-bit, n*25-1000 ft)
        13    horizontal velocity low 8 bits, 14 low nibble = hvel high 4 bits (knots; 0xFFF = no data)
        16    track/heading (8-bit, *360/256 deg)
        17    emitter category
        18-25 callsign (8 ASCII)
    Ground speed and track VALIDATED against the detailed iAP record (A3370B: hvel 383 == GS 383; track
    within ~3 deg across EJA252/SWA2467/EJA306) and vs. Garmin Pilot (FDX6174 track 233). Vertical speed,
    geometric altitude and squawk are NOT in the compact record -- they exist only in the detailed iAP
    record (TRAFFIC_DETAIL_ID), which this firmware does not stream over RFCOMM."""
    if len(b) < 32:
        return []
    def s24(o):
        v = b[o] | (b[o + 1] << 8) | (b[o + 2] << 16)
        return v - 0x1000000 if v >= 0x800000 else v
    out = []
    for k in range(b[31]):
        o = 32 + 27 * k
        if o + 27 > len(b):
            break
        addr = b[o + 1] | (b[o + 2] << 8) | (b[o + 3] << 16)
        alt = (b[o + 10] | ((b[o + 11] & 0x0F) << 8)) * 25 - 1000
        cs = bytes(x for x in b[o + 18:o + 26] if 32 <= x < 127).decode('ascii', 'ignore').strip()
        hvel = b[o + 13] | ((b[o + 14] & 0x0F) << 8)
        out.append({"addr": addr, "callsign": cs,
                    "lat": s24(o + 4) * TRAFFIC_DEG_PER_COUNT,
                    "lon": s24(o + 7) * TRAFFIC_DEG_PER_COUNT,
                    "alt": alt, "status": b[o],
                    "gs": None if hvel == 0xFFF else hvel,
                    "track": b[o + 16] * (360.0 / 256.0),
                    "emitter": b[o + 17]})
    return out


# Detailed Connext traffic target -- the ICD id Garmin Pilot subscribes over iAP. ONE target per record,
# carrying the fields the compact 0x3000 report omits (squawk, N/S & E/W velocity, vertical speed,
# geometric altitude). Validated EXACT against Garmin Pilot (iphone-bt-20261206-111631.pcapng):
# N1989F/A1897C -> N/S 157 kt, E/W 517 kt, VV -1408 fpm, squawk "0563"; N569FL, EJA252 etc. also match.
# Body layout (offsets into the app-record body):
#   [0:4]   sub-header (02 01 02 00)
#   [4:8]   ICAO address, u32 LE (address-type in the high byte)
#   [8:16]  f64 latitude  (radians)
#   [16:24] f64 longitude (radians)
#   [24:28] f32 pressure altitude (ft)
#   [28:32] f32 geometric altitude (ft)
#   [32:36] f32 N/S velocity (kt, +north)
#   [36:40] f32 E/W velocity (kt, +east)
#   [40:44] f32 vertical velocity (fpm, +up)
#   [78:86] Mode-3/A squawk, 8-byte ASCII (e.g. "0563", NUL/space padded)
#   [86:94] callsign, 8-byte ASCII
TRAFFIC_DETAIL_ID = 0x20000102


def decode_traffic_detailed(b):
    """Detailed traffic target (cxpId TRAFFIC_DETAIL_ID). Returns one target dict or None."""
    if len(b) < 44:
        return None
    def f32(o): return struct.unpack_from('<f', b, o)[0]
    def f64(o): return struct.unpack_from('<d', b, o)[0]
    def asc(o, n):
        return bytes(x for x in b[o:o + n] if 32 <= x < 127).decode('ascii', 'ignore').strip()
    ns, ew = f32(32), f32(36)
    return {
        "addr": struct.unpack_from('<I', b, 4)[0] & 0xFFFFFF,
        "lat": f64(8) * RAD2DEG, "lon": f64(16) * RAD2DEG,
        "press_alt": f32(24), "geo_alt": f32(28),
        "ns_vel": ns, "ew_vel": ew, "vs": f32(40),
        "gs": math.hypot(ns, ew), "track": math.degrees(math.atan2(ew, ns)) % 360.0,
        "squawk": asc(78, 8) if len(b) >= 86 else "",
        "callsign": asc(86, 8) if len(b) >= 94 else "",
    }


# ---- client (ports ConnextClient.swift transport path) --------------------
class Client:
    def __init__(self, token, eblob):
        self.token, self.eblob = token, eblob
        self.reader = FrameReader()
        self.txSeq = 1
        self.rxExpected = 1
        self.outstanding = None          # (seq, bytes, sentAt)
        self.queue = []                  # app-record byte blobs (stop-and-wait)
        self.appbuf = b""                # RX app-record bytes awaiting completion across frames
        self.stage = "idle"
        self.sawDeviceData = False
        self.requestsSent = False
        self._provTried = False
        self.counts = {}
        self.tap = None                  # optional callback(type, cxp, body) for every RX app message
        self.extra_requests = []         # extra cxpIds to subscribe (7-byte shape), e.g. TRAFFIC_DETAIL_ID

    def start(self):
        ms = int(time.time() * 1000) & 0xFFFF
        payload = [0x01, 0x03, 0x01, 0x00, 0x04, 0xDC, 0x05, 0x96, 0x00, ms & 0xFF, ms >> 8, 0x00, 0x00]
        return enc_frame(T_SYNC, 1, 0, payload)

    def ack_frame(self):
        return enc_frame(T_DATA, self.rxExpected, (self.txSeq - 1) & 0xFF, [])

    def _enqueue(self, msgs):
        blob = b"".join(enc_app(*m) for m in msgs)
        self.queue.append(blob)

    def _send_hello(self):
        self.stage = "helloed"
        self._enqueue([(0x02, 0, [0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x14])])  # hello (flags=rxExpected, seq=1)

    def _send_provision(self, events):
        # type2 provision marker + directory echo (the stream ids we accept) + GRM_SALT E-blob (cxp0001).
        directory_echo = [
            0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00,
            0x00, 0x10, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x02, 0x20, 0x00, 0x00, 0x04, 0x20, 0x00, 0x00,
            0x00, 0x21, 0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x00, 0x30, 0x00, 0x00, 0x10, 0x30, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]
        self._enqueue([
            (0x02, 0, [0x04, 0x00, 0x00, 0x00, 0x00]),
            (0x0c, 0, directory_echo),
            (0x0c, 0x0001, list(self.eblob)),
        ])
        if self.stage == "authed":
            self.stage = "provisioned"
        events.append(("provision", None))

    def pump(self):
        send = b""
        if self.outstanding is None and self.queue:
            payload = self.queue.pop(0)
            frame = enc_frame(T_DATA, self.rxExpected, self.txSeq, payload)
            self.outstanding = (self.txSeq, frame, time.time())
            self.txSeq = (self.txSeq + 1) & 0xFF
            send += frame
        return send

    def tick(self):
        if self.outstanding and time.time() - self.outstanding[2] > 0.4:
            self.outstanding = (self.outstanding[0], self.outstanding[1], time.time())
            return self.outstanding[1]
        return self.pump()

    @staticmethod
    def _seq_ge(a, b):
        return ((a - b) & 0xFF) < 0x80

    DEBUG = False

    def receive(self, data):
        send, events = b"", []
        for f in self.reader.feed(data):
            if Client.DEBUG:
                tn = {0x02: "DATA", 0x03: "SYNC"}.get(f["type"], hex(f["type"]))
                print("    RX %-4s flags=%d seq=%d paylen=%d rxExp=%d txSeq=%d out=%s"
                      % (tn, f["flags"], f["seq"], len(f["payload"]), self.rxExpected, self.txSeq,
                         "y" if self.outstanding else "n"))
            before = self.txSeq
            s = self._handle(f, events)
            if Client.DEBUG and s:
                print("      -> TX %s" % s.hex(' '))
            send += s
        p = self.pump()
        if Client.DEBUG and p:
            print("      -> TX(pump) %s" % p.hex(' '))
        send += p
        return send, events

    def _handle(self, f, events):
        send = b""
        if self.outstanding and f["flags"] != self.outstanding[0]:
            if self._seq_ge(f["flags"], (self.outstanding[0] + 1) & 0xFF):
                self.outstanding = None
        if f["type"] == T_SYNC:
            # Reset transport state. The device has two SYNC behaviours and BOTH want the first hello
            # to carry flags(cumulative ack)=2, seq=1:
            #   * SYNC seq=1 (no follow-up)  -> rxExpected=2 right away, hello now.
            #   * SYNC seq=0 (ground truth)  -> device then sends an empty DATA seq=1, bumping
            #                                   rxExpected 1->2; only then is hello sent.
            # The original code hard-coded rxExpected=1 and sent hello immediately, so on the seq=0
            # path the hello went out with flags=1 and the device looped on SYNC forever.
            self.rxExpected = (f["seq"] + 1) & 0xFF
            self.txSeq = 1
            self.outstanding = None
            self.queue = []
            self.appbuf = b""
            self.sawDeviceData = False
            self.requestsSent = False
            self.stage = "synced"
            events.append(("sync", bytes(f["payload"])))
            if self.rxExpected >= 2:
                self._send_hello()
            return send

        # DATA frame — a frame at the expected seq consumes it even if empty.
        accepted = False
        data_ids = []
        if f["seq"] == self.rxExpected:
            accepted = True
            self.rxExpected = (self.rxExpected + 1) & 0xFF
            if f["payload"]:
                # Accumulate across frames so records larger than one transport frame (the 264-byte
                # 0x1000 product message, large FIS-B uplinks) are assembled rather than dropped.
                self.appbuf += bytes(f["payload"])
                msgs, self.appbuf = parse_app_stream(self.appbuf)
                self._process(msgs, events)
                data_ids = [c for _, c, _ in msgs if c >= 0x1000]

        # seq=0 path: the device's empty DATA seq=1 bumps rxExpected to 2 -> now send hello.
        if self.stage == "synced" and self.rxExpected >= 2:
            self._send_hello()
        # The GDL 39 transport is stop-and-wait: after it sends sensor data it waits for an app-layer
        # confirm listing the ids it just sent (01 .. 02 cxp0 | 04 <cxpId32 LE> per id) before sending
        # the next frame. An empty transport ACK is NOT enough, so the stream would stall after one
        # frame. Enqueue the confirm whenever a frame carried data ids.
        if data_ids:
            body = []
            for c in data_ids:
                body += [0x04, c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF, (c >> 24) & 0xFF]
            self._enqueue([(0x02, 0, body)])
        elif not self.queue and self.outstanding is None:
            # Ack both freshly-accepted frames AND duplicates/retransmits (seq < rxExpected). The device
            # retransmits its last frame until it sees our cumulative ack move forward; re-acking a
            # duplicate tells it "I'm caught up, send the next" (e.g. it retransmits seq=2 several times
            # before releasing the auth challenge at seq=3). Without this it can stall or re-SYNC.
            send += self.ack_frame()
        return send

    def _process(self, msgs, events):
        for typ, cxp, body in msgs:
            self.counts[cxp] = self.counts.get(cxp, 0) + 1
            if self.tap:
                # Every decoded app message, parsed by us or not (used by live_view's 'c' capture).
                self.tap(typ, cxp, body)
            if Client.DEBUG:
                print("        app RX type=%#x cxp=%#06x body[%d]=%s" % (typ, cxp, len(body), bytes(body).hex(' ')))
            if cxp == 0x0002:  # auth challenge
                resp = hashlib.md5(self.token + body).digest()
                b = [0x01, 0x00, 0x00, 0x00] + list(resp) + [0x78] * 16
                self._enqueue([(0x0c, 0x0003, b)])
                self.stage = "authed"
                events.append(("auth", body.hex()))
            elif cxp in (0x2100, 0x2101):
                a = decode_attitude(body)
                if a:
                    if self.stage != "streaming":
                        self.stage = "streaming"
                        events.append(("streaming", None))
                    events.append(("attitude", a))
            elif cxp == 0x2200:
                ft = decode_pressure(body)
                if ft is not None:
                    events.append(("pressure", ft))
            elif cxp in (0x3000, 0x3001):
                tgts = decode_traffic(body)
                if tgts:
                    events.append(("traffic", tgts))
                events.append(("msg", (cxp, body)))
            elif cxp == TRAFFIC_DETAIL_ID:
                d = decode_traffic_detailed(body)
                if d:
                    events.append(("traffic_detail", d))
                events.append(("msg", (cxp, body)))
            elif cxp in (0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2010,
                         0x1000, 0x1001, 0x1003, 0x3010):
                # 0x2001/0x2003 are the 5 Hz $GPGGA/$GPRMC variants; 0x2005 is $GPGSA 5 Hz (sats + DOP);
                # 0x2010 PVT binary; 0x1001/0x1003 are product/control messages (mirroring Garmin Pilot).
                events.append(("msg", (cxp, body)))
            elif cxp >= 0x1000:
                # Any other data message (not a handshake/control cxp0) -> surface it so the RAW RX
                # diagnostic shows exactly what the device sends, including anything product-related.
                events.append(("msg", (cxp, body)))

        # Advertise only in response to the device's auth-user-request (a type=0x0c cxp0 message,
        # e.g. body '…04 00 00 00 02 00 00 00') — NOT on the hello echo (type=0x02). Firing early
        # desyncs the device so it never issues the challenge. (Ground truth: exchange.log seq2.)
        if self.stage == "helloed" and any(t == 0x0c and c == 0 for t, c, _ in msgs):
            self.sawDeviceData = True
            self._enqueue([
                (0x02, 0, [0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00,
                           0x01, 0x13, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x13]),
                (0x0c, 0, [0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00,
                           0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]),
            ])
            self.stage = "advertised"
        # This firmware state advertises auth at seq=3 (type=0x2 cxp0 body starting `00 03` = it wants
        # CXP_ID_AUTH_RESPONSE / AUTH_USER) but withholds the cxp0002 challenge and loops. Sending our
        # provisioning (directory echo + GRM_SALT E-blob under cxp0001) up front makes the device
        # recognise the user and release the challenge. (The old capture challenged *before* provision;
        # this device wants it first. Verified live: provision -> cxp0002 challenge -> cxp0004 auth OK.)
        if (self.stage == "advertised" and not self._provTried
                and any(t == 0x2 and c == 0 and bytes(bd[:2]) == b"\x00\x03" for t, c, bd in msgs)
                and not any(c == 0x0002 for _, c, _ in msgs)):
            self._provTried = True
            self._send_provision(events)

        if self.stage == "authed" and any(c == 0x0004 or (c == 0 and len(bd) > 100) for _, c, bd in msgs):
            if self._provTried:
                # Already provisioned early (the probe that unlocked the challenge). Do NOT provision a
                # second time -- a duplicate provision desyncs the device and it never acks, so the
                # requests frame behind it never goes out. Advance straight to requests.
                self.stage = "provisioned"
                events.append(("provision", None))
            else:
                self._send_provision(events)

        if self.stage == "provisioned" and not self.requestsSent:
            self.requestsSent = True
            # Matches the GDL 39 request verified on-wire against FltPlan Go (2026-12-06). GPS and attitude
            # use the fast cxp variants (5 Hz / 10 Hz); traffic/FIS-B use the well-formed 7-byte entry shape
            # `00 00 | cxpId(4 LE) | 01`. Keep this layout exactly — the device rejects the whole request if
            # the per-entry shape changes (observed: a reformatted request streamed nothing).
            body = [
                0x01,
                0x00, 0x10, 0x00, 0x00,                     # 0x1000 product
                # Re-adding Garmin Pilot's extras ONE at a time (build #105 broke streaming by adding all
                # three at once). 0x2005 (GPGSA 5Hz) under test; 0x1003 and 0x2010 stay OUT until verified.
                0x00, 0x01, 0x20, 0x00, 0x00, 0x01,         # 0x2001 GPGGA 5Hz  (was 0x2000 1Hz)
                0x00, 0x00, 0x03, 0x20, 0x00, 0x00, 0x01,   # 0x2003 GPRMC 5Hz  (was 0x2002 1Hz)
                0x00, 0x00, 0x05, 0x20, 0x00, 0x00, 0x01,   # 0x2005 GPGSA 5Hz (sats-in-use + DOP) — verified #107
                0x00, 0x00, 0x01, 0x21, 0x00, 0x00, 0x01,   # 0x2101 attitude 10Hz (was 0x2100 5Hz)
                0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x01,   # 0x2200 pressure
                0x00, 0x00, 0x00, 0x30, 0x00, 0x00, 0x01,   # 0x3000 traffic  (was stray 00 01 flag)
                0x00, 0x00, 0x10, 0x30, 0x00, 0x00, 0x01]   # 0x3010 FIS-B    (was truncated 10 30 00 00)
            # Optional extra subscriptions (e.g. TRAFFIC_DETAIL_ID for squawk/velocity), appended using the
            # same well-formed 7-byte entry shape `00 00 | cxpId(4 LE) | 01`. Kept OUT of pyconnext's own
            # default set (empty list) so the standalone client stays byte-identical to the verified request;
            # live_view opts in. NOTE: this id is confirmed over iAP (Garmin Pilot) but UNVERIFIED over
            # RFCOMM -- if the device rejects an unknown id by dropping the whole request (its documented
            # all-or-nothing behavior), streaming stalls. Remove the opt-in (live_view --no-detail) to revert.
            for c in self.extra_requests:
                body += [0x00, 0x00, c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF, (c >> 24) & 0xFF, 0x01]
            # 0x1001 product-status pre-subscription, sent FIRST exactly as FltPlan Go does (receive-only
            # subscribe, body 00 | 01 10 00 00 | 01 0a). Not required for GPS/attitude/pressure/traffic;
            # mirrors FltPlan Go in case it matters for FIS-B. Both records go in array order (one frame).
            self._enqueue([
                (0x02, 0, [0x00, 0x01, 0x10, 0x00, 0x00, 0x01, 0x0a]),
                (0x02, 0, body),
            ])
            events.append(("requests", None))


def main():
    secs = float(sys.argv[1]) if len(sys.argv) > 1 else 30
    a = json.load(open(AUTH_JSON))
    cli = Client(bytes.fromhex(a["token_hex"]), bytes.fromhex(a["e_hex"]))

    s = None
    for _ in range(12):
        try:
            s = btuuid.connect(UUID)
            break
        except Exception as e:
            print("connect retry:", e)
            time.sleep(3)
    if s is None:
        print("could not connect"); return
    print("CONNECTED")
    s.settimeout(0.05)

    def emit(evs):
        for kind, v in evs:
            if kind == "attitude":
                print("  ATTITUDE roll=%+6.1f pitch=%+6.1f hdg=%5.1f turn=%+5.2f g=%4.2f stage=%d/%d%% st=%#06x"
                      % (v["roll"], v["pitch"], v["hdg"], v["turn"], v["norAcc"], v["stage"], v["pct"], v["status"]))
            elif kind == "pressure":
                print("  PRESSURE_ALT %.0f ft" % v)
            elif kind == "auth":
                print("  AUTH_CHALLENGE %s -> sent MD5 response" % v)
            elif kind == "msg":
                cxp, body = v
                print("  MSG %#06x [%d] %s" % (cxp, len(body), body[:24].hex(' ')))
            elif kind in ("sync", "resync"):
                print("  transport %s (device params %s)" % (kind.upper(), bytes(v).hex(' ')))
            elif kind in ("provision", "requests", "streaming"):
                print("  >> %s" % kind)

    out = cli.start()
    s.send(out)
    print("TX SYNC %s" % out.hex(' '))
    t0 = time.time()
    last_tick = 0
    while time.time() - t0 < secs:
        try:
            data = s.recv(4096)
        except Exception:
            data = b""
        if data:
            send, evs = cli.receive(data)
            emit(evs)
            if send:
                s.send(send)
        now = time.time()
        if now - last_tick > 0.1:
            last_tick = now
            tsend = cli.tick()
            if tsend:
                s.send(tsend)
    s.close()
    print("\n--- summary ---")
    print("final stage:", cli.stage)
    print("message counts by cxpId:", {hex(k): v for k, v in sorted(cli.counts.items())})


if __name__ == "__main__":
    main()
