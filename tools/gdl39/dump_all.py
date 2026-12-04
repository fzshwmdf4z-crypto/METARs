"""GDL 39 live data dump — two interfaces.

  --serial [PORT]   Legacy Blowfish protocol over a Windows Bluetooth COM port (default COM5).
                    Full handshake + decode: firmware, serial, GPS, traffic, ownship. WORKS.
  --connext [MAC]   Garmin Connext over the custom RFCOMM service 58e1f790-… (ECDH + AES).
                    UNDER CONSTRUCTION — this is where roll/pitch/yaw (AHRS) lives. Currently
                    decodes the transport framing; bonding/crypto/message decode are being built out.

Examples (Windows Python — WSL can't open Bluetooth):
  py dump_all.py --serial COM5 --seconds 16
  py dump_all.py --connext --seconds 12
  py dump_all.py COM5                 # back-compat: bare port = serial mode

Keep the iPhone / Garmin Pilot / ForeFlight disconnected from the GDL 39 while testing
(it talks to one host at a time).
"""
import sys, time, struct, argparse, math

# ============================================================ SERIAL (legacy, working)
import gdl39_probe as g

class Dump(g.Client):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.gpgga = None; self.gprmc = None
        self.ownship = None; self.targets = []; self.traffic_time = None
        self.gstations = None; self.raw = {}
    def handle(self, p):
        if p.key not in self.raw: self.raw[p.key] = bytes(p.payload)
        if p.key == "0_307":
            s = bytes(p.payload).decode('ascii', 'replace').strip()
            if s.startswith("$GPGGA"): self.gpgga = s
            elif s.startswith("$GPRMC"): self.gprmc = s
        super().handle(p)
    def show_traffic(self, t):
        self.parse_traffic(bytes(t))
    def parse_traffic(self, t):
        try:
            o = 30
            lat, lon = struct.unpack_from("<dd", t, o); o += 16
            gs, trk, hdg, palt, galt = struct.unpack_from("<fffff", t, o); o += 20
            o += 16
            addr = struct.unpack_from("<I", t, o)[0]; o += 4; o += 1
            call = t[o:o+8].split(b'\x00')[0].decode('ascii', 'replace'); o += 8
            o += 8
            o += 3 + 4 + 1 + 1
            self.traffic_time = (t[22], t[23], struct.unpack_from("<H", t, 24)[0],
                                 struct.unpack_from("<H", t, 26)[0], t[28], t[29])
            self.ownship = dict(lat=lat*180/math.pi, lon=lon*180/math.pi, gs=gs, track=trk,
                                heading=hdg, palt=palt, galt=galt, callsign=call)
            ntg = struct.unpack_from("<I", t, o)[0]; o += 4
            tgts = []
            while len(t) - o > 4:
                try:
                    tid, taddr = struct.unpack_from("<II", t, o); o += 8
                    o += 1; link = t[o]; o += 1; o += 1; airborne = t[o]; o += 1
                    stateAge = struct.unpack_from("<f", t, o)[0]; o += 4; o += 4
                    o += 3 + 2 + 1
                    tlat, tlon = struct.unpack_from("<dd", t, o); o += 16
                    o += 4
                    tpalt, tgalt, ralt = struct.unpack_from("<fff", t, o); o += 12
                    o += 4
                    ttrk, dist = struct.unpack_from("<ff", t, o); o += 8; o += 4
                    tspd = struct.unpack_from("<f", t, o)[0]; o += 4; o += 8
                    fpm = struct.unpack_from("<f", t, o)[0]; o += 4; o += 16
                    o += 5
                    alert = t[o]; o += 1; emitter = t[o]; o += 1; o += 4
                    tisb = t[o]; o += 1; o += 8
                    tcall = t[o:o+8].split(b'\x00')[0].decode('ascii', 'replace'); o += 8; o += 8 + 4
                    tgts.append(dict(id=tid, addr=taddr, lat=tlat*180/math.pi, lon=tlon*180/math.pi,
                        palt=tpalt, galt=tgalt, ralt=ralt, track=ttrk, gs=tspd, vs=fpm, dist=dist,
                        tisb=bool(tisb), airborne=bool(airborne), alert=alert, emitter=emitter,
                        callsign=tcall, stateAge=stateAge))
                except Exception:
                    break
            self.targets = tgts
        except Exception as e:
            print("traffic parse err:", e)

