"""Live GDL 39 Connext viewer - connect over RFCOMM and show DECODED data.

Two display modes:
  dashboard (default): an ASCII dashboard - connection/handshake status, device fw/serial, toggleable
                       stream subscriptions, attitude + air-data, GPS, and FIS-B / TIS-B status boxes.
  log                : the original rolling one-line-per-message log.

Two backends:
  default   : NO emulator -- the pure-Python pyconnext.Client does the whole thing (transport ARQ, MD5
              auth, provision, subscriptions, confirm). This is the reference for the iOS client.
  --hybrid  : Garmin's own library under emulation does the handshake (byte-perfect transport/ARQ), then
              a pure-Python stop-and-wait confirm loop streams in real time.

Runs under Windows Python (needs ws2_32 Bluetooth sockets via btuuid; keys via msvcrt).

    python.exe live_view.py            # dashboard, emulator-free (default)
    python.exe live_view.py l          # rolling log, emulator-free
    python.exe live_view.py --hybrid   # dashboard, hybrid emulator backend
    python.exe live_view.py --hybrid l 120   # rolling log, hybrid, stop after 120 s
    python.exe live_view.py --help     # full option menu  (also: ?  -h)

Keys (either view):  1 GPS  2 Attitude  3 Pressure  4 Traffic/TIS-B  5 FIS-B weather
                     l = log view   d = dashboard view   q = quit
(Traffic and FIS-B are OFF by default: they arrive as large frames the emulator decodes slowly.)

SAFETY: only well-known read-only stream ids are requested; no firmware/settings ids; never fuzzed.
"""
import sys, os, time, json, struct, math
import btuuid
from pyconnext import UUID, AUTH_JSON   # clean module (no unicorn); the emulator-free default needs only this
# connext_stack / live_data (which pull in unicorn) are imported lazily in the --hybrid path only.

try:
    import msvcrt            # Windows non-blocking key reads
except ImportError:
    msvcrt = None

R = 9.587379924285257e-05    # radian per count (attitude)
TR = 1.0 / 1024.0            # deg/s per count (turn rate)
AC = 0.009999999776482582    # g per count (accel)
DEG = 180.0 / math.pi

PRODUCT = 0x1000

# key, label, [cxpIds], default-on
TOGGLES = [
    # Re-adding Garmin Pilot's extras one at a time (build #105 broke streaming by adding 3 at once).
    # 0x2005 (GPGSA 5Hz) under test; 0x1003 and 0x2010 stay OUT until verified on-wire.
    ("1", "GPS (GGA/RMC/GSA)", [0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005], True),
    ("2", "Attitude (AHRS)",   [0x2100, 0x2101],         True),
    ("3", "Pressure altitude", [0x2200],                 True),
    ("4", "Traffic / TIS-B",   [0x3000],                 True),
    ("5", "FIS-B weather",     [0x3010],                 False),
]
FISB_PRODUCTS = ["METAR", "TAF", "SPECI", "NOTAM", "AIRMET", "SIGMET", "PIREP", "WINDS", "NEXRAD"]

# The detailed traffic record (cxpId 0x20000102: squawk, N/S & E/W velocity, vertical speed, geometric
# altitude) lives on the GDL 39's *iAP* channel (Apple External Accessory, com.garmin.connext -- what
# Garmin Pilot / the iOS app use). live_view connects to the device's plain RFCOMM Serial Port service,
# a DIFFERENT protocol surface that only ever streams the compact 0x3000 (no squawk/VS/geo). Proven by
# capture: the iAP side has 0x2000xxxx and zero 0x3000; the RFCOMM side has 0x3000 and zero 0x2000xxxx.
# So subscribing to it here does nothing -- it is OFF by default. `--detail` still sends GP's exact
# subscription (00|cxp32LE|01) over RFCOMM as a one-off experiment; it is not expected to produce data.
DETAIL_TRAFFIC = False

ESC = "\x1b"

# Where 'c' capture files are written: the repo's logs/ folder (same place as the flight-log zips).
LOGDIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", "logs"))


class Capture:
    """Toggled with 'c'. Writes EVERYTHING the session sees, parsed or not, to two files in LOGDIR:
      *.raw.bin      - every raw byte received from the socket (the exact transport stream; re-feedable
                       to pyconnext.FrameReader for offline analysis), each chunk framed with a
                       timestamp+length header so nothing is ambiguous.
      *.messages.jsonl - one JSON line per decoded app message {t, type, cxp, len, hex}, for every
                       message split off the stream whether this client handles that cxpId or not."""
    def __init__(self):
        self.active = False
        self.raw = self.msgs = None
        self.base = None
        self.nmsg = self.nraw = 0

    def toggle(self):
        self.stop() if self.active else self.start()

    def start(self):
        try:
            os.makedirs(LOGDIR, exist_ok=True)
            ts = time.strftime("%Y%m%d-%H%M%S")
            self.base = os.path.join(LOGDIR, "liveview-capture-%s" % ts)
            self.raw = open(self.base + ".raw.bin", "wb")
            self.msgs = open(self.base + ".messages.jsonl", "w")
            self.nmsg = self.nraw = 0
            self.active = True
        except Exception as e:
            self.active = False
            self.err = str(e)

    def stop(self):
        for f in (self.raw, self.msgs):
            try:
                if f:
                    f.close()
            except Exception:
                pass
        self.raw = self.msgs = None
        self.active = False

    def rx(self, data):
        if self.active and self.raw and data:
            # [double t | u32 len | bytes] so chunk boundaries and timing are recoverable offline.
            self.raw.write(struct.pack("<dI", time.time(), len(data)) + bytes(data))
            self.raw.flush()
            self.nraw += len(data)

    def message(self, typ, cxp, body):
        if self.active and self.msgs:
            self.msgs.write(json.dumps({"t": round(time.time(), 3), "type": typ, "cxp": cxp,
                                        "len": len(body), "hex": bytes(body).hex()}) + "\n")
            self.msgs.flush()
            self.nmsg += 1


