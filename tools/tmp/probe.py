import sys, collections; sys.path.insert(0, "tools")
from aero_build import group
from nasr_build import effective
rows = group(effective().strftime("%d_%b_%Y"), "FRQ")["FRQ"]
print(list(rows[0].keys()))
print(collections.Counter(r.get("FACILITY_TYPE") for r in rows).most_common(20))
print(collections.Counter(r.get("SERVICED_SITE_TYPE") for r in rows).most_common(20))
n = 0
for r in rows:
    s = str(r).upper()
    if ("RCAG" in s or "ARTCC" in s) and ("SARANAC" in s or "ALBANY" in s or "BOSTON" in s):
        print(r); n += 1
        if n > 8: break
