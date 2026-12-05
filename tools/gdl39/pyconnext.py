"""Pure-Python Connext RFCOMM client for the GDL 39 — NO emulator, NO libDCI_CONNEXT.so.

A faithful port of Sources/ConnextClient.swift (the RFCOMM transport path) + Sources/ConnextProtocol.swift:
transport C0/ARQ framing (SYNC / DATA / ACK, seq + cumulative-ack), app-message framing, MD5 auth, the
hello -> advertise -> auth -> provision -> requests handshake, and attitude/pressure decode. This is the
first real-hardware exercise of our hand-rolled transport ARQ (the earlier captures were emulator-driven),
so it double-checks the Swift logic against the live device.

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
    out, i = [], 0
    while i + 8 <= len(pl):
        if pl[i] != 0x01:
            i += 1
            continue
        total = pl[i + 1] | (pl[i + 2] << 8)
        if total < 8 or i + total > len(pl):
            break
        typ = pl[i + 3]
        cxp = pl[i + 4] | (pl[i + 5] << 8) | (pl[i + 6] << 16) | (pl[i + 7] << 24)
        out.append((typ, cxp, bytes(pl[i + 8:i + total])))
        i += total
    return out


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


# ---- client (ports ConnextClient.swift transport path) --------------------
class Client:
    def __init__(self, token, eblob):
        self.token, self.eblob = token, eblob
        self.reader = FrameReader()
        self.txSeq = 1
        self.rxExpected = 1
        self.outstanding = None          # (seq, bytes, sentAt)
        self.queue = []                  # app-record byte blobs (stop-and-wait)
        self.stage = "idle"
        self.sawDeviceData = False
        self.requestsSent = False
        self.counts = {}

    def start(self):
        ms = int(time.time() * 1000) & 0xFFFF
        payload = [0x01, 0x03, 0x01, 0x00, 0x04, 0xDC, 0x05, 0x96, 0x00, ms & 0xFF, ms >> 8, 0x00, 0x00]
        return enc_frame(T_SYNC, 1, 0, payload)

    def ack_frame(self):
        return enc_frame(T_DATA, self.rxExpected, (self.txSeq - 1) & 0xFF, [])

    def _enqueue(self, msgs):
        blob = b"".join(enc_app(*m) for m in msgs)
        self.queue.append(blob)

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
            self.rxExpected = 1
            self.txSeq = 1
            self.outstanding = None
            self.queue = []
            self.sawDeviceData = False
            self.requestsSent = False
            self.stage = "helloed"
            self._enqueue([(0x02, 0, [0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x14])])  # hello
            events.append(("sync", bytes(f["payload"])))
            send += self.ack_frame()
            return send

        # DATA frame — a frame at the expected seq consumes it even if empty.
        accepted = False
        if f["seq"] == self.rxExpected:
            accepted = True
            self.rxExpected = (self.rxExpected + 1) & 0xFF
            if f["payload"]:
                self._process(split_app(f["payload"]), events)
        if accepted and not self.queue and self.outstanding is None:
            send += self.ack_frame()
        return send

    def _process(self, msgs, events):
        for typ, cxp, body in msgs:
            self.counts[cxp] = self.counts.get(cxp, 0) + 1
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
            elif cxp in (0x2000, 0x2002, 0x1000, 0x3000, 0x3010):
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
        if self.stage == "authed" and any(c == 0x0004 or (c == 0 and len(bd) > 100) for _, c, bd in msgs):
            directory_echo = [
                0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00,
                0x00, 0x10, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x02, 0x20, 0x00, 0x00,
                0x00, 0x21, 0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x00, 0x30, 0x00, 0x00, 0x10, 0x30, 0x00, 0x00,
                0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]
            self._enqueue([
                (0x02, 0, [0x04, 0x00, 0x00, 0x00, 0x00]),
                (0x0c, 0, directory_echo),
                (0x0c, 0x0001, list(self.eblob)),
            ])
            self.stage = "provisioned"
            events.append(("provision", None))
        if self.stage == "provisioned" and not self.requestsSent:
            self.requestsSent = True
            body = [
                0x01,
                0x00, 0x10, 0x00, 0x00,
                0x00, 0x00, 0x20, 0x00, 0x00, 0x01,
                0x00, 0x00, 0x02, 0x20, 0x00, 0x00, 0x01,
                0x00, 0x00, 0x00, 0x21, 0x00, 0x00, 0x01,
                0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x01,
                0x00, 0x01, 0x00, 0x30, 0x00, 0x00, 0x01,
                0x10, 0x30, 0x00, 0x00]
            self._enqueue([(0x02, 0, body)])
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