# ---------------- parsing ----------------
def split_app(pl):
    out, i = [], 0
    while i + 8 <= len(pl):
        if pl[i] != 0x01:
            i += 1; continue
        total = pl[i + 1] | (pl[i + 2] << 8)
        if total < 8 or i + total > len(pl):
            break
        cxp = pl[i + 4] | (pl[i + 5] << 8) | (pl[i + 6] << 16) | (pl[i + 7] << 24)
        out.append((cxp, bytes(pl[i + 8:i + total])))
        i += total
    return out


def dec_attitude(b):
    if len(b) < 16:
        return None
    i = lambda o: struct.unpack_from('<h', b, o)[0]
    u = lambda o: struct.unpack_from('<H', b, o)[0]
    return dict(roll=i(8) * R * DEG, pitch=i(6) * R * DEG, hdg=i(4) * R * DEG,
                turn=i(14) * TR, g=i(12) * AC, latg=i(10) * AC,
                stage=b[0], conv=b[1], status=u(2))


def dec_pressure(b):
    return struct.unpack_from('<f', b, 0)[0] if len(b) >= 4 else None


def _nmea_latlon(v, hemi):
    if not v:
        return None
    deg = int(float(v) / 100)
    mins = float(v) - deg * 100
    d = deg + mins / 60.0
    if hemi in ("S", "W"):
        d = -d
    return d


def parse_nmea(txt, gps):
    p = txt.split('*')[0].split(',')
    if p[0].endswith("GGA") and len(p) >= 10:
        gps["utc"] = p[1]
        gps["lat"] = _nmea_latlon(p[2], p[3]); gps["lat_h"] = p[3]
        gps["lon"] = _nmea_latlon(p[4], p[5]); gps["lon_h"] = p[5]
        gps["fixq"] = {"0": "no fix", "1": "GPS", "2": "DGPS", "4": "RTK", "5": "RTK-flt",
                       "6": "dead-reck", "9": "SBAS"}.get(p[6], p[6])
        gps["sats"] = p[7]; gps["hdop"] = p[8]
        gps["alt_m"] = p[9]
        gps["geoid"] = p[11] if len(p) >= 12 else ""
        try:    # geometric (height above ellipsoid) = orthometric MSL + geoid separation
            gps["hae_m"] = float(p[9]) + float(p[11])
        except (ValueError, IndexError):
            gps["hae_m"] = None
    elif p[0].endswith("RMC") and len(p) >= 9:
        gps["spd_kt"] = p[7]; gps["course"] = p[8]
        if len(p) >= 10:
            gps["date"] = p[9]
        if len(p) >= 12 and p[10]:
            gps["magvar"] = p[10] + " " + p[11]
    elif p[0].endswith("GSA") and len(p) >= 18:
        gps["gsa_mode"] = {"A": "AUTO", "M": "MANUAL"}.get(p[1], p[1])
        gps["fixtype"] = {"1": "none", "2": "2D", "3": "3D"}.get(p[2], p[2])
        gps["sats_used"] = [x for x in p[3:15] if x]        # PRNs in the position solution
        gps["pdop"] = p[15]; gps["vdop"] = p[17].split('*')[0]


# ---------------- dashboard state ----------------
class State:
    def __init__(self):
        self.status = "connecting"
        self.device = "GDL 39 3D  (%012X)" % btuuid.ADDR
        self.stage = "connecting"
        self.sync = self.auth = self.stream = False
        self.fw = None; self.serial = None; self.partno = None; self.model = None
        self.att = None; self.press = None
        self.gps = {}
        self.rx = {}                 # cxpId -> (count, last_time)
        self.want = {t[0]: t[3] for t in TOGGLES}    # key -> desired on/off
        self.subscribed = set()      # cxpIds currently subscribed
        self.fisb = {n: 0.0 for n in FISB_PRODUCTS}  # name -> last rx time
        self.fisb_any = 0.0
        self.tisb_n = 0; self.tisb_last = 0.0
        self.targets = []           # most recent decoded compact (0x3000) traffic targets
        self.detail = {}            # addr -> (detailed dict, last_time) from 0x20000102 (squawk/vel/VS/geo)
        self.show_traffic_detail = False   # 't' toggles the per-target decode section
        self.appbuf_len = 0; self.appbuf_cxp = None   # RX reassembly diagnostic
        self.cap = None                 # 'c' raw-capture writer (set by run_noemu)

    def note_rx(self, cxp):
        c, _ = self.rx.get(cxp, (0, 0))
        self.rx[cxp] = (c + 1, time.time())


def dec_product(b, st):
    """0x1000 product message: a 2-byte product-id header followed by NUL-separated ASCII fields in a
    fixed order — firmware, serial, model, part number
    (e.g. '4.81' / '3930203707' / 'GDL 39 3D' / '006-B1343-00'). Parsed positionally: the part number
    contains a letter ('006-B1343-00') so a digits-only regex misses it."""
    fields = [f.decode('ascii', 'replace') for f in bytes(b[2:]).split(b'\x00')
              if len(f) >= 2 and all(32 <= x < 127 for x in f)]
    if len(fields) >= 1 and not st.fw:
        st.fw = fields[0]
    if len(fields) >= 2 and not st.serial:
        st.serial = fields[1]
    if len(fields) >= 3 and not st.model:
        st.model = fields[2]
    if len(fields) >= 4 and not st.partno:
        st.partno = fields[3]


