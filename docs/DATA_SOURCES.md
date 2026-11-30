# AeroPulse – external data sources and data requirements

AeroPulse (formerly "METARs") is a personal iPhone aviation app. This document lists every external
service the app talks to: what it pulls, the URL and mechanism, how often, roughly how many bytes,
and what is kept on the phone. It also covers the GitHub Actions jobs that repackage large
government datasets, so the phone never downloads them raw.

Sizes marked **measured** come from the files published in this repository's releases for the
2026-11-26 cycle (checked November 30, 2026). Other sizes are typical figures, marked **approx.**

Every network request goes through one gate (`NetGate`, `Sources/ConstrainedNetwork.swift`), which
enforces constrained-network mode (§8).

---

## 1. How data reaches the app

| Pattern | What happens | Examples |
|---|---|---|
| **Live** | The phone calls the provider's API when the data is shown, sometimes on a timer. Little or nothing is kept. | METARs, TAFs, map weather, TFRs, winds aloft, terrain samples for IFR minimums, adsb.fi traffic, D-ATIS text, NOTAMs |
| **Repackaged and cached** | A GitHub Actions job downloads the official file, converts it into small compressed files and publishes them as a GitHub **release**. The phone downloads them once per data cycle and keeps them. | FAA NASR airport data, D-ATIS list; navaids, fixes, airspace, special use airspace, approaches, airways, preferred routes; FAA obstacles; SRTM terrain |
| **Fetched once and saved** | The phone downloads the official file directly and keeps it until the cycle ends. | d-TPP chart index, chart PDFs for offline airports, FAA chart tiles (VFR/TAC/IFR), TFR shapes |
| **Embedded web page** | The app shows the provider's own page in an in-app browser. Data use depends on the page. | 1800wxBrief, AWC GFA and prog charts, LiveATC, FAA NOTAM Search, tfr.faa.gov detail pages |
| **Local** | No internet. | Garmin GDL 39 over Bluetooth (GPS, traffic, FIS-B) |

Repackaged files are served from
`https://github.com/fzshwmdf4z-crypto/METARs/releases/download/<release-tag>/<file>`.

---

## 2. Summary table

