#!/usr/bin/env python3
"""Check whether current d-TPP charts for a few airports carry ISO 32000 geospatial viewports."""
import io, urllib.request, xml.etree.ElementTree as ET, datetime
from pypdf import PdfReader

ANCHOR = datetime.datetime(2026, 11, 26, 9, 1)
def cycle():
    now = datetime.datetime.utcnow()
    eff = ANCHOR + datetime.timedelta(days=28 * ((now - ANCHOR).days // 28))
    n, d = 1, eff
    while (d - datetime.timedelta(days=28)).year == eff.year:
        d -= datetime.timedelta(days=28); n += 1
    return f"{eff.year % 100:02d}{n:02d}"

def get(url):
    return urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "METARs-check"}), timeout=120).read()

c = cycle()
root = ET.fromstring(get(f"https://aeronav.faa.gov/d-tpp/{c}/xml_data/d-tpp_Metafile.xml"))
for apt in root.iter("airport_name"):
    if apt.get("apt_ident") not in ("5B2", "BED", "ALB"):
        continue
    for rec in apt.findall("record")[:6]:
        code, name, pdf = rec.findtext("chart_code"), rec.findtext("chart_name"), rec.findtext("pdf_name")
        if code not in ("APD", "IAP"):
            continue
        page = PdfReader(io.BytesIO(get(f"https://aeronav.faa.gov/d-tpp/{c}/{pdf}"))).pages[0]
        vps = page.get("/VP")
        info = "NO /VP"
        if vps:
            vps = vps.get_object()
            parts = []
            for vp in vps:
                vp = vp.get_object()
                m = vp.get("/Measure")
                m = m.get_object() if m else {}
                parts.append(f"BBox={list(map(float, vp.get('/BBox', [])))} GPTS={len(m.get('/GPTS', []))} LPTS={len(m.get('/LPTS', []))} Subtype={m.get('/Subtype')}")
            info = " | ".join(parts)
        print(f"{apt.get('apt_ident'):4} {code:4} {name[:40]:40} {pdf:16} {info}", flush=True)