# ---------------- rendering ----------------
def box(title, lines, w):
    """Draw a box whose every line is exactly w+2 chars wide (incl. the +/| borders)."""
    top = "+-[ %s ]" % title
    out = [top + "-" * max(0, w - len(top) + 1) + "+"]
    for ln in lines:
        out.append("|" + (" " + ln)[:w].ljust(w) + "|")
    out.append("+" + "-" * w + "+")
    return out


def fmt_age(t):
    if not t:
        return "--"
    dt = time.time() - t
    return "%4.1fs" % dt if dt < 99 else ">99s"


def _det(st, addr, max_age=10.0):
    """Fresh detailed (0x20000102) record for an ICAO address, or None if absent/stale."""
    d = st.detail.get(addr)
    return d[0] if d and (time.time() - d[1]) < max_age else None


_MON = ["JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"]


def fmt_gps_date(d):
    """NMEA RMC date ddmmyy -> 05-DEC-26."""
    if not d or len(d) < 6 or not d[:6].isdigit():
        return "--"
    dd, mm, yy = d[0:2], d[2:4], d[4:6]
    mon = _MON[int(mm) - 1] if 1 <= int(mm) <= 12 else mm
    return "%s-%s-%s" % (dd, mon, yy)


def fmt_gps_time(u):
    """NMEA UTC hhmmss(.ss) -> 22:30:04."""
    if not u or len(u) < 6 or not u[:6].isdigit():
        return "--"
    return "%s:%s:%s" % (u[0:2], u[2:4], u[4:6])


def gps_status_lines(g, w):
    """GPS STATUS panel: satellites in the solution, fix/DOP, date/time. The GDL 39 sends only
    GGA/RMC/GSA (no GPGSV), so there is no azimuth/elevation or per-satellite SNR -> no sky plot
    or signal bars; we show the satellites-used PRN list instead."""
    if g.get("lat") is None and not g.get("sats_used"):
        return ["(no GPS fix yet - needs sky view)"]
    used = g.get("sats_used", [])
    lines = [
        "Mode %-6s Fix %-4s   Sats %s" % (g.get("gsa_mode", "--"), g.get("fixtype", "?"), g.get("sats", "?")),
        "DOP  P %-4s H %-4s V %-4s" % (g.get("pdop", "-"), g.get("hdop", "-"), g.get("vdop", "-")),
        "",
        "Satellites in solution (%d):" % len(used),
    ]
    # PRN rows, up to ~11 PRNs per line to stay inside the box.
    row = ""
    for prn in used:
        cell = " %s" % prn
        if len(row) + len(cell) > w - 3:
            lines.append(" " + row.strip()); row = ""
        row += cell
    if row:
        lines.append(" " + row.strip())
    if not used:
        lines.append(" (none)")
    lines.append("")
    lines.append("DATE %-11s TIME %s UTC" % (fmt_gps_date(g.get("date")), fmt_gps_time(g.get("utc"))))
    lines.append("(no GPGSV: az/el & signal bars not sent)")
    return lines


def _na_prod(st):
    """Device-info n/a with a diagnostic for WHY:
      rx N, unparsed     -> product frames completed but parse failed (a parse bug)
      reassembling KB    -> a partial record is stuck mid-reassembly (fragmentation/confirm stall)
      rx 0               -> no product frame has arrived at all (not sent / request issue)."""
    rx = st.rx.get(0x1000, (0, 0))[0]
    if rx:
        return "n/a (0x1000 rx %d, unparsed)" % rx
    if st.appbuf_len >= 8 and st.appbuf_cxp == 0x1000:
        return "n/a (0x1000 reassembling %dB)" % st.appbuf_len
    if st.appbuf_len:
        return "n/a (rx 0; buf %dB cxp %s)" % (st.appbuf_len,
                                               hex(st.appbuf_cxp) if st.appbuf_cxp is not None else "?")
    return "n/a (0x1000 rx 0)"