| # | Data | Provider | Mechanism | When | Size per pull | On the phone |
|---|---|---|---|---|---|---|
| 1 | METARs (Route tab) | aviationweather.gov | Live JSON | Open, Go, pull-to-refresh | ~1–2 KB per station (approx.) | None |
| 2 | Weather sheet (radial menu → WX) | aviationweather.gov | Live: METAR, nearest METARs by area if the field has none, raw TAF | When opened | ~2–20 KB (approx.) | None |
| 3 | Flight-category badge in the radial menu | aviationweather.gov | Live METAR | When the menu opens on an airport | ~1 KB | None |
| 4 | Map weather: METAR/TAF/PIREP/NAVAID | aviationweather.gov | Live GeoJSON, visible area | When the map stops (1.2 s), per enabled layer | 20–400 KB per layer (approx.) | None |
| 5 | Map weather: SIGMET/AIRMET, G-AIRMET | aviationweather.gov | Live GeoJSON, national | Every 5 min while the map is open | 50–500 KB each (approx.) | None |
| 6 | Winds aloft | Open-Meteo GFS/HRRR | Live JSON | Route change, Winds button, departure time; reused 30 min | 30–150 KB per route (approx.) | Memory |
| 7 | Terrain for IFR minimums (outside downloaded terrain) | Open-Meteo elevation API | Live JSON, 100 points per call | When an IFR route changes | ~1–2 KB per 100 points; ~35 calls per 100 NM of off-airway route (approx.) | Memory |
| 8 | TFRs | tfr.faa.gov | Live list + shapes | Every 10 min while the map is open | List ~10 KB; shapes ~0.5–2 MB (approx.) | Shapes saved to Caches |
| 9 | Live traffic | adsb.fi | Live JSON, radius query | Every 5–60 s (default 10 s) when enabled | 5–150 KB per poll (approx.) | None |
| 10 | D-ATIS text | atis.info | Live JSON | When you open a D-ATIS or the WX sheet | ~1–3 KB | None |
| 11 | NOTAMs | FAA NOTAM API (your keys) | Live JSON | When an airport page opens | 5–200 KB (approx.) | None |
| 12 | Airport data (NASR) + D-ATIS list | Release `nasr-latest` (FAA NASR) | Cached per 28-day cycle | Index at launch / new cycle; a state file when you open an airport | Index **526 KB**, state **1–590 KB** (NY 182 KB), D-ATIS list **3 KB**; all files **6.7 MB measured** | Index + opened states |
| 13 | Navaids, fixes, ARTCC, class B/C/D/E airspace, special use airspace, center frequencies, approaches, airways + MEAs, OROCA, preferred routes | Release `aero-latest` (FAA NASR, CIFP, AIS, fly.faa.gov) | Cached per 28-day cycle | At launch when missing, expired or republished (300-byte check) | **6.0 MB measured** (see §4.4) | 6.0 MB; ~40–60 MB in memory |
| 14 | Chart index (d-TPP) | aeronav.faa.gov | Fetched once per 28-day cycle | First use / new cycle | ~10–15 MB XML (approx.) | ~1–2 MB JSON |
| 15 | Chart PDFs | aeronav.faa.gov | Live, or saved for offline airports | When a chart opens | 100–500 KB per chart (approx.) | Offline airports only |
| 16 | AOPA kneeboard | aopa.org (your sign-in) | Live, or saved for offline airports | When opened | 200 KB–1 MB (approx.) | Offline airports only |
| 17 | Chart tiles: VFR sectional, TAC, IFR low, IFR high | FAA AIS tile services | Saved per 56-day cycle: as you browse, fill-in around the view, area download | Pan/zoom; fill-in 2 s after the map stops (≤ 350 tiles); area download on demand | 15–60 KB per tile; fill-in ~5–12 MB per view (approx.) | Application Support, auto-save limit 2 GB |
| 18 | Topo tiles | USGS National Map | Live tiles | Pan/zoom | 15–60 KB per tile (approx.) | URL cache |
| 19 | Radar tiles | Iowa Environmental Mesonet | Live tiles | Pan/zoom with Radar on | 5–40 KB per tile (approx.) | URL cache |
| 20 | Obstacles (DOF) | Release `dof-latest` (FAA DOF) | Cached per 56-day cycle, manual | Download / Re-pull in About | **10.2 MB measured** | 10.2 MB; ~25 MB in memory while used |
| 21 | Terrain (SRTM) | Release `terrain-ne` (NASA SRTM GL1) | Cached, manual, never expires | Download Northeast in About | **84 MB measured** (98 tiles) | 84 MB + ~23 MB of levels built on the phone |
| 22 | Static GFA images | aviationweather.gov | Live image | When viewed | 100–300 KB (approx.) | Web cache |
| 23 | GDL 39 (GPS, traffic, FIS-B) | Garmin GDL 39, Bluetooth | Local stream | GPS 1 Hz, traffic ~3 s, FIS-B product every 8 s | No internet | Memory |
| 24 | App builds | Release `build-N` | Manual (Safari + SideStore) | When you update | **2.2 MB measured** (build-54) | n/a |

---

## 3. Live sources

### 3.1 aviationweather.gov Data API (NOAA Aviation Weather Center)

* **Base URL:** `https://aviationweather.gov/api/data/`
* **Rules (from AWC):** max 100 requests per minute; most endpoints return at most 400 entries;
  send a custom User-Agent (the app sends `METARs-iOS/…`).

| Endpoint | Used for |
|---|---|
| `metar?ids=K5B2,KBED&format=json` | Route tab METARs, WX sheet, radial-menu flight category |
| `metar?bbox=minLat,minLon,maxLat,maxLon&format=json` | WX sheet: three nearest reports when a field has no METAR (box ±0.8° lat) |
| `taf?ids=KALB&format=raw` | WX sheet TAF |
| `metar` / `taf` / `pirep` (`age=2`) / `navaid` `?format=geojson&bbox=…` | Map layers, visible area |
| `airsigmet?format=geojson`, `gairmet?format=geojson` | National map layers |

