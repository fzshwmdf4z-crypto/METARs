#!/usr/bin/env python3
"""Build compact airport data for the METARs app from the FAA NASR 28-day subscription (CSV).

Source: https://nfdc.faa.gov/webContent/28DaySub/extra/<DD_Mon_YYYY>_<GROUP>_CSV.zip
Outputs (./out), all JSON compressed with raw DEFLATE:
  index.zlib        [[id, icao, name, city, state, lat, lon, site_type, use, tower], ...]
  state-XX.zlib     {id: airport detail}
  meta.json         {"effective": "YYYY-MM-DD", "count": N, "states": [...]}
"""
import csv, io, json, os, zipfile, zlib, datetime, urllib.request
from collections import defaultdict

ANCHOR = datetime.date(2026, 11, 26)
NAVAID_WORDS = ("VOR", "NDB", "TACAN", "DME", "MARKER", "LOM", "FSS", "RCO", "RCAG", "ARTCC", "CONSOLAN")

def effective(today=None):
    today = today or datetime.datetime.now(datetime.timezone.utc).date()
    return ANCHOR + datetime.timedelta(days=28 * ((today - ANCHOR).days // 28))

def fetch_group(tag, group):
    url = f"https://nfdc.faa.gov/webContent/28DaySub/extra/{tag}_{group}_CSV.zip"
    print("GET", url, flush=True)
    req = urllib.request.Request(url, headers={"User-Agent": "METARs-iOS-nasr/1.0"})
    with urllib.request.urlopen(req, timeout=300) as r:
        z = zipfile.ZipFile(io.BytesIO(r.read()))
    tables = {}
    for name in z.namelist():
        base = os.path.basename(name).rsplit(".", 1)[0]
        if name.lower().endswith(".csv") and "STRUCTURE" not in base.upper():
            text = z.read(name).decode("latin-1")
            tables[base] = [{k: (v or "").strip() for k, v in r.items() if k}
                            for r in csv.DictReader(io.StringIO(text, newline=""))]
    return tables

def num(v):
    try:
        f = float(v)
        return int(f) if f.is_integer() else f
    except (TypeError, ValueError):
        return None

def clean(d):
    return {k: v for k, v in d.items() if v not in (None, "", [], {})}

def main():
    eff = effective()
    tag = eff.strftime("%d_%b_%Y")
    apt = fetch_group(tag, "APT")
    frq = fetch_group(tag, "FRQ")["FRQ"]
    atc = fetch_group(tag, "ATC")
    awos = fetch_group(tag, "AWOS")["AWOS"]

    by = lambda rows, key: (lambda d: [d[r.get(key, "")].append(r) for r in rows] and d)(defaultdict(list))
    att = by(apt["APT_ATT"], "ARPT_ID")
    con = by(apt["APT_CON"], "ARPT_ID")
    rmk = by(apt["APT_RMK"], "ARPT_ID")
    rwy = by(apt["APT_RWY"], "ARPT_ID")
    rend = by(apt["APT_RWY_END"], "ARPT_ID")
    arr = by(apt.get("APT_ARS", []), "ARPT_ID")
    freqs = by([f for f in frq if not any(w in f.get("SERVICED_SITE_TYPE", "") for w in NAVAID_WORDS)],
               "SERVICED_FACILITY")
    atc_base = {r["FACILITY_ID"]: r for r in atc["ATC_BASE"]}
    atis = by(atc["ATC_ATIS"], "FACILITY_ID")
    atc_rmk = by(atc["ATC_RMK"], "FACILITY_ID")
    atc_svc = by(atc["ATC_SVC"], "FACILITY_ID")
    wx_by_site = by(awos, "SITE_NO")

    index, states = [], defaultdict(dict)
    for b in apt["APT_BASE"]:
        aid = b["ARPT_ID"]
        lat, lon = num(b.get("LAT_DECIMAL")), num(b.get("LONG_DECIMAL"))
        row = [aid, b.get("ICAO_ID", ""), b.get("ARPT_NAME", ""), b.get("CITY", ""),
               b.get("STATE_CODE", ""), lat, lon, b.get("SITE_TYPE_CODE", ""),
               b.get("FACILITY_USE_CODE", ""), b.get("TWR_TYPE_CODE", "")]
        index.append(row)

        ends = defaultdict(list)
        for e in rend.get(aid, []):
            arrest = [a.get("ARREST_DEVICE_CODE") for a in arr.get(aid, [])
                      if a.get("RWY_END_ID") == e.get("RWY_END_ID")]
            ends[e.get("RWY_ID")].append(clean({
                "id": e.get("RWY_END_ID"), "trueHdg": num(e.get("TRUE_ALIGNMENT")),
                "elev": num(e.get("RWY_END_ELEV")), "tdze": num(e.get("TDZ_ELEV")),
                "ils": e.get("ILS_TYPE"), "rightTraffic": e.get("RIGHT_HAND_TRAFFIC_PAT_FLAG") == "Y",
                "marking": " ".join(filter(None, [e.get("RWY_MARKING_TYPE_CODE"), e.get("RWY_MARKING_COND")])),
                "vgsi": e.get("VGSI_CODE"), "gpa": num(e.get("VISUAL_GLIDE_PATH_ANGLE")),
                "tch": num(e.get("THR_CROSSING_HGT")), "als": e.get("APCH_LGT_SYSTEM_CODE"),
                "reil": e.get("RWY_END_LGTS_FLAG") == "Y", "cl": e.get("CNTRLN_LGTS_AVBL_FLAG") == "Y",
                "tdz": e.get("TDZ_LGT_AVBL_FLAG") == "Y", "rvr": e.get("RWY_VISUAL_RANGE_EQUIP_CODE"),
                "dthr": num(e.get("DISPLACED_THR_LEN")),
                "tora": num(e.get("TKOF_RUN_AVBL")), "toda": num(e.get("TKOF_DIST_AVBL")),
                "asda": num(e.get("ACLT_STOP_DIST_AVBL")), "lda": num(e.get("LNDG_DIST_AVBL")),
                "obst": clean({"type": e.get("OBSTN_TYPE"), "hgt": num(e.get("OBSTN_HGT")),
                               "dist": num(e.get("DIST_FROM_THR")), "offset": num(e.get("CNTRLN_OFFSET")),
                               "side": e.get("CNTRLN_DIR_CODE"), "slope": num(e.get("OBSTN_CLNC_SLOPE")),
                               "marked": e.get("OBSTN_MRKD_CODE")}),
                "lahso": e.get("LAHSO_DESC"), "arrest": ", ".join(filter(None, arrest)),
            }))

        runways = [clean({
            "id": r.get("RWY_ID"), "len": num(r.get("RWY_LEN")), "wid": num(r.get("RWY_WIDTH")),
            "surf": r.get("SURFACE_TYPE_CODE"), "cond": r.get("COND"), "treat": r.get("TREATMENT_CODE"),
            "lights": r.get("RWY_LGT_CODE"),
            "pcn": " ".join(filter(None, [r.get("PAVEMENT_CLASSIFICATION"), r.get("PCN_PCR_NUMBER"),
                                          r.get("PAVEMENT_TYPE_CODE"), r.get("SUBGRADE_STRENGTH_CODE"),
                                          r.get("TIRE_PRES_CODE"), r.get("DTRM_METHOD_CODE")])),
            "wt": clean({"S": num(r.get("GROSS_WT_SW")), "D": num(r.get("GROSS_WT_DW")),
                         "2S": num(r.get("GROSS_WT_DTW")), "2D": num(r.get("GROSS_WT_DDTW"))}),
            "ends": ends.get(r.get("RWY_ID"), []),
        }) for r in rwy.get(aid, [])]
        # 11th index field: true headings (0-179) of up to 4 runways, longest first (map symbol).
        hdgs = []
        for r in runways:
            if (r.get("id") or "").upper().startswith(("H", "B")) and not any(c.isdigit() for c in (r.get("id") or "")[:1]):
                continue                     # helipads / balloon pads
            hdg = next((e["trueHdg"] for e in r.get("ends", []) if e.get("trueHdg") is not None), None)
            if hdg is None:
                d = "".join(ch for ch in (r.get("id") or "").split("/")[0] if ch.isdigit())
                hdg = int(d) * 10 if d and 1 <= int(d) <= 36 else None
            if hdg is not None:
                hdgs.append(((r.get("len") or 0), int(hdg) % 180))
        hdgs.sort(reverse=True)
        row.append([h for _, h in hdgs[:4]] or None)
        # 12th/13th: longest runway and longest hard-surfaced runway (ft), for "nearest suitable airport".
        hard = ("ASPH", "CONC", "BIT", "PEM", "TRTD")
        lens = [(r.get("len") or 0) for r in runways if not (r.get("id") or "").upper().startswith("H")]
        hlens = [(r.get("len") or 0) for r in runways
                 if any(h in (r.get("surf") or "").upper() for h in hard) and not (r.get("id") or "").upper().startswith("H")]
        row.append(max(lens) if lens else 0)
        row.append(max(hlens) if hlens else 0)

        a = atc_base.get(aid, {})
        detail = clean({
            "id": aid, "icao": b.get("ICAO_ID"), "name": b.get("ARPT_NAME"), "city": b.get("CITY"),
            "state": b.get("STATE_CODE"), "county": b.get("COUNTY_NAME"), "site": b.get("SITE_TYPE_CODE"),
            "use": b.get("FACILITY_USE_CODE"), "own": b.get("OWNERSHIP_TYPE_CODE"),
            "status": b.get("ARPT_STATUS"), "lat": lat, "lon": lon,
            "latDMS": f'{b.get("LAT_DEG")}-{b.get("LAT_MIN")}-{b.get("LAT_SEC")}{b.get("LAT_HEMIS")}',
            "lonDMS": f'{b.get("LONG_DEG")}-{b.get("LONG_MIN")}-{b.get("LONG_SEC")}{b.get("LONG_HEMIS")}',
            "elev": num(b.get("ELEV")), "tpa": num(b.get("TPA")),
            "magVar": (b.get("MAG_VARN", "") + b.get("MAG_HEMIS", "")) or None,
            "sectional": b.get("CHART_NAME"),
            "fromCity": " ".join(filter(None, [b.get("DIST_CITY_TO_AIRPORT"), b.get("DIRECTION_CODE")])),
            "artcc": " ".join(filter(None, [b.get("ARTCC_NAME"), f'({b["RESP_ARTCC_ID"]})' if b.get("RESP_ARTCC_ID") else ""])),
            "fss": " ".join(filter(None, [b.get("FSS_NAME"), f'({b["FSS_ID"]})' if b.get("FSS_ID") else ""])),
            "fssPhone": b.get("TOLL_FREE_NO") or b.get("PHONE_NO"),
            "notam": b.get("NOTAM_ID"), "fuel": b.get("FUEL_TYPES"),
            "airframe": b.get("AIRFRAME_REPAIR_SER_CODE"), "powerplant": b.get("PWR_PLANT_REPAIR_SER"),
            "oxygen": " / ".join(filter(None, [b.get("BOTTLED_OXY_TYPE"), b.get("BULK_OXY_TYPE")])),
            "lighting": b.get("LGT_SKED"), "beacon": b.get("BCN_LGT_SKED"), "beaconColor": b.get("BCN_LENS_COLOR"),
            "tower": b.get("TWR_TYPE_CODE"), "landingFee": b.get("LNDG_FEE_FLAG"),
            "segCircle": b.get("SEG_CIRCLE_MKR_FLAG"), "windIndicator": b.get("WIND_INDCR_FLAG"),
            "far139": b.get("FAR_139_TYPE_CODE"), "customs": b.get("CUST_FLAG"),
            "activated": b.get("ACTIVATION_DATE"), "lastInspection": b.get("LAST_INSPECTION"),
            "services": b.get("OTHER_SERVICES"),
            "storage": ", ".join(n for n, f in [("hangar", "TRNS_STRG_HGR_FLAG"), ("tiedown", "TRNS_STRG_TIE_FLAG"),
                                                ("buoy", "TRNS_STRG_BUOY_FLAG")] if b.get(f) == "Y"),
            "attendance": [" ".join(filter(None, [x.get("MONTH"), x.get("DAY"), x.get("HOUR")])) for x in att.get(aid, [])],
            "contacts": [clean({"title": c.get("TITLE"), "name": c.get("NAME"), "phone": c.get("PHONE_NO"),
                                "addr": ", ".join(filter(None, [c.get("ADDRESS1"), c.get("ADDRESS2"), c.get("TITLE_CITY"),
                                                                 " ".join(filter(None, [c.get("STATE"), c.get("ZIP_CODE")]))]))})
                         for c in con.get(aid, [])],
            "runways": runways,
            "freqs": [clean({"use": f.get("FREQ_USE"), "freq": f.get("FREQ"), "fac": f.get("FACILITY"),
                             "facName": f.get("FAC_NAME"), "type": f.get("FACILITY_TYPE"),
                             "call": f.get("TOWER_OR_COMM_CALL") or f.get("PRIMARY_APPROACH_RADIO_CALL"),
                             "sector": f.get("SECTORIZATION"), "hours": f.get("TOWER_HRS"), "rmk": f.get("REMARK")})
                      for f in freqs.get(aid, [])],
            "atc": clean({"towerCall": a.get("TWR_CALL"), "towerHours": a.get("TWR_HRS"),
                          "operator": a.get("TWR_OPERATOR_CODE"),
                          "approach": " ".join(filter(None, [a.get("PRIMARY_APCH_RADIO_CALL"), f'({a["APCH_P_PROVIDER"]})' if a.get("APCH_P_PROVIDER") else ""])),
                          "departure": " ".join(filter(None, [a.get("PRIMARY_DEP_RADIO_CALL"), f'({a["DEP_P_PROVIDER"]})' if a.get("DEP_P_PROVIDER") else ""])),
                          "controlHours": a.get("CTL_PRVDING_HRS"),
                          "services": [s.get("CTL_SVC") for s in atc_svc.get(aid, []) if s.get("CTL_SVC")],
                          "atis": [clean({"desc": x.get("DESCRIPTION"), "hours": x.get("ATIS_HRS"), "phone": x.get("ATIS_PHONE_NO")})
                                   for x in atis.get(aid, [])],
                          "remarks": [x.get("REMARK") for x in atc_rmk.get(aid, []) if x.get("REMARK")]}),
            "wx": [clean({"id": w.get("ASOS_AWOS_ID"), "type": w.get("ASOS_AWOS_TYPE"), "phone": w.get("PHONE_NO"),
                          "phone2": w.get("SECOND_PHONE_NO"), "rmk": w.get("REMARK")})
                   for w in wx_by_site.get(b.get("SITE_NO"), [])],
            "remarks": [clean({"ref": r.get("REF_COL_NAME"), "tab": r.get("TAB_NAME"), "el": r.get("ELEMENT"),
                               "text": r.get("REMARK")}) for r in rmk.get(aid, []) if r.get("REMARK")],
        })
        states[b.get("STATE_CODE") or "XX"][aid] = detail

    os.makedirs("out", exist_ok=True)
    def write(path, obj):
        raw = json.dumps(obj, separators=(",", ":")).encode()
        c = zlib.compressobj(9, zlib.DEFLATED, -15)
        blob = c.compress(raw) + c.flush()
        open(path, "wb").write(blob)
        return len(raw), len(blob)
    sizes = {"index": write("out/index.zlib", index)}

    # Airports with Digital ATIS (per NASR ATC/frequency records), for the app's D-ATIS buttons.
    icao_by_id = {b["ARPT_ID"]: b.get("ICAO_ID", "") for b in apt["APT_BASE"]}
    datis = set()
    for r in atc["ATC_ATIS"]:
        if "D-ATIS" in r.get("DESCRIPTION", "").upper():
            datis.add(r["FACILITY_ID"])
    for f in frq:
        if f.get("FREQ_USE", "").upper().startswith("D-ATIS") and f.get("SERVICED_FACILITY") in icao_by_id:
            datis.add(f["SERVICED_FACILITY"])
    json.dump({"effective": eff.isoformat(),
               "airports": sorted([{"id": d, "icao": icao_by_id.get(d, "")} for d in datis], key=lambda x: x["id"])},
              open("out/datis.json", "w"))
    print("D-ATIS airports:", len(datis))
    for st, d in states.items():
        sizes[st] = write(f"out/state-{st}.zlib", d)
    json.dump({"effective": eff.isoformat(), "count": len(index), "states": sorted(states), "indexVersion": 4},
              open("out/meta.json", "w"))
    biggest = sorted(sizes.items(), key=lambda kv: -kv[1][0])[:5]
    print("airports:", len(index), "biggest (raw, deflated):", biggest)

if __name__ == "__main__":
    main()
