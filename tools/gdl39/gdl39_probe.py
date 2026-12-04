"""GDL 39 protocol probe over Bluetooth SPP (Windows COM port).

A test harness for the protocol implemented in Sources/GDL39Protocol.swift and
Sources/GDL39Manager.swift. It follows the community reference
(github.com/daedalus/gdl39) and logs every packet so we can see where the handshake stalls.

Run with Windows Python (WSL can't open Bluetooth COM ports):
    py -m pip install --user pyserial
    py gdl39_probe.py COM5 --seconds 60
"""
import argparse
import struct
import sys
import time
import zlib

import serial

from blowfish_tables import P as BF_P, S0, S1, S2, S3

DLE, ETX = 0x10, 0x03
IDENTITY_TEXT = b"Abcdef Ghijk"
KEY1 = bytes([90, 107, 15, 126, 0xCB, 50, 85, 0xAA])
ACK_KEYS = {"255_", "10_", "253_", "249_", "0_305", "0_32", "0_33", "0_34", "0_309"}
PACKET_SIZE_FINALIZE_RAW = bytes([0x10, 0x0A, 0x02, 0x00, 0x3A, 0x00, 0xBA, 0x10, 0x03])
TRAFFIC_TYPE = 21
GROUND_STATION_TYPE = 20

T0 = time.time()


def log(msg):
    print(f"{time.time() - T0:7.2f} {msg}", flush=True)


def hx(b, n=48):
    s = " ".join(f"{x:02X}" for x in b[:n])
    return s + (f" …(+{len(b) - n})" if len(b) > n else "")


# ---------------------------------------------------------------- Blowfish (reduced rounds)

class ReducedBlowfish:
    def __init__(self, key, rounds=16):
        assert 8 <= len(key) <= 56
        self.rounds = rounds
        self.p = list(BF_P)
        self.s = [list(S0), list(S1), list(S2), list(S3)]
        kl, j = len(key), 0
        for i in range(rounds + 2):
            t = (key[j] << 24) | (key[(j + 1) % kl] << 16) | (key[(j + 2) % kl] << 8) | key[(j + 3) % kl]
            self.p[i] ^= t
            j = (j + 4) % kl
        l = r = 0
        for i in range(0, rounds + 1, 2):
            l, r = self._crypt(l, r)
            self.p[i], self.p[i + 1] = l, r
        for box in range(4):
            for k in range(0, 256, 2):
                l, r = self._crypt(l, r)
                self.s[box][k], self.s[box][k + 1] = l, r

    def _f(self, x):
        s = self.s
        return ((((s[0][x >> 24] + s[1][(x >> 16) & 0xFF]) & 0xFFFFFFFF) ^ s[2][(x >> 8) & 0xFF]) + s[3][x & 0xFF]) & 0xFFFFFFFF

    def _crypt(self, l, r):
        l ^= self.p[0]
        for i in range(1, self.rounds + 1):
            l, r = r ^ self.p[i] ^ self._f(l), l
        r ^= self.p[self.rounds + 1]
        return r, l

    def encrypt(self, block):
        l, r = struct.unpack(">II", bytes(block))
        return struct.pack(">II", *self._crypt(l, r))


def handshake_signature(remote_version, dt, remote_id, p305):
    base = bytes(remote_version[2:4]) + bytes([dt[24], dt[25], dt[22], dt[23], dt[26], dt[28]]) \
        + bytes(remote_id[0:4]) + bytes(remote_version[0:2]) + bytes(p305[2:4])
    log(f"   crypt base: {hx(base)}")
    bf = ReducedBlowfish(base, 16)
    text = IDENTITY_TEXT.ljust(56, bytes([165]))
    cipher = b"".join(bf.encrypt(text[i:i + 8][::-1])[::-1] for i in range(0, 56, 8))
    bf2 = ReducedBlowfish(cipher, 11)
    return bf2.encrypt(KEY1[::-1])[::-1]


# ---------------------------------------------------------------- framing

def encode(pid, payload=b"", ext=0, big=False):
    payload = bytes(payload)
    n = len(payload) + (2 if pid == 0 else 0)
    a = bytearray([pid, n & 0xFF])
    if big:
        a.append(n >> 8)
    if pid == 0:
        a += bytes([ext & 0xFF, ext >> 8])
    a += payload
    a.append((-sum(a)) & 0xFF)
    out = bytearray([DLE])
    for b in a:
        out.append(b)
        if b == DLE:
            out.append(DLE)
    out += bytes([DLE, ETX])
    return bytes(out)


class Packet:
    def __init__(self, pid, ext, payload, fmt, ok):
        self.id, self.ext, self.payload, self.fmt, self.ok = pid, ext, payload, fmt, ok

    @property
    def key(self):
        return f"0_{self.ext}" if self.id == 0 else f"{self.id}_"


