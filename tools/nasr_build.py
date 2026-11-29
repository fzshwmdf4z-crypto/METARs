#!/usr/bin/env python3
"""Download FAA NASR 28-day CSV groups and build a compact per-airport JSON.

Outputs (in ./out):
  airports.zlib   raw-deflate JSON: {"effective": "...", "airports": {ARPT_ID: {table: [rows]}}}
  meta.json       {"effective": "YYYY-MM-DD", "count": N, "bytes": N}
  schema.txt      headers, data-structure files, and sample rows (for development)
"""
import csv, io, json, os, sys, zipfile, zlib, datetime, urllib.request

GROUPS = ["APT", "FRQ", "ATC", "AWOS"]
SAMPLES = {"5B2", "BED", "ALB", "GFL", "KBED", "KALB"}
KEY_CANDIDATES = ["ARPT_ID", "SERVICED_FACILITY", "FACILITY_ID", "ASOS_AWOS_ID", "LOCATION_ID"]
ANCHOR = datetime.date(2026, 11, 26)

def effective(today=None):
    today = today or datetime.datetime.utcnow().date()
    n = (today - ANCHOR).days // 28
    return ANCHOR + datetime.timedelta(days=28 * n)

def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "METARs-iOS-nasr/1.0"})
    with urllib.request.urlopen(req, timeout=300) as r:
        return r.read()

def main():
    eff = effective()
    tag = eff.strftime("%d_%b_%Y")
    os.makedirs("out", exist_ok=True)
    schema = io.StringIO()
    airports = {}
    for g in GROUPS:
        url = f"https://nfdc.faa.gov/webContent/28DaySub/extra/{tag}_{g}_CSV.zip"
        print("GET", url, flush=True)
        z = zipfile.ZipFile(io.BytesIO(fetch(url)))
        for name in sorted(z.namelist()):
            if not name.lower().endswith(".csv"):
                continue
            text = z.read(name).decode("latin-1")
            rows = list(csv.DictReader(io.StringIO(text, newline="")))
            base = os.path.basename(name)
            schema.write(f"\n===== {g}/{base}  rows={len(rows)}\n")
            if "STRUCTURE" in base.upper():
                schema.write(text[:20000] + "\n")
                continue
            cols = rows[0].keys() if rows else []
            schema.write("COLUMNS: " + ", ".join(cols) + "\n")
            key = next((k for k in KEY_CANDIDATES if k in cols), None)
            schema.write(f"KEY: {key}\n")
            for r in rows:
                if key and r.get(key, "").strip() in SAMPLES:
                    schema.write(json.dumps({k: v for k, v in r.items() if v and v.strip()}) + "\n")
            if not key:
                continue
            table = base.rsplit(".", 1)[0]
            for r in rows:
                k = r.get(key, "").strip()
                if not k:
                    continue
                slim = {c: v.strip() for c, v in r.items() if c and v and v.strip() and c != "EFF_DATE"}
                airports.setdefault(k, {}).setdefault(table, []).append(slim)
    payload = json.dumps({"effective": eff.isoformat(), "airports": airports},
                         separators=(",", ":")).encode()
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    blob = c.compress(payload) + c.flush()
    open("out/airports.zlib", "wb").write(blob)
    json.dump({"effective": eff.isoformat(), "count": len(airports),
               "raw_bytes": len(payload), "bytes": len(blob)}, open("out/meta.json", "w"))
    open("out/schema.txt", "w").write(schema.getvalue())
    print("airports:", len(airports), "raw:", len(payload), "deflated:", len(blob))

if __name__ == "__main__":
    main()