def render(st):
    W = 44
    left = []
    conn_lines = [
        "Status : %s" % st.status.upper(),
        "Device : %s" % st.device,
        "Stage  : %s" % st.stage,
        "  SYNC %s   AUTH %s   STREAM %s" % ("[x]" if st.sync else "[ ]",
                                             "[x]" if st.auth else "[ ]",
                                             "[x]" if st.stream else "[ ]"),
        "Model   : %s" % (st.model or _na_prod(st)),
        "Firmware: %s" % (st.fw or _na_prod(st)),
        "Serial  : %s" % (st.serial or _na_prod(st)),
        "Part no : %s" % (st.partno or _na_prod(st)),
    ]
    left += box("CONNECTION", conn_lines, W)
    req = []
    for key, label, cids, _ in TOGGLES:
        on = st.want[key]
        tot = sum(st.rx.get(c, (0, 0))[0] for c in cids)
        last = max((st.rx.get(c, (0, 0))[1] for c in cids), default=0)
        req.append("[%s] %s %-18s rx %-5d %s" % ("x" if on else " ", key, label, tot, fmt_age(last)))
    req.append("")
    if st.cap and st.cap.active:
        req.append("CAPTURE ON -> %s.*" % os.path.basename(st.cap.base))
        req.append("  msgs %d   raw %d B   (c to stop)" % (st.cap.nmsg, st.cap.nraw))
    else:
        req.append("capture: off  (c to start)")
    req.append("toggle 1-5  t=detail  c=capture  l=log d=dash  q=quit")
    left += box("REQUESTED STREAMS", req, W)

    right = []
    a = st.att
    if a:
        s = a["status"]
        valid = "valid" if (s & 0x06) == 0x06 else "coasting"
        href = "MAG" if s & 0x1000 else ("TRUE" if s & 0x0800 else "?")
        warn = []
        if s & 0x0040: warn.append("HW-FAIL")
        if s & 0x0100: warn.append("NO-GPS")
        if s & 0x0080: warn.append("MAG-INVALID")
        air = [
            "Roll    %+7.1f deg" % a["roll"],
            "Pitch   %+7.1f deg" % a["pitch"],
            "Yaw/Hdg %7.1f deg  (%s)" % (a["hdg"], href),
            "Turn    %+6.2f deg/s" % a["turn"],
            "Accel   normal %+4.2f g   lateral %+4.2f g" % (a["g"], a["latg"]),
            "AHRS    stage %d  conv %d%%  (%s)" % (a["stage"], a["conv"], valid),
            "Warnings: %s" % (" ".join(warn) if warn else "none"),
            "Press Alt  %s" % ("%.0f ft" % st.press if st.press is not None else "--"),
        ]
    else:
        air = ["(waiting for attitude 0x2100 ...)",
               "Press Alt  %s" % ("%.0f ft" % st.press if st.press is not None else "--")]
    right += box("ATTITUDE / AIR DATA", air, W)

    g = st.gps
    if g.get("lat") is not None:
        hae = ("%.1f m" % g["hae_m"]) if g.get("hae_m") is not None else "--"
        gl = [
            "Fix : %-4s %-8s sats %s" % (g.get("fixtype", "?"), g.get("fixq", ""), g.get("sats", "?")),
            "Lat : %11.6f %s" % (abs(g["lat"]), g.get("lat_h", "")),
            "Lon : %11.6f %s" % (abs(g["lon"]), g.get("lon_h", "")),
            "Alt : %s m MSL   geom(HAE) %s" % (g.get("alt_m", "--"), hae),
            "Geoid sep %s m" % (g.get("geoid", "--") or "--"),
            "Spd : %s kt   Track %s deg" % (g.get("spd_kt", "--"), g.get("course", "--")),
            "DOP : H %s  V %s  P %s" % (g.get("hdop", "-"), g.get("vdop", "-"), g.get("pdop", "-")),
            "MagVar %s   UTC %s %s" % (g.get("magvar", "--"), g.get("date", ""), g.get("utc", "--")),
        ]
    else:
        gl = ["(no GPS yet - needs sky view)"]
    right += box("GPS", gl, W)
    right += box("GPS STATUS", gps_status_lines(g, W), W)

    fl = []
    row = []
    for n in FISB_PRODUCTS:
        got = st.fisb.get(n, 0)
        row.append("%-7s %s" % (n, "RX " + fmt_age(got) if got else " -- "))
        if len(row) == 2:
            fl.append("  ".join(row)); row = []
    if row:
        fl.append("  ".join(row))
    fl.append("link: %s" % ("active " + fmt_age(st.fisb_any) if st.fisb_any else "no uplink (needs ground station)"))
    left += box("FIS-B  (weather, best-effort)", fl, W)

    tl = [
        "Status : %s" % ("receiving" if st.tisb_n else "no messages"),
        "Reports: %-5d   last %s" % (st.tisb_n, fmt_age(st.tisb_last)),
        "Targets: %-5d   [t] detail %s" % (len(st.targets), "ON" if st.show_traffic_detail else "off"),
    ]
    if st.targets and not st.show_traffic_detail:
        tl.append("%-6s %-8s %5s %4s %4s" % ("ICAO", "callsign", "alt", "gs", "trk"))
        for t in st.targets[:6]:
            gs = "%4.0f" % t["gs"] if t.get("gs") is not None else "  --"
            tl.append("%06X %-8s %5d %4s %4.0f"
                      % (t["addr"], t["callsign"], t["alt"], gs, t.get("track", 0.0)))
    ndet = sum(1 for a in st.detail if _det(st, a))
    if ndet:
        tl.append("+%d w/ iAP detail (sq/VS/geo)" % ndet)
    left += box("TIS-B / TRAFFIC", tl, W)

    if st.show_traffic_detail:
        dl = []
        comp = {t["addr"]: t for t in st.targets}
        addrs = [t["addr"] for t in st.targets[:8]]
        for a2 in st.detail:                 # include any iAP-detail-only addresses (fresh) not in compact
            if a2 not in comp and _det(st, a2):
                addrs.append(a2)
        if not addrs:
            dl.append("(no targets decoded yet)")
        for addr in addrs[:8]:
            t = comp.get(addr)
            d = _det(st, addr)
            cs = (t["callsign"] if t else "") or (d["callsign"] if d else "")
            dl.append("%06X  %s" % (addr, cs or "(no callsign)"))
            if t:
                dl.append("  lat %+9.4f  lon %+9.4f" % (t["lat"], t["lon"]))
                gs = "%.0f kt" % t["gs"] if t.get("gs") is not None else "--"
                dl.append("  palt %5d ft  GS %-7s trk %03.0f" % (t["alt"], gs, t.get("track", 0.0)))
            if d:                            # only over iAP (iOS app); never on the RFCOMM serial channel
                dl.append("  [iAP] geo %5.0f ft   VS %+5.0f fpm" % (d["geo_alt"], d["vs"]))
                dl.append("  [iAP] vel N %+4.0f E %+4.0f kt  sq %s"
                          % (d["ns_vel"], d["ew_vel"], d["squawk"] or "----"))
            dl.append("")
        dl.append("GS+track: RFCOMM compact 0x3000 (shown).")
        dl.append("squawk/VS/geo-alt: iAP only (iOS app).")
        left += box("TRAFFIC DETAIL  (t to hide)", dl, W)

    # Diagnostic: every cxpId the device has actually sent us (so we can see if 0x1000 ever arrives).
    rl = []
    for cxp in sorted(st.rx):
        cnt, last = st.rx[cxp]
        rl.append("%#08x  rx %-6d %s" % (cxp, cnt, fmt_age(last)))
    if not rl:
        rl.append("(nothing received yet)")
    left += box("RAW RX cxpIds (diagnostic)", rl, W)

    # compose side by side
    n = max(len(left), len(right))
    left += [""] * (n - len(left))
    right += [""] * (n - len(right))
    # Redraw in place to avoid flicker: home the cursor (no full-screen clear, which would blank the
    # screen for a frame), erase each line to its end as we overwrite it (ESC[K), then erase any leftover
    # lines below (ESC[J). This overwrites the previous frame with no blank-then-fill flash.
    lines = ["  GDL 39 Connext live dashboard".ljust(W + 4) + "   " + time.strftime("%Y-%m-%d %H:%M:%S")]
    for lrow, rrow in zip(left, right):
        lines.append(lrow.ljust(W + 2) + "   " + rrow)
    EOL = ESC + "[K"
    sys.stdout.write(ESC + "[H" + (EOL + "\n").join(lines) + EOL + ESC + "[J")
    sys.stdout.flush()


