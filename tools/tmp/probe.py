import sys, collections; sys.path.insert(0, "tools")
from aero_build import group
from nasr_build import effective
rows = [r for r in group(effective().strftime("%d_%b_%Y"), "FRQ")["FRQ"] if r.get("FACILITY_TYPE") == "RCAG"]
print("USE", collections.Counter(r["FREQ_USE"] for r in rows).most_common(10))
print("ID", collections.Counter(r["ARTCC_OR_FSS_ID"] for r in rows).most_common(5))
for r in rows:
    if r["ARTCC_OR_FSS_ID"] == "ZBW" and r["SERVICED_STATE"] == "NY": print({k: r[k] for k in ("FACILITY","FAC_NAME","ARTCC_OR_FSS_ID","SERVICED_FACILITY","SERVICED_FAC_NAME","LAT_DECIMAL","LONG_DECIMAL","FREQ","FREQ_USE","SECTORIZATION","REMARK")})
