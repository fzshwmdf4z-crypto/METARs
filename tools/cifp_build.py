#!/usr/bin/env python3
"""Approaches, airways (with MEAs) and OROCA grid from the FAA CIFP (ARINC 424 v18), plus FAA
preferred routes, for the AeroPulse app.

Sources (official FAA):
  CIFP          https://aeronav.faa.gov/Upload_313-d/cifp/CIFP_<YYMMDD>.zip   (28-day cycle)
  Pref. routes  https://www.fly.faa.gov/rmt/data_file/prefroutes_db.csv

Outputs (./aero), raw-DEFLATE JSON:
  approaches.zlib  {airport: [{"id","name","trans":{name:[leg,...]},"final":[leg,...]}]}
                   leg = [fix, lat, lon, role, alt]   role: A IAF, B IF, F FAF, M MAP, "" other
  airways.zlib     {"V14": [[[fix, lat, lon, mea], ...], ...]}   (one list per continuous segment)
  oroca.zlib       {"N42W074": 45, ...}   1° cell keyed by its SW corner, value in hundreds of feet
  prefroutes.zlib  [[orig, route, dest, type, area, altitude, aircraft, direction], ...]
"""
import io, json, os, re, sys, zipfile, zlib, datetime, urllib.request, collections, math, csv

UA = {"User-Agent": "AeroPulse-iOS-data/1.0"}

def get(url, timeout=600):
    print("GET", url, flush=True)
    with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=timeout) as r:
        return r.read()

def pack(obj, name, out="aero"):
    raw = json.dumps(obj, separators=(",", ":")).encode()
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    data = c.compress(raw) + c.flush()
    open(os.path.join(out, name), "wb").write(data)
    print(f"{name}: {len(raw)} bytes raw, {len(data)} compressed", flush=True)

def coord(lat, lon):
    """'N42283012', 'W071172850' → decimal degrees."""
    try:
        la = int(lat[1:3]) + int(lat[3:5]) / 60 + int(lat[5:9]) / 360000
        lo = int(lon[1:4]) + int(lon[4:6]) / 60 + int(lon[6:10]) / 360000
    except ValueError:
        return None
    return (round(la if lat[0] == "N" else -la, 5), round(lo if lon[0] == "E" else -lo, 5))

def alt(s):
    s = s.strip()
    if not s: return None
    if s.startswith("FL"):
        try: return int(s[2:]) * 100
        except ValueError: return None
    try: return int(s)
    except ValueError: return None

APPROACH_TYPES = {"I": "ILS", "L": "LOC", "B": "LOC BC", "R": "RNAV (GPS)", "H": "RNAV (RNP)", "V": "VOR", "D": "VOR/DME",
                  "S": "VOR", "N": "NDB", "Q": "NDB/DME", "P": "GPS", "X": "LDA", "U": "SDF", "G": "IGS", "J": "GLS",
                  "T": "TACAN", "F": "FMS", "W": "MLS", "Y": "MLS"}

def approach_name(pid):
    pid = pid.strip()
    kind = APPROACH_TYPES.get(pid[:1], pid[:1])
    rest = pid[1:]
    m = re.match(r"^(\d{2}[LRC]?)(?:-?([A-Z]))?$", rest)
    if m:
        return f"{kind}{' ' + m.group(2) if m.group(2) else ''} RWY {m.group(1)}"
    m = re.match(r"^[A-Z]*-([A-Z])$", rest)
    if m:
        return f"{kind}-{m.group(1)}"
    return f"{kind} {rest}".strip()