def detect_fisb(body, st):
    st.fisb_any = time.time()
    try:
        txt = body.decode('latin1').upper()
    except Exception:
        txt = ""
    for n in FISB_PRODUCTS:
        if n in txt:
            st.fisb[n] = time.time()


# ---------------- transport ACK (pure-Python, for the fast steady-state loop) ----------------
def _cksum(b):
    return (256 - (sum(b) & 0xFF)) & 0xFF


def confirm_frame(flags, seq, cxpids):
    """The reply the GDL 39 waits for in stop-and-wait: a transport DATA frame carrying an app-layer
    'received these ids' message. Matches Garmin's library byte-for-byte:
        transport:  C0 01 <len16> 02 <flags> <seq> <hdrCk>  <app> <ck>
        app (type 02, cxpId 0):  01 <len16> 02 00000000  [ 04 <cxpId32 LE> ] *
    flags = next device seq we expect; seq = our next send seq."""
    body = b"".join(bytes([0x04]) + struct.pack("<I", c) for c in cxpids)
    alen = 8 + len(body)
    app = bytes([0x01, alen & 0xFF, (alen >> 8) & 0xFF, 0x02, 0, 0, 0, 0]) + body
    tot = 8 + len(app) + 1
    hdr = [0xC0, 0x01, tot & 0xFF, (tot >> 8) & 0xFF, 0x02, flags & 0xFF, seq & 0xFF]
    hdr.append(_cksum(hdr))
    return bytes(hdr) + app + bytes([_cksum(app)])


# ---------------- main loop ----------------
def connect():
    from connext_stack import ConnextStack           # lazy: only the --hybrid path needs the emulator
    from live_data import DEFAULT_SO
    print("[*] HYBRID backend: building Connext stack (Garmin library under emulation) + authenticating ...")
    st_stack = ConnextStack(DEFAULT_SO)
    all_cids = [PRODUCT] + [c for _, _, cids, _ in TOGGLES for c in cids]
    for c in all_cids:
        st_stack.app_add(c, 0)
    a = json.load(open(AUTH_JSON))
    st_stack.auth(a["user_id"], bytes.fromhex(a["token_hex"]), bytes.fromhex(a["e_hex"]))
    print("[*] connecting to GDL 39 (power-cycle it if this hangs; retrying) ...")
    s = None
    for _ in range(15):
        try:
            s = btuuid.connect(UUID); break
        except Exception:
            time.sleep(3)
    return st_stack, s