def run_serial(port, seconds):
    c = Dump(port, 115200)
    t0 = time.time()
    while time.time() - t0 < 1.5:
        d = c.ser.read(4096)
        if d:
            for p in c.dec.feed(d, c.big): c.handle(p)
    c.send(10, b"\xb2\x00"); c.send(249); c.set_stage(1, "proactive")
    c.run(seconds)

    def emit(label, v): print(f"{label:<22}: {v}")
    print("\n################ GDL39 DATA DUMP (serial / legacy) ################")
    print("\n--- IDENTITY ---")
    rv = c.remote_version
    if rv:
        txt = bytes(x for x in rv[4:] if 32 <= x < 127 or x == 0)
        for part in txt.split(b'\x00'):
            if part: emit("firmware", part.decode())
    emit("serial/unit id", struct.unpack('<I', c.remote_id)[0] if len(c.remote_id) >= 4 else '?')

    print("\n--- GPS (NMEA 0_307) ---")
    emit("raw GPGGA", c.gpgga)
    emit("raw GPRMC", c.gprmc)
    if c.gpgga:
        f = c.gpgga.split(',')
        def dm(v, h, deg):
            if not v: return None
            d = int(v[:deg]); m = float(v[deg:]); x = d + m/60
            return -x if h in ('S', 'W') else x
        emit("  UTC time", f[1]); emit("  latitude", dm(f[2], f[3], 2)); emit("  longitude", dm(f[4], f[5], 3))
        emit("  fix quality", f[6]); emit("  satellites", f[7]); emit("  HDOP", f[8])
        emit("  altitude MSL (m)", f[9]); emit("  geoid sep (m)", f[11])
    if c.gprmc:
        f = c.gprmc.split(',')
        emit("  status", f[2]); emit("  speed (knots)", f[7]); emit("  course (deg true)", f[8])
        emit("  date (ddmmyy)", f[9]); emit("  mag var", (f[10]+f[11]) if len(f) > 11 else None)

    print("\n--- OWNSHIP (TRAFFIC_STATE) ---")
    if c.traffic_time:
        mo, dy, yr, hr, mi, sc = c.traffic_time
        emit("timestamp", f"{yr}-{mo:02}-{dy:02} {hr:02}:{mi:02}:{sc:02}Z")
    if c.ownship:
        o = c.ownship
        emit("latitude (deg)", f"{o['lat']:.6f}"); emit("longitude (deg)", f"{o['lon']:.6f}")
        emit("ground speed (kt)", f"{o['gs']:.1f}"); emit("track (deg)", f"{o['track']:.1f}")
        emit("heading (deg)", f"{o['heading']:.1f}"); emit("pressure alt (ft)", f"{o['palt']:.0f}")
        emit("geometric alt (ft)", f"{o['galt']:.0f}"); emit("callsign", repr(o['callsign']))

    print(f"\n--- TRAFFIC TARGETS ({len(c.targets)}) ---")
    for t in c.targets:
        print(f"  id={t['id']} addr={t['addr']:06X} call={t['callsign']!r} "
              f"lat={t['lat']:.5f} lon={t['lon']:.5f} palt={t['palt']:.0f}ft galt={t['galt']:.0f}ft "
              f"relAlt={t['ralt']:.0f}ft trk={t['track']:.0f} gs={t['gs']:.0f}kt vs={t['vs']:.0f}fpm "
              f"dist={t['dist']:.2f}NM tisb={t['tisb']} airborne={t['airborne']} alert={t['alert']} emitter={t['emitter']}")

    print("\n--- GROUND STATIONS ---")
    print("  (count reported inline in log as 'ground stations: N')")
    print("\n--- RAW SAMPLES OF EVERY MESSAGE KEY SEEN ---")
    for k in sorted(c.raw): emit(k, g.hx(c.raw[k], 32))
    print("\n--- ATTITUDE (roll/pitch/yaw) ---")
    print("  NOT PRESENT on legacy SPP channel. Attitude is Connext only — use --connext.")

# ============================================================ CONNEXT (ECDH+AES, building out)
CONNEXT_UUID = "58e1f790-aa26-11e3-a5e2-0800200c9a66"