* **Map throttling:** waits until you stop panning (1.2 s), skips station layers when zoomed out
  past ~7° of latitude, waits 250 ms between layers, refreshes national products at most every 5 min.
* **Retired:** `windtemp` (FB winds-aloft tables) returns HTTP 400 since the NAM retirement
  (NWS SCN 26-47, Nov 3 2026). Replaced by §3.2.

### 3.2 Open-Meteo (winds aloft and terrain elevation)

* **Winds aloft:** `https://api.open-meteo.com/v1/gfs?latitude=…&longitude=…&hourly=wind_speed_<p>hPa,wind_direction_<p>hPa,geopotential_height_<p>hPa…&wind_speed_unit=kn&timezone=GMT&forecast_days=2`
  * Levels 1000–600 hPa (surface to ~14,000 ft). Heights convert levels to MSL altitudes, interpolated.
  * Points: departure, destination and each leg midpoint (up to 20, one call).
* **Elevation (IFR minimums):** `https://api.open-meteo.com/v1/elevation?latitude=…&longitude=…`
  (Copernicus GLO-90 DEM, metres).
  * Only for off-airway legs outside the downloaded Northeast terrain.
  * Grid: every 0.5 NM along the leg and every 0.5 NM across ±4 NM (17 points per step), 100 points per call.
* **Terms:** free for non-commercial use, no key, under 10,000 calls/day; CC BY 4.0 attribution.

### 3.3 TFRs – tfr.faa.gov

* **List:** `https://tfr.faa.gov/tfrapi/getTfrList`
* **Shapes:** `https://tfr.faa.gov/geoserver/TFR/ows?service=WFS&version=1.1.0&request=GetFeature&typeName=TFR:V_TFR_LOC&maxFeatures=2000&outputFormat=application/json&srsname=EPSG:4326`
* **Mechanism:** both fetched together; only shapes whose NOTAM is on the current list are drawn.
  The shapes file is saved (`Caches/tfr-shapes.geojson`), so constrained mode can refresh only
  the 10 KB list.
* **When:** on map open, then every 10 minutes while the map is shown.

### 3.4 Live traffic – adsb.fi Open Data API

* **URL:** `https://opendata.adsb.fi/api/v2/lat/<lat>/lon/<lon>/dist/<nm>`. Centre is the map
  centre; radius is the smaller of half the screen diagonal and the setting (default 40 NM, max 250).
* **When:** only while enabled and the map is open, every 5–60 s. Never more than 1 request/s.
* **Terms:** free, no key, personal/non-commercial use.

### 3.5 D-ATIS – atis.info

* **Which airports:** `nasr-latest/datis.json` (FAA NASR ATIS records marked D-ATIS; 95 airports).
* **Text:** `https://atis.info/api/<ICAO>`, fetched when you tap D-ATIS or open the WX sheet of a
  D-ATIS airport. Not cached.

### 3.6 NOTAMs – FAA NOTAM API

* **URL:** `https://external-api.faa.gov/notamapi/v1/notams?domesticLocation=<ID>&responseFormat=geoJson&pageSize=200&pageNum=N`
* **Auth:** `client_id` / `client_secret` from api.faa.gov, entered in About, kept in the Keychain.
* **When:** each time an airport page opens (up to 10 pages). Without keys: FAA NOTAM Search in
  the in-app browser.

### 3.7 FAA charts (d-TPP) – aeronav.faa.gov