def cifp(eff):
    tag = eff.strftime("%y%m%d")
    z = zipfile.ZipFile(io.BytesIO(get(f"https://aeronav.faa.gov/Upload_313-d/cifp/CIFP_{tag}.zip")))
    name = next(n for n in z.namelist() if "FAACIFP" in n.upper())
    lines = z.read(name).decode("latin-1").splitlines()
    print("CIFP lines:", len(lines), flush=True)

    # Pass 1: coordinates of every fix the procedures and airways can reference.
    enroute, terminal, navaid, runway = {}, {}, {}, {}
    for l in lines:
        if len(l) < 51 or l[0] != "S": continue
        sec, sub = l[4], l[5]
        if sec == "E" and sub == "A":                        # enroute waypoint
            c = coord(l[32:41], l[41:51])
            if c: enroute[(l[13:18].strip(), l[19:21])] = c
        elif sec == "D" and sub in (" ", "B"):                # VHF / NDB navaid
            c = coord(l[32:41], l[41:51]) if l[32:33] in "NS" else coord(l[55:64], l[64:74])
            if c: navaid[(l[13:17].strip(), l[19:21])] = c
        elif sec == "P":
            apt, sub2 = l[6:10].strip(), l[12]
            if sub2 == "C":                                   # terminal waypoint
                c = coord(l[32:41], l[41:51])
                if c: terminal[(apt, l[13:18].strip())] = c
            elif sub2 == "N":                                 # terminal NDB
                c = coord(l[32:41], l[41:51])
                if c: navaid[(l[13:17].strip(), l[19:21])] = c
            elif sub2 == "G":                                 # runway threshold
                c = coord(l[32:41], l[41:51])
                if c: runway[(apt, l[13:18].strip())] = c
    print("fixes:", len(enroute), "terminal:", len(terminal), "navaids:", len(navaid), "runways:", len(runway), flush=True)

    def fix_coord(apt, ident, region, sec, sub):
        if sec == "P" and sub == "C": return terminal.get((apt, ident)) or enroute.get((ident, region))
        if sec == "P" and sub == "G": return runway.get((apt, ident))
        if sec == "D": return navaid.get((ident, region))
        if sec == "P" and sub == "N": return navaid.get((ident, region))
        return enroute.get((ident, region)) or terminal.get((apt, ident)) or navaid.get((ident, region))

    # Pass 2: approaches (PF), airways (ER), Grid MORA / OROCA (AS).
    appr = collections.defaultdict(lambda: collections.OrderedDict())
    msa = collections.defaultdict(list)          # airport -> [{"center","lat","lon","sectors":[[from,to,altFt,radiusNM],...]}]
    airways = collections.defaultdict(list)
    oroca = {}
    missing = 0
    for l in lines:
        if len(l) < 100 or l[0] != "S": continue
        sec, sub = l[4], l[5]
        if sec == "P" and l[12] == "S":
            # Minimum Sector Altitude (ARINC 424 5.215): center fix, then up to 7 sectors of
            # bearing-from(3) bearing-to(3) altitude(3, hundreds ft) radius(2, NM) starting col 43.
            if l[38] not in "01": continue
            apt, center = l[6:10].strip(), l[13:18].strip()
            c = terminal.get((apt, center)) or navaid.get((center, l[18:20])) or navaid.get((center, l[19:21])) \
                or enroute.get((center, l[18:20])) or runway.get((apt, center))
            if not c and center.startswith("RW"): c = runway.get((apt, center))
            if not c:
                c = next((v for (a, i), v in runway.items() if a == apt), None)   # fall back to the airport's runways
            secs = []
            for k in range(7):
                s0 = 42 + 11 * k
                chunk = l[s0:s0 + 11]
                if len(chunk) < 11 or not chunk.strip(): continue
                try:
                    b1, b2, a, r = int(chunk[0:3]), int(chunk[3:6]), int(chunk[6:9]), int(chunk[9:11] or 25)
                except ValueError:
                    continue
                secs.append([b1, b2, a * 100, r or 25])
            if c and secs:
                msa[apt].append({"center": center, "lat": c[0], "lon": c[1], "sectors": secs, "magnetic": l[119:120] != "T"})
            continue
        if sec == "P" and l[12] == "F":
            if l[38] not in "01": continue                    # continuation records
            apt, pid, rtype, trans = l[6:10].strip(), l[13:19].strip(), l[19], l[20:25].strip()
            ident = l[29:34].strip()
            desc = l[39:43]
            p = appr[apt].setdefault(pid, {"id": pid, "name": approach_name(pid), "trans": collections.OrderedDict(), "final": [], "missed": False})
            if rtype == "A":
                legs = p["trans"].setdefault(trans, [])
            else:
                if p["missed"]: continue
                legs = p["final"]
            if not ident: continue
            c = fix_coord(apt, ident, l[34:36], l[36], l[37])
            if not c:
                missing += 1
                continue
            role = desc[3] if desc[3] in "ABCDFIM" else ""
            if role == "C" or role == "D": role = "A"            # IAF with holding / with FACF
            legs.append([ident, c[0], c[1], role, alt(l[84:89])])
            if rtype != "A" and (desc[3] == "M" or desc[2] == "M"):
                p["missed"] = True                                # stop at the missed approach point
        elif sec == "E" and sub == "R":
            if l[38] not in "01": continue
            rid, seq, ident = l[13:18].strip(), int(l[25:29] or 0), l[29:34].strip()
            c = fix_coord("", ident, l[34:36], l[36], l[37])
            if not c: missing += 1; continue
            airways[rid].append((seq, ident, c, alt(l[83:88]), l[40]))
        elif sec == "A" and sub == "S":
            la, lo = l[13:16], l[16:20]
            try:
                lat0 = int(la[1:]) * (1 if la[0] == "N" else -1)
                lon0 = int(lo[1:]) * (1 if lo[0] == "E" else -1)
            except ValueError:
                continue
            for k in range(30):
                v = l[30 + 3 * k: 33 + 3 * k].strip()
                if v.isdigit():
                    cell_lon = lon0 + k
                    oroca[f"{'N' if lat0 >= 0 else 'S'}{abs(lat0):02d}{'E' if cell_lon >= 0 else 'W'}{abs(cell_lon):03d}"] = int(v)
    print("procedure/airway fixes without coordinates:", missing, flush=True)

    out_appr = {}
    for apt, procs in appr.items():
        lst = []
        for p in procs.values():
            if not p["final"]: continue
            lst.append({"id": p["id"], "name": p["name"], "trans": p["trans"], "final": p["final"]})
        if lst: out_appr[apt] = lst

    out_awy = {}
    for rid, legs in airways.items():
        legs.sort(key=lambda t: t[0])
        segs, cur = [], []
        for seq, ident, c, mea, end in legs:
            cur.append([ident, c[0], c[1], mea])
            if end == "E":                                    # end of continuous airway segment
                segs.append(cur); cur = []
        if cur: segs.append(cur)
        out_awy[rid] = [s for s in segs if len(s) > 1]
    return out_appr, out_awy, oroca, dict(msa)

