#!/usr/bin/env python3
"""Build map data for the METARs app: navaids, fixes, ARTCC boundaries, class B/C/D/E airspace.

Sources (official FAA):
  NASR 28-day subscription CSV  https://nfdc.faa.gov/webContent/28DaySub/extra/<DD_Mon_YYYY>_<GROUP>_CSV.zip
      NAV (NAV_BASE)  FIX (FIX_BASE, FIX_CHRT)  ARB (ARB_BASE, ARB_SEG)
  NASR class airspace shapefile https://nfdc.faa.gov/webContent/28DaySub/<YYYY-MM-DD>/class_airspace_shape_files.zip
  FAA AIS open data (fallback)  https://services6.arcgis.com/ssFJjBXIUyZDrSYZ/arcgis/rest/services/Class_Airspace/FeatureServer/0

Outputs (./aero), JSON compressed with raw DEFLATE:
  navaids.zlib   [[id, type, name, lat, lon, freq, chan, elev, magvar, status, artccLow, ndbClass], ...]
  fixes.zlib     [[id, lat, lon, flags, mra], ...]   flags: 1 enroute low, 2 enroute high, 4 terminal (IAP/SID/STAR), 8 VFR, 16 compulsory
  artcc.zlib     [{"id","name","alt","pts":[lat,lon,lat,lon,...]}, ...]
  airspace.zlib  [{"c": class, "t": local type, "n": name, "id": ident, "lo","loc","hi","hic", "hrs", "rings": [[lat,lon,...], ...]}, ...]
  aero-meta.json {"effective", "built", counts}
"""
import csv, io, json, math, os, sys, zipfile, zlib, datetime, urllib.request, urllib.parse, collections
sys.path.insert(0, os.path.dirname(__file__))
from nasr_build import effective

UA = {"User-Agent": "METARs-iOS-aero/1.0"}
OUT = "aero"

def get(url, timeout=300):
    print("GET", url[:160], flush=True)
    with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=timeout) as r:
        return r.read()

def group(tag, g):
    z = zipfile.ZipFile(io.BytesIO(get(f"https://nfdc.faa.gov/webContent/28DaySub/extra/{tag}_{g}_CSV.zip")))
    t = {}
    for n in z.namelist():
        base = os.path.basename(n).rsplit(".", 1)[0]
        if n.lower().endswith(".csv") and "STRUCTURE" not in base.upper():
            t[base] = list(csv.DictReader(io.StringIO(z.read(n).decode("latin-1"), newline="")))
    return t

def f(v, nd=5):
    try: return round(float(v), nd)
    except (TypeError, ValueError): return None

def i(v):
    try: return int(float(v))
    except (TypeError, ValueError): return None

def pack(obj, name):
    raw = json.dumps(obj, separators=(",", ":")).encode()
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    data = c.compress(raw) + c.flush()
    open(os.path.join(OUT, name), "wb").write(data)
    print(f"{name}: {len(raw)} bytes raw, {len(data)} compressed", flush=True)

def navaids(tag):
    rows = group(tag, "NAV")["NAV_BASE"]
    out, types = [], collections.Counter()
    for r in rows:
        t = r["NAV_TYPE"].strip()
        st = r["NAV_STATUS"].upper()
        if t in ("VOT", "FAN MARKER", "MARINE NDB") or "SHUTDOWN" in st or "DECOMMISSION" in st:
            continue
        lat, lon = f(r["LAT_DECIMAL"]), f(r["LONG_DECIMAL"])
        if lat is None or lon is None: continue
        mv = i(r["MAG_VARN"])
        if mv is not None and r["MAG_VARN_HEMIS"].strip() == "E": mv = -mv   # store as west-positive like charts? keep sign: W positive
        types[t] += 1
        out.append([r["NAV_ID"].strip(), t, r["NAME"].strip(), lat, lon, r["FREQ"].strip(), r["CHAN"].strip(),
                    f(r["ELEV"], 0), mv, r["NAV_STATUS"].strip(), r["LOW_ALT_ARTCC_ID"].strip(), r["NDB_CLASS_CODE"].strip()])
    print("navaid types", dict(types), flush=True)
    return out

