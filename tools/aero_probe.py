import csv, io, os, zipfile, json, urllib.request, sys
sys.path.insert(0, "tools")
from nasr_build import effective
tag = effective().strftime("%d_%b_%Y")
def get(url, t=300):
    req = urllib.request.Request(url, headers={"User-Agent": "METARs-iOS-aero/1.0"})
    with urllib.request.urlopen(req, timeout=t) as r: return r.read()
for g in ["NAV", "FIX", "ARB", "CLS_ARSP"]:
    url = f"https://nfdc.faa.gov/webContent/28DaySub/extra/{tag}_{g}_CSV.zip"
    try:
        z = zipfile.ZipFile(io.BytesIO(get(url)))
    except Exception as e:
        print("FAIL", g, e); continue
    for n in z.namelist():
        print("==", g, n, z.getinfo(n).file_size)
        if n.lower().endswith(".csv"):
            rows = list(csv.reader(io.StringIO(z.read(n).decode("latin-1"))))
            print(len(rows), "rows")
            for r in rows[:3]: print(r)
base = "https://services6.arcgis.com/ssFJjBXIUyZDrSYZ/arcgis/rest/services"
for svc in ["Class_Airspace", "Boundary_Airspace", "Special_Use_Airspace", "NAVAIDSystem", "DesignatedPoints"]:
    try:
        info = json.loads(get(f"{base}/{svc}/FeatureServer/0?f=json", 60))
        print("##", svc, info.get("name"), info.get("geometryType"), info.get("maxRecordCount"))
        print([f["name"] for f in info.get("fields", [])])
        cnt = json.loads(get(f"{base}/{svc}/FeatureServer/0/query?where=1%3D1&returnCountOnly=true&f=json", 60))
        print("count", cnt)
        one = json.loads(get(f"{base}/{svc}/FeatureServer/0/query?where=1%3D1&outFields=*&resultRecordCount=2&returnGeometry=false&f=json", 60))
        for f in one.get("features", []): print(f["attributes"])
    except Exception as e:
        print("FAIL", svc, e)
