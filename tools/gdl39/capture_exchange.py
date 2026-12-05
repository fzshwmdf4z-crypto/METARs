"""Capture the full decoded Connext exchange (both directions) to build the Swift client.
Logs each transport frame as dir/type/flags/seq and its decoded app messages.

    py capture_exchange.py [so] [seconds]
"""
import sys, time, json, os, struct
import btuuid
from connext_stack import ConnextStack
from live_data import FrameReader, REGISTER, UUID, DEFAULT_SO, AUTH_JSON


def frame_hdr(f):
    # C0 01 len16 type flags seq hdrck ...
    return {"type": f[4], "flags": f[5], "seq": f[6], "payload": f[8:-1]}


def split_app(pl):
    out = []; i = 0
    while i + 8 <= len(pl):
        if pl[i] != 0x01:
            i += 1; continue
        total = pl[i+1] | (pl[i+2] << 8)
        if total < 8 or i + total > len(pl):
            break
        typ = pl[i+3]
        cxp = pl[i+4] | (pl[i+5] << 8) | (pl[i+6] << 16) | (pl[i+7] << 24)
        body = pl[i+8:i+total]
        out.append((typ, cxp, body))
        i += total
    return out


def show(dir_, f, logf):
    h = frame_hdr(f)
    tname = {0x02: "DATA", 0x03: "SYNC"}.get(h["type"], hex(h["type"]))
    line = f"{dir_} {tname} flags={h['flags']} seq={h['seq']} paylen={len(h['payload'])}"
    print(line); logf.write(line + "\n")
    for typ, cxp, body in split_app(bytes(h["payload"])):
        m = f"      app type={typ:#x} cxpId={cxp:#06x} body[{len(body)}]={bytes(body).hex(' ')}"
        print(m); logf.write(m + "\n")
    if h["type"] == 0x03:
        m = f"      SYNC payload = {bytes(h['payload']).hex(' ')}"
        print(m); logf.write(m + "\n")
    logf.flush()


def main():
    so = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_SO
    secs = float(sys.argv[2]) if len(sys.argv) > 2 else 25
    st = ConnextStack(so)
    logf = open(r"C:\Users\tom\gdl39_work\exchange.log", "w")
    for cid, nm, _ in REGISTER:
        st.app_add(cid, 0)
    a = json.load(open(AUTH_JSON))
    st.auth(a["user_id"], bytes.fromhex(a["token_hex"]), bytes.fromhex(a["e_hex"]))
    s = None
    for _ in range(10):
        try: s = btuuid.connect(UUID); break
        except Exception: time.sleep(3)
    if s is None:
        print("no connect"); return
    s.settimeout(0.2); rd = FrameReader(s)
    print("CONNECTED"); logf.write("CONNECTED\n")

    def drain():
        for p in st.drain_all():
            show("TX->", p, logf)
            s.send(p)

    drain()
    t0 = time.time(); requested = set()
    while time.time() - t0 < secs:
        rd.pump(0.05)
        for f in rd.frames():
            show("RX<-", f, logf)
            st.feed(f); drain()
        now = time.time() - t0
        if now > 3 and len(requested) < len(REGISTER):
            for cid, nm, mode in REGISTER:
                if cid in requested: continue
                r = st.app_rqst_mode(cid, 1) if mode == "prdc" else st.app_rqst(cid)
                if r: requested.add(cid)
            drain()
        drain()
    s.close()
    print("done; log at exchange.log"); logf.close()


if __name__ == "__main__":
    main()