def run(secs, view):
    """Hybrid acquisition loop.

    Phase A (emulator): Garmin's library drives the handshake/auth and the stream subscriptions
      (byte-perfect ARQ), feeding every frame -- correct but capped at ~6 frames/s.
    Phase B (pure-Python): once sensor data is flowing, hand off to a pure-Python cumulative-ACK
      loop. We parse frames + decode ourselves and send our own ACK (C0 01 08 00 02 flags seq ck),
      with NO emulator in the hot path, so it keeps up with the full 5 Hz streams in real time.

    `view` ('dash'/'log') switches live with d/l; stream keys 1-5 subscribe/unsubscribe in phase A
    and filter the display in phase B (the device keeps streaming; pure-Python handles the volume)."""
    from live_data import FrameReader                 # lazy: only the --hybrid path needs it
    st = State()
    st_stack, s = connect()
    if s is None:
        print("could not connect - power-cycle the GDL 39 and try again."); return
    s.settimeout(0.2); rd = FrameReader(s)
    st.status = "connected"; st.stage = "transport sync"; st.sync = True
    cid2key = {c: key for key, _, cids, _ in TOGGLES for c in cids}
    arq = {"rx": 1, "tx": 1}        # rx = next device seq we expect; tx = our last-sent data seq
    pure = False

    def drain():
        for p in st_stack.drain_all():
            s.send(p)
            if len(p) >= 8 and p[4] == 0x02 and (p[2] | (p[3] << 8)) > 9:   # our DATA frame with payload
                arq["tx"] = p[6]

    def subscribe(cids, on):
        # app_rqst_mode is a heavy emulated call, so only on an actual change (phase A only).
        for c in cids:
            st_stack.app_rqst_mode(c, 1 if on else 0)
            (st.subscribed.add if on else st.subscribed.discard)(c)
        drain()

    def request_all():
        st_stack.app_rqst(PRODUCT); st.subscribed.add(PRODUCT)
        for key, _, cids, _ in TOGGLES:
            if st.want[key]:
                subscribe(cids, True)

    log_last = {}
    def log_emit(cxp, body):
        now = time.time()
        if cxp in (0x2100, 0x2101) and (a := dec_attitude(body)):
            if now - log_last.get(cxp, 0) >= 0.5:
                log_last[cxp] = now
                print("%s  ATT  roll=%+6.1f pitch=%+6.1f hdg=%5.1f turn=%+5.2f g=%4.2f conv=%d%%"
                      % (time.strftime("%H:%M:%S"), a["roll"], a["pitch"], a["hdg"], a["turn"], a["g"], a["conv"]), flush=True)
        elif cxp == 0x2200 and (p := dec_pressure(body)) is not None:
            if now - log_last.get(cxp, 0) >= 0.5:
                log_last[cxp] = now
                print("%s  ALT  %.0f ft" % (time.strftime("%H:%M:%S"), p), flush=True)
        elif cxp in (0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005):
            txt = body.split(b'\x00', 1)[0].decode('ascii', 'replace').strip()
            if txt:
                print("%s  GPS  %s" % (time.strftime("%H:%M:%S"), txt), flush=True)
        elif cxp == 0x1000 and (st.fw or st.serial):
            if now - log_last.get(cxp, 0) >= 5:
                log_last[cxp] = now
                print("%s  PROD fw %s  serial %s" % (time.strftime("%H:%M:%S"), st.fw or "--", st.serial or "--"), flush=True)

    def process(f):
        """Decode one transport frame's app messages; advance the ARQ rx counter; return the list of
        app-message cxpIds present (so the caller can confirm them to the device)."""
        seq = f[6]; payload = f[8:-1]
        if payload and seq == arq["rx"]:
            arq["rx"] = (seq + 1) & 0xFF
        st.stage = "streaming (live)" if pure else "streaming"
        st.auth = True; st.stream = True
        ids = []
        for cxp, body in split_app(bytes(payload)):
            ids.append(cxp)
            key = cid2key.get(cxp)
            if key and not st.want[key]:        # stream toggled off -> filter from display (still confirmed)
                continue
            st.note_rx(cxp)
            if cxp == PRODUCT:
                dec_product(body, st)
            elif cxp in (0x2100, 0x2101):
                st.att = dec_attitude(body) or st.att
            elif cxp == 0x2200:
                st.press = dec_pressure(body)
            elif cxp in (0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005):
                txt = body.split(b'\x00', 1)[0].decode('ascii', 'replace').strip()
                if txt.startswith('$'):
                    parse_nmea(txt, st.gps)
            elif cxp == 0x3000:
                st.tisb_n += 1; st.tisb_last = time.time()
            elif cxp == 0x3010:
                detect_fisb(body, st)
            if view == "log":
                log_emit(cxp, body)
        return ids

    def switch(new):
        nonlocal view
        if new != view:
            view = new
            sys.stdout.write(ESC + "[2J" + ESC + "[H")
            if view == "log":
                print("[*] LOG view  (d = dashboard, 1-5 toggle streams, q quit)\n", flush=True)

    drain(); t0 = time.time(); last_draw = 0
    requested = False; retried = False
    if view == "log":
        print("[*] CONNECTED - LOG view  (d = dashboard, q quit)\n", flush=True)
    try:
        while time.time() - t0 < secs:
            if msvcrt:
                while msvcrt.kbhit():
                    ch = msvcrt.getch().decode('latin1', 'ignore').lower()
                    if ch == 'q':
                        raise KeyboardInterrupt
                    elif ch == 'l':
                        switch("log")
                    elif ch == 'd':
                        switch("dash")
                    elif ch == 't':
                        st.show_traffic_detail = not st.show_traffic_detail
                    elif ch == 'c':
                        if st.cap:
                            st.cap.toggle()
                    else:
                        for key, _, cids, _ in TOGGLES:
                            if ch == key:
                                st.want[key] = not st.want[key]
                                if not pure:        # phase A: actually (un)subscribe on the device
                                    subscribe(cids, st.want[key])
            rd.pump(0.02)
            frames = rd.frames()

            if not pure:
                # ---- Phase A: emulator drives transport/ARQ ----
                for f in frames:
                    process(f)
                    st_stack.feed(f)
                if frames:
                    drain()
                el = time.time() - t0
                sensors = sum(st.rx.get(c, (0, 0))[0] for c in (0x2100, 0x2101, 0x2200, 0x2000, 0x2001, 0x2002, 0x2003))
                if not requested and el > 3.0:
                    requested = True; request_all()
                elif requested and not retried and el > 10.0 and sensors == 0:
                    retried = True; request_all()
                # hand off once streams are flowing and the subscription has settled
                if requested and sensors > 0 and el > 6.0:
                    pure = True
                    drain()     # flush any last emulator output
            else:
                # ---- Phase B: pure-Python stop-and-wait, no emulator ----
                # The device sends one frame then waits for our app-layer confirm of the ids it sent.
                for f in frames:
                    if f[4] == 0x03:        # device re-SYNC -> our pure state is stale
                        st.stage = "re-sync (restart needed)"
                        continue
                    ids = process(f)
                    data_ids = [c for c in ids if c >= 0x1000]
                    if data_ids:
                        arq["tx"] = (arq["tx"] + 1) & 0xFF
                        s.send(confirm_frame(arq["rx"], arq["tx"], data_ids))

            if view == "dash" and time.time() - last_draw > 0.2:
                last_draw = time.time(); render(st)
    except KeyboardInterrupt:
        pass
    finally:
        s.close()
        sys.stdout.write(ESC + "[0m\n[*] stopped.\n")