def fixes(tag):
    g = group(tag, "FIX")
    charts = collections.defaultdict(set)
    for r in g.get("FIX_CHRT", []):
        charts[(r["FIX_ID"], r["STATE_CODE"])].add(r["CHARTING_TYPE_DESC"].upper())
    out, kinds = [], collections.Counter()
    for r in g["FIX_BASE"]:
        lat, lon = f(r["LAT_DECIMAL"]), f(r["LONG_DECIMAL"])
        if lat is None or lon is None: continue
        c = set(x.strip().upper() for x in r.get("CHARTS", "").split(",") if x.strip()) | charts[(r["FIX_ID"], r["STATE_CODE"])]
        kinds.update(c)
        flags = 0
        if any("ENROUTE LOW" in x or x == "LOW" for x in c): flags |= 1
        if any("ENROUTE HIGH" in x or x == "HIGH" for x in c): flags |= 2
        if any(k in x for x in c for k in ("IAP", "STAR", "SID", "DP", "APPROACH", "DEPARTURE", "ARRIVAL")): flags |= 4
        if any("VFR" in x or "SECTIONAL" in x or "TAC" in x or "HELICOPTER" in x for x in c) or r["FIX_USE_CODE"].upper().startswith("VFR"): flags |= 8
        if r.get("COMPULSORY", "").strip() not in ("", "N"): flags |= 16
        if flags == 0: continue          # not on any chart
        out.append([r["FIX_ID"].strip(), lat, lon, flags, i(r["MIN_RECEP_ALT"])])
    print("fix chart kinds", kinds.most_common(30), flush=True)
    print("fix use codes", collections.Counter(r["FIX_USE_CODE"] for r in g["FIX_BASE"]).most_common(15), flush=True)
    return out

def artcc(tag):
    g = group(tag, "ARB")
    names = {r["LOCATION_ID"]: r["LOCATION_NAME"] for r in g["ARB_BASE"]}
    segs = collections.defaultdict(list)
    print("ARB altitude/type", collections.Counter((r["ALTITUDE"], r["TYPE"]) for r in g["ARB_SEG"]).most_common(20), flush=True)
    for r in g["ARB_SEG"]:
        lat, lon = f(r["LAT_DECIMAL"], 4), f(r["LONG_DECIMAL"], 4)
        if lat is None or lon is None: continue
        segs[(r["LOCATION_ID"], r["ALTITUDE"].strip(), r["TYPE"].strip())].append((i(r["POINT_SEQ"]) or 0, lat, lon))
    out = []
    for (loc, alt, typ), pts in sorted(segs.items()):
        pts.sort()
        flat = []
        for _, la, lo in pts: flat += [la, lo]
        out.append({"id": loc, "name": names.get(loc, r.get("LOCATION_NAME", loc)), "alt": alt, "type": typ, "pts": flat})
    return out

TOL = float(os.environ.get("AIRSPACE_TOL_DEG", "0.00005"))   # ~5 m: the FAA densifies arcs to thousands of points
stats = [0, 0]

def simplify(points, tol):
    """Douglas-Peucker on (lon, lat) with longitude scaled by cos(lat); keeps the ring closed."""
    n = len(points)
    if n < 5: return list(points)
    import math
    k = math.cos(math.radians(points[0][1]))
    xs = [p[0] * k for p in points]; ys = [p[1] for p in points]
    keep = bytearray(n); keep[0] = keep[-1] = 1
    stack = [(0, n - 1)]
    while stack:
        a, b = stack.pop()
        ax, ay, bx, by = xs[a], ys[a], xs[b], ys[b]
        dx, dy = bx - ax, by - ay
        l2 = dx * dx + dy * dy
        best, idx = -1.0, -1
        for i in range(a + 1, b):
            px, py = xs[i] - ax, ys[i] - ay
            if l2 > 0:
                t = max(0.0, min(1.0, (px * dx + py * dy) / l2))
                ex, ey = px - t * dx, py - t * dy
            else:
                ex, ey = px, py
            d = ex * ex + ey * ey
            if d > best: best, idx = d, i
        if idx >= 0 and best > tol * tol:
            keep[idx] = 1
            stack.append((a, idx)); stack.append((idx, b))
    # A closed ring starts and ends at the same point; split once so DP works on both halves.
    out = [points[i] for i in range(n) if keep[i]]
    return out if len(out) >= 4 else list(points)