* **Index:** `https://aeronav.faa.gov/d-tpp/<cycle>/xml_data/d-tpp_Metafile.xml`, once per 28-day
  cycle (falls back to the previous cycle if the new one isn't posted), turned into JSON on the phone.
* **PDFs:** `https://aeronav.faa.gov/d-tpp/<cycle>/<pdf>`. Georeferencing comes from the PDF itself.
* **AOPA kneeboard:** `https://www.aopa.org/Kneeboard/Kneeboard/GeneratePdf?airportId=<id>`,
  using your aopa.org cookies from the in-app browser.

### 3.8 Map tiles

| Layer | URL template | Native max zoom | Kept |
|---|---|---|---|
| VFR sectional | `https://tiles.arcgis.com/tiles/ssFJjBXIUyZDrSYZ/arcgis/rest/services/VFR_Sectional/MapServer/tile/{z}/{y}/{x}` | 12 | Files per chart cycle (§6) |
| VFR terminal (TAC) | `…/VFR_Terminal/MapServer/tile/{z}/{y}/{x}` | 12 | Files per chart cycle |
| IFR enroute low | `…/IFR_AreaLow/MapServer/tile/{z}/{y}/{x}` | 12 | Files per chart cycle |
| IFR enroute high | `…/IFR_High/MapServer/tile/{z}/{y}/{x}` | 9 | Files per chart cycle |
| Topo | `https://basemap.nationalmap.gov/arcgis/rest/services/USGSTopo/MapServer/tile/{z}/{y}/{x}` | 16 | URL cache (300 MB) |
| Radar (NEXRAD) | `https://mesonet.agron.iastate.edu/cache/tile.py/1.0.0/nexrad-n0q-900913/{z}/{x}/{y}.png` | 12 | URL cache |
| Satellite / Street | Apple MapKit | n/a | Managed by iOS |

Tiles past a layer's native zoom are made by enlarging the parent tile, with no extra download.

### 3.9 Garmin GDL 39 (Bluetooth, no internet)

iOS External Accessory session on `com.garmin.gdl39_a…d`, following the community-documented
protocol (github.com/daedalus/gdl39). NMEA GPS at 1 Hz, `/RAM/TRAFFIC_STATE` every ~3 s,
`/RAM/GROUND_STATION_LOG` every 10 s, one FIS-B text product every 8 s.

### 3.10 Embedded web pages

1800wxBrief, AWC GFA and prog charts, LiveATC (`liveatc.net/search/?icao=…`), FAA NOTAM Search,
tfr.faa.gov detail pages, api.faa.gov. Data use depends on those sites.

---

## 4. Server-side data jobs (GitHub Actions in this repo)

These run on GitHub's servers. Each downloads the official files, converts them and uploads the
result to a release (`gh release upload --clobber`). Data files are raw-DEFLATE JSON, decoded on
the phone with `NSData.decompressed(using: .zlib)`.

### 4.1 `nasr.yml` – FAA NASR airport data → `nasr-latest`

* **Schedule:** daily 11:17 UTC; republishes when a new 28-day cycle appears (or the script changes).
* **Source:** `https://nfdc.faa.gov/webContent/28DaySub/extra/<DD_Mon_YYYY>_{APT,FRQ,ATC,AWOS}_CSV.zip`
* **Script:** `tools/nasr_build.py`. One record per airport (19,451): runways and ends, remarks,
  contacts, frequencies, tower/ATIS, AWOS.
* **Outputs (measured):**
  * `index.zlib` (526 KB): search index, tower type and up to 4 runway true headings per airport
    (index version 3; a version bump makes phones re-download the index within the same cycle).
  * 60 `state-XX.zlib` files (1–590 KB).
  * `datis.json` (3 KB) and `meta.json`.
  * **Total 6.7 MB.** The phone downloads the index plus the states you open, or all states when
    preparing for constrained mode.

### 4.2 `dof.yml` – FAA Digital Obstacle File → `dof-latest`

* **Schedule:** weekly (Wednesdays 12:41 UTC); the FAA publishes every 56 days.
* **Source:** `https://aeronav.faa.gov/Obst_Data/DOF_<YYMMDD>.zip` (~32 MB).
* **Output (measured):** `dof.bin.z` **10.2 MB** (1,283,147 obstacles, 14-byte records) plus
  `dof-meta.json` (next release date = expiry in the app).

### 4.3 `terrain.yml` – SRTM terrain → `terrain-ne`

* **Trigger:** manual / script change (terrain doesn't change).
* **Source:** NASA SRTM GL1 v003 (void-filled, 1″) from OpenTopography's public mirror
  `https://opentopography.s3.sdsc.edu/raster/SRTM_GL1/SRTM_GL1_srtm/N42W074.tif`.
* **Region:** N40–N47, W080–W067 (98 land tiles).
* **Processing:** each tile becomes 1200×1200 cells of 3″, keeping the **maximum** of each 3×3 block,
  row-delta coded and compressed.
* **Output (measured):** 98 `.ter` files + index, **84 MB**.
* **On the phone:** a max-elevation pyramid is built per tile; the coarse levels are saved (~23 MB).

### 4.4 `aero.yml` – map, airspace and procedure data → `aero-latest`

* **Schedule:** daily 11:37 UTC; republishes when a new 28-day cycle appears (or a script changes).
  The phone compares `aero-meta.json` (300 bytes) at launch and re-downloads when it changed.
* **Scripts:** `tools/aero_build.py`, `tools/cifp_build.py`.

| File | Measured | Contents | Official source |
|---|---|---|---|
| `classe5.zlib` | 2,235 KB | 3,338 Class E 700/1,200 ft AGL transition areas, simplified to ~20 m | NASR **Class B,C,D,E Airspace Shape Files** `https://nfdc.faa.gov/webContent/28DaySub/<YYYY-MM-DD>/class_airspace_shape_files.zip` |
| `airspace.zlib` | 1,351 KB | 2,139 Class B, C, D and E2/E3/E4 areas with floors/ceilings, simplified to ~5 m (6.9 M → 214 k points) | Same shapefile (fallback: FAA AIS `Class_Airspace` service) |
| `approaches.zlib` | 897 KB | Approaches at 3,017 airports: transitions, IAF/IF/FAF/MAP roles, altitudes, coordinates | FAA **CIFP** (ARINC 424 v18) `https://aeronav.faa.gov/Upload_313-d/cifp/CIFP_<YYMMDD>.zip` |
| `fixes.zlib` | 833 KB | 67,293 charted fixes with chart flags (low, high, terminal, VFR, compulsory) | NASR `FIX` CSV |
| `sua.zlib` | 290 KB | 1,545 prohibited, restricted, warning, alert areas and MOAs: floors, ceilings, times, controlling agency | FAA AIS `Special_Use_Airspace` service (~10 m generalization) |
| `airways.zlib` | 229 KB | 1,503 airways: fix sequence and the MEA of each segment | CIFP |
| `prefroutes.zlib` | 185 KB | 13,177 FAA preferred routes (TEC, low, high) with altitude, aircraft and area notes | `https://www.fly.faa.gov/rmt/data_file/prefroutes_db.csv` |
| `navaids.zlib` | 43 KB | 1,513 navaids (frequency, channel, elevation, variation, status) | NASR `NAV` CSV |
| `centers.zlib` | 14 KB | 1,031 ARTCC remote radio site frequencies (low/high), center names | NASR `FRQ` CSV (RCAG rows) |
| `artcc.zlib` | 8 KB | 54 ARTCC boundaries (low, high, oceanic) | NASR `ARB` CSV |
| `oroca.zlib` | 6 KB | FAA OROCA for 1,804 1° cells | CIFP Grid MORA records |
| `aero-meta.json` | <1 KB | Cycle, build time, counts, airspace source | – |
| **Total** | **6.0 MB** | | |

* **Checks run on every build:** CIFP procedure fix coordinates vs NASR fixes (median 0.000 NM,
  max 0.001 NM); spot checks of Boston Class B shelves, KBED approaches and the ALB VORTAC.
* **Filtering:** navaids drop VOTs, fan markers, marine NDBs and decommissioned stations; fixes keep
  only charted ones; Class E keeps E2–E5 (E6/E7 en-route/offshore areas are dropped).

### 4.5 `build.yml` – app → `build-N`

On every app change: protocol self-tests, Xcode 26 build of an unsigned `.ipa` (2.2 MB), ad-hoc
signing to embed the entitlements, release. A failed build opens an issue with the compiler errors.

---

## 5. What is stored on the phone

| Item | Location | Typical size | Expires / refresh |
|---|---|---|---|
| NASR index + opened states | Caches (`nasr-*`) | 2–7 MB | New 28-day cycle or index version (checked at launch) |
| Aero data (§4.4) | Application Support/Aero | 6.0 MB | 28-day cycle; auto re-pull; About shows expiry |
| d-TPP chart index | Caches | 1–2 MB | New 28-day cycle |
| D-ATIS list | Application Support | 3 KB | Weekly / new NASR cycle |
| TFR shapes | Caches (`tfr-shapes.geojson`) | 0.5–2 MB | Replaced on each full refresh |
| Offline airports (charts, kneeboard, airport data) | Application Support/Offline | 2–20 MB per airport | End of 28-day cycle (EXPIRED shown) |
| Chart tiles (VFR/TAC/IFR) | Application Support/ChartTiles/`<layer>`/c`<cycle>` | Grows as you browse; auto-save stops at 2 GB; Northeast area downloads ~6–220 MB per chart | 56-day chart cycle; one expired cycle kept as offline fallback |
| Topo / radar tiles | URL cache | up to 300 MB | Managed by iOS |
| Obstacles (DOF) | Application Support/Obstacles | 10.2 MB | Next FAA release |
| Terrain + pyramid | Application Support/Terrain | ~84 MB + ~23 MB | Never |
| User waypoints, favorites, aircraft, settings | UserDefaults | under 100 KB | n/a |
| Pilot profile, NOTAM API keys | Keychain (this device only) | under 10 KB | n/a |

iOS may clear **Caches** when storage is low; those files download again automatically.
Application Support data is removed only from About or by deleting the app.

---

## 6. Feature notes that affect data use

### Chart tiles (About → Chart downloads)

* **How tiles are saved:** as PNG files in `ChartTiles/<layer>/c<yyyyMMdd>/<z>/<x>_<y>.png`
  (56-day cycle; anchor 2026-11-26), excluded from iCloud backup. Three ways:
  1. **Save as you browse** (default on).
  2. **Fill in around the view** (default on; optional Wi-Fi only): after the map stops for 2 s,
     the app saves the visible area +15%. It covers 3 zoom levels coarser to 2 finer, up to the
     chart's detail setting +1, at most 350 tiles, at background priority.
  3. **Area download**: Northeast or a radius around route/favorite airports. It skips saved
     tiles and ignores the 2 GB auto-save limit.
* **Reading order:** this cycle's file → network (and save) → last cycle's file (orange
  "expired" note) → nearest saved coarser tile, enlarged.
* **Northeast area estimates:**

| Chart | Default zoom | Tiles | Size (approx.) |
|---|---|---|---|
| VFR sectional | 11 | 6,246 | ~220 MB |
| IFR low | 10 | 1,610 | ~35 MB |
| IFR high | 9 (full) | 432 | ~6 MB |

### Map data (Map → Map data)

* All map symbols, outlines and labels are drawn from the saved aero data. Nothing is downloaded
  while you pan:
  * airports, navaids, fixes and user waypoints
  * Class B/C/D/E and special use airspace outlines with ceiling/floor labels
  * ARTCC lines
* The radial menu's weather badge makes one METAR request (~1 KB).
* The airspace sheet uses only saved data:
  * airspace at the point
  * nearest center frequencies
  * the airport's approach, tower and CTAF frequencies, from NASR

### IFR planning (Route tab → IFR)

* **Altitudes:** odd thousands for 000–179° magnetic, even thousands for 180–359°.
* **14 CFR 91.177 minimum per leg:**
  * **On an airway:** the highest CIFP MEA along the part flown.
  * **Off airways:** the highest terrain or obstacle within 4 NM, plus 2,000 ft in designated
    mountainous areas (14 CFR 95.13 / 95.15, coded from the regulation) or 1,000 ft elsewhere.
  * **Terrain:** the downloaded SRTM tiles (no data use), otherwise Open-Meteo elevation (§3.2).
  * **Obstacles:** the FAA DOF, if downloaded.
  * **Cross-check:** the FAA OROCA along the route.
* **Approaches and preferred routes:** come from the saved aero data. No network use.

---

## 7. Rough data budget

| Scenario | Data used |
|---|---|
| First launch (NASR index, D-ATIS list, aero data, chart index) | ~17–22 MB |
| New 28-day cycle (NASR index, aero data, chart index; states as opened) | ~17–22 MB |
| Opening an airport page (state file, METAR, NOTAMs, D-ATIS) | 0.05–0.8 MB (state file once per cycle) |
| Opening an approach chart | 0.1–0.5 MB |
| WX sheet for a field without METAR | ~5–20 KB |
| IFR minimum check, 100 NM off-airway route outside downloaded terrain | ~35–70 KB |
| One-time downloads in About: obstacles + Northeast terrain | ~95 MB (use Wi-Fi) |
| Map, one hour, VFR chart + METAR + TFR, moderate panning | ~10–40 MB, plus ~5–12 MB per settled view for fill-in (none for tiles already saved) |
| Area download, Northeast, VFR z11 + IFR low z10 + IFR high z9 | ~260 MB (use Wi-Fi) |
| Prepare for constrained mode (all NASR states, aero, indexes, TFRs, offline airports, charts) | ~20 MB + selected chart areas |
| Live traffic, 10 s polling, 40 NM, one hour | ~4–30 MB |
| Winds for a route | ~0.05–0.15 MB |
| GDL 39 in flight | No internet |

**Offline (no connection), these keep working:**
- Airport data you've opened, and airports downloaded for offline (charts, kneeboard)
- All map data: airspace, special use airspace, navaids and fixes
- Approaches, airways and preferred routes
- IFR minimums, wherever terrain is downloaded
- Obstacles and terrain
- Chart tiles saved this cycle (last cycle's tiles too, flagged expired)
- TFR shapes as last saved
- GDL 39 GPS and traffic

METARs, TAFs, map weather, TFR updates, winds, D-ATIS, NOTAMs and adsb.fi need a connection.

---

## 8. Constrained network mode (About → Constrained network)

Turns on automatically when iOS reports an ultra-constrained (carrier satellite) path
(`NWPath.isUltraConstrained`, iOS 26), optionally with Low Data Mode, or manually. Plan for
~100 Kbps.

| Policy | Sources |
|---|---|
| **Live** (small) | METARs, WX sheet, map METAR/TAF (view ≤ 2°), PIREPs, SIGMET/AIRMET (every 15 min), D-ATIS text, NOTAMs, TFR list (~10 KB), winds aloft, Open-Meteo terrain samples for IFR minimums |
| **Local** | GDL 39 |
| **Saved data only** | TFR shapes, NASR airport data, aero data (map data, approaches, airways, preferred routes), d-TPP index, chart PDFs and kneeboards (offline airports), saved chart tiles, obstacles, terrain |
| **Off** | G-AIRMETs, NAVAID layer, adsb.fi, radar tiles, embedded web pages |
| **Not controlled** | Apple satellite/street base map (iOS manages it) |

**Prepare on Wi-Fi** saves every NASR state file, the aero data, the d-TPP index, the D-ATIS list,
TFR shapes, offline packages for route and favorite airports, the selected chart areas, obstacles
and (optionally) terrain.

**Entitlement:** `com.apple.developer.networking.carrier-constrained.app-optimized = true` is
embedded by ad-hoc signing in CI. A free Apple ID profile from SideStore usually drops it at
install; the mode works either way.

---

## 9. Keys and accounts

| Service | Needs | Where stored |
|---|---|---|
| FAA NOTAM API | client_id + client_secret (api.faa.gov) | iPhone Keychain |
| AOPA kneeboard | aopa.org sign-in (if required) | In-app browser cookies |
| 1800wxBrief | Leidos account (optional) | In-app browser cookies |
| GitHub data jobs | Built-in `GITHUB_TOKEN` | GitHub Actions |
| Everything else | None (free/public) | n/a |
