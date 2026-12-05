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

    send_pending("init")
    requested = set()
    data_count = 0
    t0 = time.time()
    rnd = 0
    while time.time() - t0 < secs:
        rnd += 1
        rd.pump(1.0)
        for f in rd.frames():
            k = kind(f)
            print(f"R{rnd} <- {k:4s} seq={f[6] if len(f)>6 else -1} flags={f[5] if len(f)>5 else -1:#x}: {f.hex(' ')}")
            st.feed(f)
            if st.faults:
                print(f"       [feed fault {st.faults[:1]}]")
            if k == "DATA":
                data_count += 1
                pl = app_payloads(f)
                print(f"       app-payload: {pl.hex(' ')}")
            send_pending(f"R{rnd}")
        # once the link has settled (a couple rounds), start requesting streams;
        # retry each until the request succeeds (type negotiated with the device).
        if rnd >= 2:
            for cid, nm, mode in REGISTER:
                if cid in requested:
                    continue
                r = st.app_rqst_mode(cid, 1) if mode == "prdc" else st.app_rqst(cid)
                if r:
                    requested.add(cid)
                    print(f"R{rnd} [request OK] {nm} {cid:#06x} ({mode}) -> {hex(r)}")
                    send_pending(f"R{rnd}-req")
        send_pending(f"R{rnd}-tick")
        if st.new_data:
            for ev in st.new_data:
                print(f"R{rnd} [NEW DATA] args={[hex(x) for x in ev]}")
            st.new_data.clear()
    s.close()
    print(f"\n[*] done. data frames from device: {data_count}  requests OK: "
          f"{sorted(hex(c) for c in requested)}")


if __name__ == "__main__":
    main()