def airspace_nasr(eff):
    """Official NASR shapefile: https://nfdc.faa.gov/webContent/28DaySub/<YYYY-MM-DD>/class_airspace_shape_files.zip"""
    import shapefile   # pyshp
    z = zipfile.ZipFile(io.BytesIO(get(f"https://nfdc.faa.gov/webContent/28DaySub/{eff.isoformat()}/class_airspace_shape_files.zip")))
    print("shapefile zip:", [(n, z.getinfo(n).file_size) for n in z.namelist()], flush=True)
    shp = next(n for n in z.namelist() if n.lower().endswith(".shp"))
    stem = shp[:-4]
    find = lambda ext: next(n for n in z.namelist() if n.lower() == (stem + ext).lower())
    prj = next((n for n in z.namelist() if n.lower() == (stem + ".prj").lower()), None)
    if prj: print("projection:", z.read(prj)[:200], flush=True)
    r = shapefile.Reader(shp=io.BytesIO(z.read(shp)), dbf=io.BytesIO(z.read(find(".dbf"))), shx=io.BytesIO(z.read(find(".shx"))))
    names = [f[0] for f in r.fields[1:]]
    print("fields:", names, "records:", len(r), flush=True)
    out, kinds = [], collections.Counter()
    for sr in r.iterShapeRecords():
        p = {k.upper(): v for k, v in zip(names, sr.record)}
        g = lambda k: p.get(k) if not isinstance(p.get(k), str) else p.get(k).strip()
        cls, lt = (g("CLASS") or ""), (g("LOCAL_TYPE") or "")
        kinds[(cls, lt)] += 1
        if cls not in ("B", "C", "D", "E"): continue
        # Class E: surface areas (E2), extensions (E3/E4) and the 700/1,200 ft AGL transition areas (E5).
        if cls == "E" and not any(k in lt.upper() for k in ("E2", "E3", "E4", "E5", "SURFACE", "EXTENSION")): continue
        pts, parts = sr.shape.points, list(sr.shape.parts) + [len(sr.shape.points)]
        rings = []
        for a, b in zip(parts[:-1], parts[1:]):
            ring = simplify(pts[a:b], TOL * 4 if "E5" in lt.upper() else TOL)   # E5 transition areas: ~20 m
            flat = []
            for lon, lat in ring: flat += [round(lat, 5), round(lon, 5)]
            if len(flat) >= 6: rings.append(flat)
            stats[0] += b - a; stats[1] += len(ring)
        if not rings: continue
        out.append({"c": cls, "t": lt, "n": g("NAME") or "", "id": g("IDENT") or "",
                    "lo": g("LOWER_VAL"), "loc": g("LOWER_CODE"), "lod": g("LOWER_DESC"),
                    "hi": g("UPPER_VAL"), "hic": g("UPPER_CODE"), "hid": g("UPPER_DESC"),
                    "hrs": g("WKHR_RMK"), "rings": rings})
    print("NASR airspace kinds", kinds.most_common(), flush=True)
    print(f"points: {stats[0]} in the shapefile, {stats[1]} after simplifying to {TOL} deg", flush=True)
    return out