def run_noemu(secs, view):
    """Fully emulator-free acquisition: the pure-Python pyconnext.Client drives transport ARQ, the MD5
    auth handshake (provision-before-challenge, as this firmware requires), stream subscriptions and the
    stop-and-wait receive-confirm -- NO libDCI_CONNEXT.so anywhere. Decoded into the same dashboard/log.

    This is the reference for the iOS client: everything here except the C0/ARQ transport wrapper (iAP is
    transportless) is the exact app-layer handshake iOS must perform. Stream keys 1-5 filter the display
    (pyconnext subscribes a fixed set up front)."""
    import pyconnext
    st = State()
    a = json.load(open(AUTH_JSON))
    cli = pyconnext.Client(bytes.fromhex(a["token_hex"]), bytes.fromhex(a["e_hex"]))
    if DETAIL_TRAFFIC:
        cli.extra_requests = [pyconnext.TRAFFIC_DETAIL_ID]   # experiment only; this id is iAP-only
        print("[*] --detail: requesting 0x%08X over RFCOMM as an experiment (it is iAP-only; "
              "expect no data on this serial channel)" % pyconnext.TRAFFIC_DETAIL_ID)
    st.cap = Capture()
    cli.tap = st.cap.message             # 'c' capture taps EVERY app message, parsed or not
    cid2key = {c: key for key, _, cids, _ in TOGGLES for c in cids}
    print("[*] EMULATOR-FREE backend: pure-Python pyconnext client (no libDCI_CONNEXT.so)")
    print("[*] connecting to GDL 39 ...")
    s = None
    for _ in range(15):
        try:
            s = btuuid.connect(UUID); break
        except Exception:
            time.sleep(3)
    if s is None:
        print("could not connect - power-cycle the GDL 39 and try again."); return
    s.settimeout(0.1)
    st.status = "connected"; st.stage = "transport sync"; st.sync = True

    def switch(new):
        nonlocal view
        if new != view:
            view = new
            sys.stdout.write(ESC + "[2J" + ESC + "[H")
            if view == "log":
                print("[*] LOG view (noemu)  (d = dashboard, 1-5 filter, q quit)\n", flush=True)

    def apply(kind, v):
        if kind == "sync":
            st.sync = True; st.stage = "transport sync"
        elif kind == "auth":
            st.stage = "authenticating (MD5)"
        elif kind == "provision":
            st.auth = True; st.stage = "provisioning"
        elif kind == "requests":
            st.stage = "subscribing"
        elif kind == "streaming":
            st.stream = True; st.auth = True; st.stage = "streaming (noemu)"
        elif kind == "attitude":
            st.note_rx(0x2100)
            if st.want["2"]:
                st.att = dict(roll=v["roll"], pitch=v["pitch"], hdg=v["hdg"], turn=v["turn"],
                              g=v["norAcc"], latg=v["latAcc"], stage=v["stage"], conv=v["pct"], status=v["status"])
            if view == "log":
                print("%s  ATT  roll=%+6.1f pitch=%+6.1f hdg=%5.1f turn=%+5.2f g=%4.2f"
                      % (time.strftime("%H:%M:%S"), v["roll"], v["pitch"], v["hdg"], v["turn"], v["norAcc"]), flush=True)
        elif kind == "pressure":
            st.note_rx(0x2200)
            if st.want["3"]:
                st.press = v
            if view == "log":
                print("%s  ALT  %.0f ft" % (time.strftime("%H:%M:%S"), v), flush=True)
        elif kind == "traffic":
            if st.want["4"]:
                st.targets = v
            if view == "log":
                for t in v:
                    print("%s  TRAF %06X %-8s %.4f,%.4f %5d ft"
                          % (time.strftime("%H:%M:%S"), t["addr"], t["callsign"], t["lat"], t["lon"], t["alt"]),
                          flush=True)
        elif kind == "traffic_detail":
            # Detailed per-target record (squawk, N/S & E/W velocity, vertical speed, geometric altitude)
            # from cxpId 0x20000102; gated by the Traffic toggle (key 4), keyed by ICAO address.
            if st.want["4"]:
                st.detail[v["addr"]] = (v, time.time())
            if view == "log":
                print("%s  TRAFd %06X %-8s sq %-5s N%+dkt E%+dkt VS%+dfpm geo %.0fft"
                      % (time.strftime("%H:%M:%S"), v["addr"], v["callsign"] or "-", v["squawk"] or "-",
                         int(round(v["ns_vel"])), int(round(v["ew_vel"])), int(round(v["vs"])), v["geo_alt"]),
                      flush=True)
        elif kind == "msg":
            cxp, body = v
            st.note_rx(cxp)
            key = cid2key.get(cxp)
            if key and not st.want[key]:
                return
            if cxp == PRODUCT:
                dec_product(body, st)
            elif cxp in (0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005):
                txt = body.split(b'\x00', 1)[0].decode('ascii', 'replace').strip()
                if txt.startswith('$'):
                    parse_nmea(txt, st.gps)
                if view == "log" and txt:
                    print("%s  GPS  %s" % (time.strftime("%H:%M:%S"), txt), flush=True)
            elif cxp == 0x3000:
                st.tisb_n += 1; st.tisb_last = time.time()
            elif cxp == 0x3010:
                detect_fisb(body, st)

    s.send(cli.start())
    t0 = time.time(); last_draw = 0; last_tick = 0
    if view == "log":
        print("[*] CONNECTED (noemu) - LOG view  (d = dashboard, q quit)\n", flush=True)
    try:
        while time.time() - t0 < secs:
            if msvcrt:
                while msvcrt.kbhit():
                    ch = msvcrt.getch().decode('latin1', 'ignore').lower()
                    if ch == 'q':
                        raise KeyboardInterrupt
                    elif ch == 'l':
                        switch("log")
                    elif ch == 'd':
                        switch("dash")
                    elif ch == 't':
                        st.show_traffic_detail = not st.show_traffic_detail
                    elif ch == 'c':
                        if st.cap:
                            st.cap.toggle()
                    else:
                        for key, _, cids, _ in TOGGLES:
                            if ch == key:
                                st.want[key] = not st.want[key]   # display filter (fixed subscription)
            try:
                data = s.recv(4096)
            except Exception:
                data = b""
            if data:
                st.cap.rx(data)          # raw byte stream (pre-parse), if 'c' capture is on
                send, evs = cli.receive(data)
                for kind, vv in evs:
                    apply(kind, vv)
                if send:
                    s.send(send)
                # Diagnostic: surface any app-record stuck mid-reassembly (e.g. a fragmented 0x1000).
                st.appbuf_len = len(cli.appbuf)
                st.appbuf_cxp = (int.from_bytes(cli.appbuf[4:8], "little")
                                 if len(cli.appbuf) >= 8 else None)
            now = time.time()
            if now - last_tick > 0.1:
                last_tick = now
                t = cli.tick()
                if t:
                    s.send(t)
            if view == "dash" and time.time() - last_draw > 0.2:
                last_draw = time.time(); render(st)
    except KeyboardInterrupt:
        pass
    finally:
        s.close()
        if st.cap and (st.cap.active or st.cap.base):
            was = st.cap.base
            st.cap.stop()
            sys.stdout.write("[*] capture written: %s.raw.bin / .messages.jsonl\n" % was)
        sys.stdout.write(ESC + "[0m\n[*] stopped.\n")