class ConnextTransport:
    """GDL 39 Connext RFCOMM transport framing.

    Frame on the wire:
        C0 | type(1) | len16 LE | payload… | checksum(1)
    where len16 is the TOTAL frame length (including the C0 flag and the checksum), and
    checksum = two's complement of the sum of every byte before it (the C0 included).

    Verified against the live hello:
        c0 01 16 00 03 01 00 25 40 02 01 00 04 10 27 ff ff <counter32> <cksum>
    """
    FLAG = 0xC0

    def __init__(self):
        self.buf = bytearray()

    @staticmethod
    def checksum(frame_without_cksum):
        return (-sum(frame_without_cksum)) & 0xFF

    def feed(self, data):
        self.buf += data
        out = []
        while self.buf:
            if self.buf[0] != self.FLAG:          # resync to a flag byte
                i = self.buf.find(self.FLAG)
                if i < 0:
                    self.buf.clear(); break
                del self.buf[:i]
            if len(self.buf) < 4:
                break
            total = self.buf[2] | (self.buf[3] << 8)
            if total < 5 or total > 8192:         # implausible length: drop this flag, resync
                del self.buf[0]; continue
            if len(self.buf) < total:
                break
            frame = bytes(self.buf[:total]); del self.buf[:total]
            out.append(self.parse(frame))
        return out

    @classmethod
    def parse(cls, frame):
        return dict(type=frame[1], length=frame[2] | (frame[3] << 8),
                    payload=frame[4:-1], checksum=frame[-1],
                    ok=(cls.checksum(frame[:-1]) == frame[-1]), raw=frame)

    @classmethod
    def build(cls, type_, payload):
        """Build a framed Connext transport message (for sending during bonding)."""
        body = bytes([cls.FLAG, type_]) + struct.pack("<H", len(payload) + 5) + bytes(payload)
        return body + bytes([cls.checksum(body)])


def run_connext(mac, seconds, send_bonding=False):
    import btuuid
    if mac:
        btuuid.ADDR = int(mac.replace(":", ""), 16)
    try:
        s = btuuid.connect(CONNEXT_UUID)
    except OSError as e:
        print(f"Connext connect failed: {e}")
        print("Is the GDL 39 on, in range, and not connected to another device?")
        return
    print(f"Connected to Connext service {CONNEXT_UUID} on {btuuid.ADDR:012X}")
    tr = ConnextTransport()
    seen = {}            # key -> (sample frame, count)
    s.settimeout(0.3)
    t0 = time.time()
    frames = 0
    while time.time() - t0 < seconds:
        try:
            d = s.recv(4096)
        except Exception:
            continue
        if not d:
            print("connection closed by device"); break
        for f in tr.feed(d):
            frames += 1
            key = f"type{f['type']:02X}_len{f['length']}"
            if key not in seen:
                seen[key] = [f, 0]
                print(f"{time.time()-t0:6.2f} NEW {key}{'' if f['ok'] else ' BADSUM'}  "
                      f"payload[{len(f['payload'])}]={f['payload'].hex(' ')}")
            seen[key][1] += 1
    s.close()

    print("\n################ CONNEXT DUMP ################")
    print(f"frames received: {frames} ({len(seen)} distinct)")
    print("\n--- DISTINCT TRANSPORT FRAMES ---")
    for k in sorted(seen):
        f, n = seen[k]
        print(f"  {k}  x{n}  cksum={'ok' if f['ok'] else 'BAD'}  payload={f['payload'].hex(' ')}")
    print("\n--- STATUS ---")
    print("  Transport framing: implemented & checksum-verified.")
    print("  Next: ECDH P-256 bonding -> passkey -> AES session -> message decode (incl. AHRS).")
    print("\n--- ATTITUDE (roll/pitch/yaw) ---")
    print("  Pending the AES session. Lives in CXP_ID_ATTITUDE_OUT_5HZ/10HZ once decrypted.")

# ============================================================ CLI
def main():
    ap = argparse.ArgumentParser(description="GDL 39 dump: --serial (legacy, works) or --connext (building out)")
    grp = ap.add_mutually_exclusive_group()
    grp.add_argument("--serial", nargs="?", const="COM5", metavar="PORT",
                     help="legacy Blowfish over a COM port (default COM5)")
    grp.add_argument("--connext", nargs="?", const="", metavar="MAC",
                     help="Connext RFCOMM (optional device MAC as hex, e.g. 148F21A2874D)")
    ap.add_argument("port", nargs="?", default=None, help="back-compat: COM port (serial mode)")
    ap.add_argument("--seconds", type=float, default=12)
    a = ap.parse_args()

    if a.connext is not None:
        run_connext(a.connext, a.seconds)
    else:
        run_serial(a.serial or a.port or "COM5", a.seconds)

if __name__ == "__main__":
    main()