def airspace():
    base = "https://services6.arcgis.com/ssFJjBXIUyZDrSYZ/arcgis/rest/services/Class_Airspace/FeatureServer/0/query"
    fields = "IDENT,NAME,CLASS,LOCAL_TYPE,TYPE_CODE,UPPER_VAL,UPPER_CODE,UPPER_DESC,LOWER_VAL,LOWER_CODE,LOWER_DESC,WKHR_RMK,SECTOR"
    feats, offset = [], 0
    print("classes:", get(base + "?" + urllib.parse.urlencode({"where": "1=1", "outFields": "CLASS,LOCAL_TYPE",
          "returnDistinctValues": "true", "returnGeometry": "false", "f": "json"}), 120)[:2000].decode(errors="replace"), flush=True)
    while True:
        q = {"where": "CLASS IN ('B','C','D','E')", "outFields": fields, "outSR": "4326", "f": "geojson",
             "geometryPrecision": "4", "maxAllowableOffset": "0.0003", "resultOffset": str(offset),
             "resultRecordCount": "500", "orderByFields": "OBJECTID"}
        page = json.loads(get(base + "?" + urllib.parse.urlencode(q), 300))
        fs = page.get("features", [])
        feats += fs
        print("page", offset, len(fs), flush=True)
        if len(fs) < 500 and not page.get("exceededTransferLimit"): break
        if not fs: break
        offset += len(fs)
    out, kinds = [], collections.Counter()
    for ft in feats:
        p, geom = ft.get("properties") or {}, ft.get("geometry") or {}
        cls, lt = (p.get("CLASS") or "").strip(), (p.get("LOCAL_TYPE") or "").strip()
        kinds[(cls, lt)] += 1
        # Class E: keep only surface areas (E2) and E4 extensions; E5 covers most of the country.
        if cls == "E" and not any(k in lt.upper() for k in ("E2", "E3", "E4", "SURFACE", "EXTENSION")): continue
        polys = geom.get("coordinates", [])
        if geom.get("type") == "Polygon": polys = [polys]
        elif geom.get("type") != "MultiPolygon": continue
        rings = []
        for poly in polys:
            for ring in poly:
                flat = []
                for lon, lat, *_ in ring: flat += [round(lat, 4), round(lon, 4)]
                rings.append(flat)
        out.append({"c": cls, "t": lt, "n": (p.get("NAME") or "").strip(), "id": (p.get("IDENT") or "").strip(),
                    "lo": p.get("LOWER_VAL"), "loc": p.get("LOWER_CODE"), "lod": p.get("LOWER_DESC"),
                    "hi": p.get("UPPER_VAL"), "hic": p.get("UPPER_CODE"), "hid": p.get("UPPER_DESC"),
                    "hrs": p.get("WKHR_RMK"), "rings": rings})
    print("airspace kinds", kinds.most_common(), flush=True)
    return out

def rcag(tag):
    """Center (ARTCC) remote radio sites with VHF frequencies, from NASR FRQ (FACILITY_TYPE RCAG)."""
    rows = group(tag, "FRQ")["FRQ"]
    seen, out = set(), []
    for r in rows:
        if r.get("FACILITY_TYPE") != "RCAG" or r.get("SERVICED_FACILITY") != r.get("FACILITY"):
            continue                                  # site rows only (others repeat it per served airport)
        try:
            f = float(r["FREQ"])
        except (TypeError, ValueError):
            continue
        if f >= 137: continue                          # VHF only
        lat, lon = f_(r.get("LAT_DECIMAL")), f_(r.get("LONG_DECIMAL"))
        key = (r["ARTCC_OR_FSS_ID"], r["FACILITY"], r["FREQ"])
        if lat is None or lon is None or key in seen: continue
        seen.add(key)
        out.append([r["ARTCC_OR_FSS_ID"].strip(), r["FACILITY"].strip(), lat, lon, r["FREQ"].strip(), (r.get("SECTORIZATION") or "").strip()])
    print("RCAG sites/freqs:", len(out), [x for x in out if x[1] in ("LAKE GEORGE", "SARANAC LAKE")][:6], flush=True)
    return out