def prefroutes():
    text = get("https://www.fly.faa.gov/rmt/data_file/prefroutes_db.csv").decode("utf-8-sig", errors="replace")
    rows = [{(k or "").strip().lstrip("\ufeff"): (v or "") for k, v in r.items()} for r in csv.DictReader(io.StringIO(text))]
    out = [[r["Orig"].strip(), r["Route String"].strip(), r["Dest"].strip(), r["Type"].strip(), r["Area"].strip(),
            r["Altitude"].strip(), r["Aircraft"].strip(), r["Direction"].strip()] for r in rows]
    print("preferred routes:", len(out), flush=True)
    return out

def main(eff):
    os.makedirs("aero", exist_ok=True)
    appr, awy, oroca, msa = cifp(eff)
    pack(appr, "approaches.zlib"); pack(awy, "airways.zlib"); pack(oroca, "oroca.zlib"); pack(msa, "msa.zlib")
    for k in ("KALB", "KBED", "KSCH", "5B2", "KLKP"): print("MSA", k, msa.get(k))
    pr = prefroutes()
    pack(pr, "prefroutes.zlib")
    # Spot checks
    for k in ("KBED", "KALB", "K5B2", "5B2", "KSCH"):
        if k in appr:
            print(k, [(p["name"], list(p["trans"].keys()), [f[0] + ":" + f[3] for f in p["final"]]) for p in appr[k]][:8])
    for a in ("V14", "V2", "T608"):
        print(a, [[(f[0], f[3]) for f in s][:8] for s in awy.get(a, [])][:2])
    print("OROCA N42W074", oroca.get("N42W074"), "N44W074", oroca.get("N44W074"), "cells", len(oroca))
    print([r for r in pr if r[0] == "ALB" and r[2] in ("BOS", "JFK")][:3])
    return {"approachAirports": len(appr), "airways": len(awy), "orocaCells": len(oroca), "prefRoutes": len(pr), "msaAirports": len(msa)}

if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(__file__))
    from nasr_build import effective
    print(main(effective()))
