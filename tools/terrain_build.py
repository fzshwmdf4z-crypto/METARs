#!/usr/bin/env python3
"""SRTM terrain tiles for the METARs app (Northeast US).

Source: NASA SRTM GL1 (void-filled, 1 arc-second) GeoTIFFs as mirrored publicly by OpenTopography:
  https://opentopography.s3.sdsc.edu/raster/SRTM_GL1/SRTM_GL1_srtm/N42W074.tif
Each 1x1 degree tile is reduced to 1200x1200 cells of 3 arc-seconds (~90 m), taking the MAXIMUM of each
3x3 block so peaks are never under-reported. Elevations are metres (int16), row 0 = north edge.
Output (./out): <name>.ter (raw DEFLATE of row-delta int16 LE), terrain-index.json
"""
import json, os, sys, time, urllib.request, zlib, datetime
import numpy as np
import tifffile

LAT = range(40, 48)          # N40..N47
LON = range(-80, -66)        # W080..W067
BASE = "https://opentopography.s3.sdsc.edu/raster/SRTM_GL1/SRTM_GL1_srtm/"

def name(lat, lon):
    return f"{'N' if lat >= 0 else 'S'}{abs(lat):02d}{'W' if lon < 0 else 'E'}{abs(lon):03d}"

def main():
    os.makedirs("out", exist_ok=True)
    tiles = []
    for lat in LAT:
        for lon in LON:
            n = name(lat, lon)
            try:
                req = urllib.request.Request(BASE + n + ".tif", headers={"User-Agent": "METARs-iOS-terrain/1.0"})
                with urllib.request.urlopen(req, timeout=300) as r:
                    data = r.read()
            except Exception as e:
                print("skip", n, e); continue
            import io
            a = tifffile.imread(io.BytesIO(data)).astype(np.int32)
            a[a < -1000] = 0                       # voids / nodata
            h, w = a.shape
            a = a[: (h // 3) * 3, : (w // 3) * 3]
            g = a.reshape(a.shape[0] // 3, 3, a.shape[1] // 3, 3).max(axis=(1, 3))
            g = np.clip(g, -500, 9000).astype(np.int16)
            if g.max() <= 0:
                print("all water", n); continue
            d = g.copy()
            d[:, 1:] = (g[:, 1:].astype(np.int32) - g[:, :-1].astype(np.int32)).astype(np.int16)
            c = zlib.compressobj(9, zlib.DEFLATED, -15)
            blob = c.compress(d.astype("<i2").tobytes()) + c.flush()
            open(f"out/{n}.ter", "wb").write(blob)
            tiles.append({"name": n, "lat": lat, "lon": lon, "size": int(g.shape[0]), "bytes": len(blob),
                          "maxM": int(g.max())})
            print(n, g.shape, len(blob), "max", int(g.max()))
            time.sleep(0.2)
    json.dump({"region": "Northeast US (N40–N47, W080–W067)",
               "source": "NASA SRTM GL1 v003 1 arc-second, void-filled (OpenTopography mirror)",
               "resolution": "3 arc-seconds (~90 m), max of 3x3 1-arc-second samples",
               "built": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
               "tiles": tiles}, open("out/terrain-index.json", "w"))
    print("tiles:", len(tiles), "total bytes:", sum(t["bytes"] for t in tiles))

if __name__ == "__main__":
    main()