def parse_body(b, big):
    """Parse an unstuffed frame body. Tries the expected length format first and the other one
    as a fallback (so we notice when the device switches length width)."""
    def attempt(big_):
        hdr = 3 if big_ else 2
        if len(b) < hdr + 1:
            return None
        n = b[1] | (b[2] << 8 if big_ else 0)
        if hdr + n + 1 != len(b):
            return None
        pid = b[0]
        body = b[hdr:hdr + n]
        ext = 0
        if pid == 0:
            if n < 2:
                return None
            ext = body[0] | (body[1] << 8)
            body = body[2:]
        ok = (sum(b) & 0xFF) == 0
        return Packet(pid, ext, bytes(body), "L16" if big_ else "L8", ok)

    return attempt(big) or attempt(not big)


class Decoder:
    def __init__(self):
        self.state, self.body = 0, bytearray()

    def feed(self, data, big):
        out = []
        for c in data:
            if self.state == 0:
                if c == DLE:
                    self.state, self.body = 1, bytearray()
            elif self.state == 1:
                if c == DLE:
                    self.state = 2
                else:
                    self.body.append(c)
            else:
                if c == DLE:
                    self.body.append(DLE)
                    self.state = 1
                elif c == ETX:
                    p = parse_body(bytes(self.body), big)
                    if p:
                        out.append(p)
                    else:
                        log(f"!! unparseable frame: {hx(self.body)}")
                    self.state = 0
                else:
                    self.body = bytearray([c])
                    self.state = 1
        return out


# ---------------------------------------------------------------- client