HELP = """\
live_view.py - live GDL 39 Connext viewer (connect over RFCOMM, show DECODED data)

USAGE
    python.exe live_view.py [backend] [view] [seconds]

BACKEND (how we talk to the device)
    (default)      Emulator-free: the pure-Python pyconnext client does the whole
                   Connext session itself (transport ARQ, MD5 auth, provision,
                   subscriptions, confirm). No libDCI_CONNEXT.so. Reference for iOS.
    --hybrid       Garmin's library (under emulation) does the handshake, then a
                   pure-Python confirm loop streams. Use if the emulator-free path
                   ever stalls on a given firmware state.
    --noemu        Explicitly select the emulator-free backend (same as default).
    --detail       Experiment: also request the detailed traffic id 0x20000102
                   (squawk/velocity/VS/geo-alt) over RFCOMM. That record is iAP-only
                   (the iOS app's channel), so this serial link won't produce it;
                   off by default. GS + track DO come from the compact 0x3000.

VIEW (how we display it; switch live with the d / l keys)
    d, dash        ASCII dashboard: status, fw/serial, streams, attitude/air-data,
                   GPS, FIS-B / TIS-B boxes.  (default)
    l, log         Rolling one-line-per-message log.

OTHER ARGS
    <number>       Stop after that many seconds (default: run until 'q').
    ?, -h, --help  Show this help and exit.

KEYS WHILE RUNNING
    1 GPS   2 Attitude   3 Pressure   4 Traffic/TIS-B   5 FIS-B weather
    t = traffic detail (lat/lon, alt, GS + track from compact 0x3000)
    c = capture raw log (toggle)
    l = log view    d = dashboard view    q = quit
    (Traffic is ON by default; FIS-B OFF -- enable with 5. 'c' writes
     liveview-capture-*.raw.bin + .messages.jsonl to the logs/ folder.)

EXAMPLES
    python.exe live_view.py                 # emulator-free, dashboard
    python.exe live_view.py l               # emulator-free, rolling log
    python.exe live_view.py --hybrid d 120  # hybrid backend, dashboard, 120 s
    python.exe live_view.py --help
"""


def main():
    args = [x.lower() for x in sys.argv[1:]]
    if any(a in ("?", "-h", "--help", "help", "-help") for a in args):
        print(HELP); return
    # backend: emulator-free (pyconnext) is the DEFAULT; --hybrid opts into the emulator-assisted path.
    hybrid = any(a in ("--hybrid", "-hybrid", "hybrid") for a in args)
    if any(a in ("--detail", "-detail", "detail") for a in args):
        global DETAIL_TRAFFIC
        DETAIL_TRAFFIC = True
    # initial view: l / log = rolling log, d / dash = dashboard (default). Switch live with d / l keys.
    view = "log" if any(a in ("l", "log") for a in args) else "dash"
    secs = next((float(x) for x in args if x.replace('.', '', 1).isdigit()), 1e12)
    print("[*] backend: %s" % ("HYBRID (Garmin library under emulation + pure-Python confirm loop)"
                               if hybrid else "EMULATOR-FREE (pure-Python pyconnext client)"), flush=True)
    (run if hybrid else run_noemu)(secs, view)


if __name__ == "__main__":
    main()
