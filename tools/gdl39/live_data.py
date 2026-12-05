"""Live Connext DATA driver: register app-layer message types, request streams,
and observe the GDL 39 streaming real data (GPS / attitude / traffic / weather).

Model (corrected): the GDL 39 data stream is the *unencrypted* Connext app layer.
No ECDH/AES. The real app (ConnextDevice) does:
    connext_cxp_new -> CXP_app_add(type) per supported id -> CXP_app_rqst[_mode](id)
    -> pump incoming/outgoing.
We mirror that: the emulated stack owns all wire framing (transport sync/ACK/seq),
so every byte we transmit is produced by the real library code.

SAFETY: we register/request only well-known DATA message ids from the library's own
CxpIdType enum (GPS/attitude/pressure/traffic/FIS-B). No firmware/settings command
ids are ever sent; the device is never fuzzed; all frames are lib-generated.

    py live_data.py [so_path] [seconds]
"""
import sys, time, struct, json, os
import btuuid
from connext_stack import ConnextStack

UUID = "58e1f790-aa26-11e3-a5e2-0800200c9a66"
DEFAULT_SO = r"C:\Users\tom\gdl39_work\libDCI_CONNEXT.so"
# app-embedded auth credential (user_id/token/E), derived offline from the APK's
# ConnextA/AesObfuscator (Google LVL). Kept out of the repo. See docs/tools.
AUTH_JSON = r"C:\Users\tom\gdl39_work\auth.json"

# (cxpId, name, how-to-request).  mode: 'prdc' = periodic stream, 'rqst' = one-shot.
REGISTER = [
    (0x1000, "PRODUCT_DATA",    "rqst"),
    (0x2000, "GPGGA_1HZ",       "prdc"),
    (0x2002, "GPRMC_1HZ",       "prdc"),
    (0x2100, "ATTITUDE_5HZ",    "prdc"),
    (0x2200, "PRESSURE_ALT_5HZ","prdc"),
    (0x3000, "ADSB_TRAFFIC",    "rqst"),
    (0x3010, "FISB_UPLINK",     "rqst"),
]


class FrameReader:
    def __init__(self, sock):
        self.s = sock; self.buf = bytearray()

    def pump(self, secs):
        t0 = time.time()
        while time.time() - t0 < secs:
            try:
                d = self.s.recv(4096)
            except Exception:
                continue
            if d:
                self.buf += d

    def frames(self):
        out = []
        while len(self.buf) >= 4:
            if self.buf[0] != 0xC0 or self.buf[1] != 0x01:
                self.buf.pop(0); continue
            n = self.buf[2] | (self.buf[3] << 8)
            if n < 8 or n > 4096:
                self.buf.pop(0); continue
            if len(self.buf) < n:
                break
            out.append(bytes(self.buf[:n])); del self.buf[:n]
        return out


def kind(f):
    if len(f) < 5:
        return "?"
    t = f[4]
    if t == 0x03:
        return "SYNC"
    if t == 0x02:
        return "ack" if f[2] == 8 else "DATA"
    return f"t{t:#x}"


def app_payloads(f):
    """For a transport DATA frame, return the app-layer payload (strip 8B hdr + 1B ck)."""
    if kind(f) != "DATA":
        return b""
    return f[8:-1]


def main():
    so = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_SO
    secs = float(sys.argv[2]) if len(sys.argv) > 2 else 45

    print("[*] building emulated stack ...")
    st = ConnextStack(so)
    print(f"    app {hex(st.app)} bonding {hex(st.bond)} transport {hex(st.tobj)}")

    print("[*] registering message types (CXP_app_add) ...")
    for cid, nm, _ in REGISTER:
        r = st.app_add(cid, 0)
        print(f"    add {nm:16s} {cid:#06x} -> {hex(r)}{'  (FAIL)' if not r else ''}")

    if os.path.exists(AUTH_JSON):
        a = json.load(open(AUTH_JSON))
        token = bytes.fromhex(a["token_hex"]); ebuf = bytes.fromhex(a["e_hex"])
        r = st.auth(a["user_id"], token, ebuf)
        print(f"[*] auth(user_id={a['user_id']}, token {len(token)}B, E {len(ebuf)}B) -> {hex(r)}"
              f"  faults={st.faults[:1]}")
    else:
        print(f"[!] no {AUTH_JSON}; proceeding WITHOUT auth (device will gate data)")

    print("[*] connecting ...")
    s = None
    for attempt in range(8):
        try:
            s = btuuid.connect(UUID); break
        except Exception as ex:
            print(f"    connect attempt {attempt+1} failed ({type(ex).__name__}); retrying ...")
            time.sleep(3)
    if s is None:
        print("[!] could not connect (device asleep / out of range / bonded to phone)"); return
    s.settimeout(0.2)
    rd = FrameReader(s)
    print("    CONNECTED")

    def send_pending(tag):
        for p in st.drain_all():
            print(f"    -> {kind(p):4s}: {p.hex(' ')}")
            s.send(p)

    # Control cxpIds that are handshake/auth/directory, not sensor data.
    CONTROL = {0x0, 0x1, 0x2, 0x3, 0x4}
    SENSOR = {0x2000: "GPGGA", 0x2002: "GPRMC", 0x2004: "GPGSA", 0x2010: "PVT",
              0x2100: "ATTITUDE", 0x2101: "ATTITUDE10", 0x2110: "ATT_SRC",
              0x2200: "PRESS_ALT", 0x2201: "BARO", 0x3000: "TRAFFIC",
              0x3001: "TRAFFIC_UF", 0x3010: "FISB", 0x1000: "PRODUCT"}

    def scan_cxpids(pl):
        """Heuristic: find 32-bit cxpId markers in an app payload for quick ID."""
        found = []
        for i in range(0, len(pl) - 3):
            v = pl[i] | (pl[i+1] << 8) | (pl[i+2] << 16) | (pl[i+3] << 24)
            if v in SENSOR:
                found.append(SENSOR[v])
        return found

    send_pending("init")
    requested = set()
    data_count = 0
    sensor_count = 0
    t0 = time.time()
    last_req = 0.0
    # Tight pump: read briefly, feed+ACK immediately, drain every cycle so the
    # transport's real-time ARQ (ACK/retransmit) stays healthy and never re-syncs.
    while time.time() - t0 < secs:
        rd.pump(0.05)
        for f in rd.frames():
            k = kind(f)
            st.feed(f)
            if k == "DATA":
                data_count += 1
                pl = app_payloads(f)
                ids = scan_cxpids(pl)
                if ids:
                    sensor_count += 1
                    print(f"<- DATA [{','.join(ids)}]: {pl.hex(' ')}")
            send_pending("f")
        now = time.time() - t0
        # request streams once auth has had time to complete; retry twice a second
        if now > 3.0 and now - last_req > 0.5 and len(requested) < len(REGISTER):
            last_req = now
            for cid, nm, mode in REGISTER:
                if cid in requested:
                    continue
                r = st.app_rqst_mode(cid, 1) if mode == "prdc" else st.app_rqst(cid)
                if r:
                    requested.add(cid)
                    print(f"[request OK @ {now:4.1f}s] {nm} {cid:#06x}")
            send_pending("req")
        send_pending("tick")
        st.new_data.clear()
    s.close()
    print(f"\n[*] done. device DATA frames: {data_count}  sensor frames: {sensor_count}  "
          f"requests OK: {sorted(hex(c) for c in requested)}")


if __name__ == "__main__":
    main()