def moca(tag):
    """MOCA (minimum obstruction clearance altitude) per airway segment from NASR AWY CSV: {"V14": {"FROM>TO": moca}}."""
    g = group(tag, "AWY")
    for k, rows in g.items():
        print("AWY table", k, len(rows), list(rows[0].keys())[:30] if rows else None, flush=True)
    tbl = next((rows for k, rows in g.items() if rows and any("OBSTN" in c or "MOCA" in c for c in rows[0].keys())), None)
    if not tbl:
        print("AWY: no MOCA column found", flush=True); return {}
    cols = list(tbl[0].keys())
    mcol = next(c for c in cols if "OBSTN" in c or "MOCA" in c)
    awy = next((c for c in cols if c in ("AWY_ID", "AWY_DESIGNATION", "REGULATORY_AWY_ID")), None) or next(c for c in cols if "AWY" in c and "ID" in c)
    fcol = next((c for c in cols if c.startswith("FROM_POINT")), None) or next((c for c in cols if c == "POINT_ID"), None)
    tcol = next((c for c in cols if c.startswith("TO_POINT")), None)
    print("AWY columns used:", awy, fcol, tcol, mcol, "sample:", {k: tbl[0][k] for k in (awy, fcol, tcol, mcol) if k}, flush=True)
    out = collections.defaultdict(dict)
    rows = tbl
    for i, r in enumerate(rows):
        v = (r.get(mcol) or "").strip()
        if not v.isdigit(): continue
        a, f = r.get(awy, "").strip(), (r.get(fcol) or "").strip()
        t = (r.get(tcol) or "").strip() if tcol else ""
        if not t and i + 1 < len(rows) and rows[i + 1].get(awy, "").strip() == a:
            t = (rows[i + 1].get(fcol) or "").strip()
        if a and f and t:
            out[a][f + ">" + t] = int(v)
    print("MOCA airways:", len(out), "V14 sample:", list(out.get("V14", {}).items())[:4], flush=True)
    return dict(out)

def f_(v):
    try: return round(float(v), 5)
    except (TypeError, ValueError): return None

def sua():
    """Special use airspace (prohibited, restricted, warning, alert, MOA…) from the FAA AIS service."""
    base = "https://services6.arcgis.com/ssFJjBXIUyZDrSYZ/arcgis/rest/services/Special_Use_Airspace/FeatureServer/0/query"
    fields = "NAME,TYPE_CODE,CLASS,UPPER_VAL,UPPER_CODE,UPPER_DESC,LOWER_VAL,LOWER_CODE,LOWER_DESC,TIMESOFUSE,CONT_AGENT,COMM_NAME,CITY,STATE,REMARKS,GMTOFFSET"
    feats, offset = [], 0
    while True:
        q = {"where": "1=1", "outFields": fields, "outSR": "4326", "f": "geojson", "geometryPrecision": "5",
             "maxAllowableOffset": "0.0001", "resultOffset": str(offset), "resultRecordCount": "500", "orderByFields": "OBJECTID"}
        page = json.loads(get(base + "?" + urllib.parse.urlencode(q), 300))
        fs = page.get("features", [])
        feats += fs
        if not fs or (len(fs) < 500 and not page.get("exceededTransferLimit")): break
        offset += len(fs)
    out, kinds = [], collections.Counter()
    for ft in feats:
        p, geom = ft.get("properties") or {}, ft.get("geometry") or {}
        t = (p.get("TYPE_CODE") or "").strip()
        kinds[t] += 1
        polys = geom.get("coordinates", [])
        if geom.get("type") == "Polygon": polys = [polys]
        elif geom.get("type") != "MultiPolygon": continue
        rings = []
        for poly in polys:
            for ring in poly:
                flat = []
                for lon, lat, *_ in ring: flat += [round(lat, 5), round(lon, 5)]
                rings.append(flat)
        out.append({"c": t, "n": (p.get("NAME") or "").strip(),
                    "lo": p.get("LOWER_VAL"), "loc": p.get("LOWER_CODE"), "lod": p.get("LOWER_DESC"),
                    "hi": p.get("UPPER_VAL"), "hic": p.get("UPPER_CODE"), "hid": p.get("UPPER_DESC"),
                    "hrs": p.get("TIMESOFUSE"), "agency": p.get("CONT_AGENT"), "comm": p.get("COMM_NAME"),
                    "rmk": p.get("REMARKS"), "rings": rings})
    print("SUA types", kinds.most_common(), flush=True)
    return out