class Client:
    def __init__(self, port, baud):
        self.ser = serial.Serial(port, baud, timeout=0.05)
        self.dec = Decoder()
        self.big = False
        self.stage = 0
        self.seen = set()
        self.remote_version = b""
        self.remote_id = b""
        self.p305 = b""
        self.traffic = None
        self.finalize_acks = 0
        self.transfers = {}
        self.gps_lines = 0
        self.last_traffic_req = 0
        self.last_ground_req = 0

    def send(self, pid, payload=b"", ext=0):
        frame = encode(pid, payload, ext, self.big)
        key = f"0_{ext}" if pid == 0 else f"{pid}"
        log(f"-> {key:7} {hx(payload)}")
        self.ser.write(frame)

    def send_raw(self, b):
        log(f"-> RAW     {hx(b)}")
        self.ser.write(b)

    def ack(self, p):
        payload = bytes([0, 0, p.ext & 0xFF, p.ext >> 8]) if p.id == 0 else bytes([p.id, 0])
        self.send(6, payload)

    def request_file(self, ftype, path):
        self.send(0, bytes([0, 0, 0xCE, 0x02, 0, 0, ftype, 0, 0, 0, 0, 0, 0, 0]) + path.encode(), ext=0)

    def set_stage(self, s, why):
        log(f"== stage {self.stage} -> {s}: {why}")
        self.stage = s

    # ---- inbound
    def handle(self, p):
        flag = "" if p.ok else " BADSUM"
        if p.fmt != ("L16" if self.big else "L8"):
            flag += f" (len fmt {p.fmt})"
        log(f"<- {p.key:7} {hx(p.payload)}{flag}")

        if p.key in ACK_KEYS:
            self.ack(p)
        self.seen.add(p.key)

        if p.key == "249_":
            self.send(255, bytes([0x42, 0x00, 0x13, 0x00]) + IDENTITY_TEXT + b"\x00")
        elif p.key == "0_305":
            self.p305 = p.payload
        elif p.key == "0_32":
            self.send(0, bytes([0xDE, 0xAD, 0xBE, 0xEF]), ext=33)
        elif p.key == "0_33":
            if self.stage == 2:
                self.remote_id = p.payload
        elif p.key == "0_307":
            self.gps_lines += 1
            log(f"   GPS: {p.payload.decode('ascii', 'replace').strip()}")
        elif p.key == "0_1":
            self.file_header(p.payload)
        elif p.key == "0_2":
            self.file_data(p.payload)

        s = self.stage
        if s == 0 and p.id == 10 and p.payload[:1] == b"\xb2":
            self.send(10, b"\xb2\x00")
            self.send(249)
            self.set_stage(1, "got 10/178 wake, sent 10/178 + 249 inquiry")
        elif s == 1 and p.id == 255:
            self.remote_version = p.payload
            log(f"   remote version/text: {p.payload!r}")
            self.send(0, ext=32)
            self.request_file(TRAFFIC_TYPE, "/RAM/TRAFFIC_STATE")
            self.set_stage(2, "got 255, sent 0/32 + traffic request")
        elif s in (2, 3):
            self.try_auth()
        elif s == 4 and p.key == "0_34":
            self.set_stage(10, "AUTHENTICATED; requesting 2048 byte packets")
            self.send(0, b"\x00\x08", ext=16)
        elif s == 10 and p.key == "0_17":
            self.ack(p)
            self.send_raw(PACKET_SIZE_FINALIZE_RAW)
            self.set_stage(11, "got 0/17, finalizing packet size")
        elif s == 11:
            if p.id == 6 and 10 in p.payload[:2]:
                self.finalize_acks += 1
            if self.finalize_acks >= 4:
                self.big = True
                self.set_stage(20, "packet size switched; enabling GPS + traffic")
                self.send(0, b"\x01", ext=309)
                self.send(0, b"\x01\x03", ext=306)
                self.request_file(TRAFFIC_TYPE, "/RAM/TRAFFIC_STATE")
                self.last_traffic_req = time.time()
            else:
                self.send_raw(PACKET_SIZE_FINALIZE_RAW)

    def try_auth(self):
        missing = [k for k in ("249_", "0_32", "0_305") if k not in self.seen]
        if self.traffic is None:
            missing.append("traffic")
        if missing:
            return
        sig = handshake_signature(self.remote_version, self.traffic, self.remote_id, self.p305)
        self.send(0, sig, ext=34)
        self.set_stage(4, "sent 0/34 signature")

    def file_header(self, m):
        if len(m) < 17:
            return
        ftype, handle = m[14], m[16]
        size = struct.unpack_from("<I", m, 2)[0]
        log(f"   file header: type {ftype} handle {handle} size {size}")
        if size == 0:
            return
        self.transfers[handle] = [ftype, size, bytearray()]
        self.send(0, bytes([1, 0, handle, 0, 0, 0, 0, 0]), ext=8)

    def file_data(self, m):
        if len(m) < 6:
            return
        self.send(0, bytes([2, 0]) + m[:6], ext=8)
        tr = self.transfers.get(m[0])
        if not tr:
            return
        tr[2] += m[6:]
        if len(tr[2]) < tr[1]:
            return
        del self.transfers[m[0]]
        ftype, raw = tr[0], bytes(tr[2][:tr[1]])
        log(f"   file complete: type {ftype}, {len(raw)} bytes")
        if ftype == TRAFFIC_TYPE:
            try:
                plain = zlib.decompress(raw)
            except zlib.error as e:
                log(f"   traffic inflate failed: {e}")
                return
            if self.traffic is None:
                self.traffic = plain
                self.try_auth()
            self.show_traffic(plain)
        elif ftype == GROUND_STATION_TYPE:
            try:
                plain = zlib.decompress(raw)
            except zlib.error:
                plain = raw
            log(f"   ground stations: {plain[0] if plain else '?'}")

    def show_traffic(self, t):
        if len(t) < 30 + 16:
            log(f"   traffic short ({len(t)}B): {hx(t)}")
            return
        mo, dy, yr, hr, mi, sc = t[22], t[23], struct.unpack_from("<H", t, 24)[0], \
            struct.unpack_from("<H", t, 26)[0], t[28], t[29]
        lat, lon = struct.unpack_from("<dd", t, 30)
        n = struct.unpack_from("<I", t, 0x70)[0] if len(t) >= 0x74 else 0
        log(f"   traffic: {yr}-{mo:02}-{dy:02} {hr:02}:{mi:02}:{sc:02}Z own {lat * 57.29578:.5f},{lon * 57.29578:.5f}"
            f" targets {n} ({len(t)}B)")

    def run(self, seconds):
        end = time.time() + seconds
        while time.time() < end:
            data = self.ser.read(4096)
            if data:
                for p in self.dec.feed(data, self.big):
                    self.handle(p)
            now = time.time()
            if self.stage == 20:
                if now - self.last_traffic_req > 3:
                    self.request_file(TRAFFIC_TYPE, "/RAM/TRAFFIC_STATE")
                    self.last_traffic_req = now
                if now - self.last_ground_req > 10:
                    self.request_file(GROUND_STATION_TYPE, "/RAM/GROUND_STATION_LOG")
                    self.last_ground_req = now
        log(f"done: stage {self.stage}, GPS sentences {self.gps_lines}, seen {sorted(self.seen)}")


def selftest():
    # Standard Blowfish test vector (Schneier): key 00*8, plaintext 00*8 -> 4EF997456198DD78
    c = ReducedBlowfish(bytes(8)).encrypt(bytes(8))
    assert c.hex().upper() == "4EF997456198DD78", c.hex()
    c = ReducedBlowfish(bytes.fromhex("FEDCBA9876543210")).encrypt(bytes.fromhex("0123456789ABCDEF"))
    assert c.hex().upper() == "0ACEAB0FC6A0A28D", c.hex()
    assert encode(10, b"\xb2\x00") == bytes.fromhex("100A02B200421003")
    assert encode(0x0A, b"\x3a\x00", big=True) == PACKET_SIZE_FINALIZE_RAW
    print("selftest ok")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("port", nargs="?", default="COM5")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--seconds", type=float, default=60)
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args()
    selftest()
    if not a.selftest:
        Client(a.port, a.baud).run(a.seconds)
