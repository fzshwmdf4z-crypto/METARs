import sys; sys.path.insert(0, "tools")
from aero_build import group
from nasr_build import effective
g = group(effective().strftime("%d_%b_%Y"), "AFF")
for k, rows in g.items():
    print("==", k, len(rows)); print(list(rows[0].keys()) if rows else None)
    for r in rows[:3]: print(r)
    if k.endswith("FRQ"):
        for r in rows:
            if "SARANAC" in str(r).upper() or "ALBANY" in str(r).upper(): print("NE:", r)