def main():
    os.makedirs(OUT, exist_ok=True)
    eff = effective()
    tag = eff.strftime("%d_%b_%Y")
    n, fx, a = navaids(tag), fixes(tag), artcc(tag)
    try:
        cls, src = airspace_nasr(eff), "NASR class_airspace_shape_files"
        if len(cls) < 1000: raise ValueError(f"only {len(cls)} areas")
    except Exception as e:
        print("NASR shapefile failed, using FAA AIS service:", repr(e), flush=True)
        cls, src = airspace(), "FAA AIS Class_Airspace service"
    s = sua()
    centers = {"sites": rcag(tag), "names": {b["id"]: b["name"] for b in a}}
    try:
        mo = moca(tag)
    except Exception as e:
        import traceback; traceback.print_exc(); mo = {}
    e5 = [x for x in cls if "E5" in (x["t"] or "").upper()]
    cls = [x for x in cls if "E5" not in (x["t"] or "").upper()]
    pack(n, "navaids.zlib"); pack(fx, "fixes.zlib"); pack(a, "artcc.zlib"); pack(cls, "airspace.zlib")
    pack(e5, "classe5.zlib"); pack(s, "sua.zlib"); pack(centers, "centers.zlib"); pack(mo, "moca.zlib")
    meta = {"effective": eff.isoformat(), "built": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
            "navaids": len(n), "fixes": len(fx), "artcc": len(a), "airspace": len(cls), "airspaceSource": src, "sua": len(s), "classE5": len(e5), "rcag": len(centers["sites"])}
    import cifp_build
    try:
        meta.update(cifp_build.main(eff))
        # Cross-check CIFP coordinates against NASR fixes (catches column-offset mistakes).
        appr = json.loads(zlib.decompress(open("aero/approaches.zlib", "rb").read(), -15))
        nasr_fix = {}
        for x in fx: nasr_fix.setdefault(x[0], (x[1], x[2]))
        errs = []
        for apt in ("KBED", "KALB", "KBOS", "KSCH"):
            for p in appr.get(apt, []):
                for leg in [l for t in p["trans"].values() for l in t] + p["final"]:
                    if leg[0] in nasr_fix:
                        la, lo = nasr_fix[leg[0]]
                        errs.append(math.hypot((la - leg[1]) * 60, (lo - leg[2]) * 60 * math.cos(math.radians(la))))
        errs.sort()
        print("CIFP vs NASR fix distance (NM): n=%d median=%.3f max=%.3f" % (len(errs), errs[len(errs)//2] if errs else -1, errs[-1] if errs else -1), flush=True)
    except Exception as e:
        import traceback; traceback.print_exc()
        print("CIFP step failed:", repr(e), flush=True)
    json.dump(meta, open(os.path.join(OUT, "aero-meta.json"), "w"))
    print(meta)
    # Spot checks
    for nid in ("CAM", "ALB", "GDM", "TOP"):
        print("navaid", [x for x in n if x[0] == nid][:2])
    print("R-2601 etc", [(x["c"], x["n"], x["lo"], x["hi"], x["hrs"]) for x in s if x["n"].startswith(("R-", "P-"))][:5])
    print("BOS class B", [(x["c"], x["n"], x["lo"], x["hi"]) for x in cls if x["id"] == "BOS"][:6])

if __name__ == "__main__":
    main()
