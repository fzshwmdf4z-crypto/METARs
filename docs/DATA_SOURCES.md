# METARs app – external data sources and data requirements

This document lists every external service the app talks to: what is pulled, the URL and
mechanism, how often, roughly how many bytes, and what is cached on the phone. It also covers
the GitHub Actions jobs that repackage large government datasets so the phone never has to
download them raw.

Sizes marked **measured** come from the published files in this repository's releases
(November 2026). Others are typical figures and are marked **approx.**

---

## 1. How data reaches the app

There are three patterns:

| Pattern | What happens | Examples |
|---|---|---|
| **Live** | The app calls the provider's API directly from the phone whenever the data is shown, sometimes on a timer. Nothing (or very little) is kept. | METARs, map weather, TFRs, winds aloft, adsb.fi traffic, D-ATIS text, NOTAMs |
| **Repackaged and cached** | A GitHub Actions job in this repo downloads the official file, converts it into small compressed files, and publishes them as a GitHub **release**. The app downloads those files once per data cycle and keeps them. | FAA NASR airport data, D-ATIS airport list, FAA obstacles (DOF), SRTM terrain |
| **Embedded web page** | The app shows the provider's own web page in an in-app browser. Data use depends on the page. | 1800wxBrief map/flight plan, AWC GFA and prog charts, LiveATC, tfr.faa.gov detail pages |

Plus one **local** source: the Garmin GDL 39 over Bluetooth (no internet).

All repackaged files are served from:
`https://github.com/fzshwmdf4z-crypto/METARs/releases/download/<release-tag>/<file>`

---

## 2. Summary table

| # | Data | Provider | Mechanism | Frequency | Size per pull | On-phone storage |
|---|---|---|---|---|---|---|
| 1 | METARs (Route tab) | aviationweather.gov Data API | Live JSON | On open, Go, pull-to-refresh | ~1–2 KB per station (approx.) | None |
| 2 | Map weather: METAR/TAF/PIREP/NAVAID | aviationweather.gov Data API | Live GeoJSON, visible map area | When the map stops moving (1.2 s debounce), per enabled layer | 20–400 KB per layer (approx.) | None |
| 3 | Map weather: SIGMET/AIRMET, G-AIRMET | aviationweather.gov Data API | Live GeoJSON, national | Every 5 min while map is open | 50–500 KB each (approx.) | None |
| 4 | Winds aloft | Open-Meteo GFS/HRRR API | Live JSON | On route change, button, departure-time change; cached 30 min | 30–150 KB per route (approx.) | Memory only |
| 5 | TFRs | tfr.faa.gov | Live JSON list + GeoJSON shapes | Every 10 min while map is open | ~10 KB + ~0.5–2 MB (approx.) | Memory only |
| 6 | Live traffic | adsb.fi Open Data API | Live JSON, radius query | Every 5–60 s (default 10 s) while map open and enabled | 5–150 KB per poll (approx.) | None |
| 7 | D-ATIS text | atis.info | Live JSON | When you open a D-ATIS | ~1–3 KB | None |
| 8 | D-ATIS airport list | GitHub release `nasr-latest/datis.json` (from FAA NASR) | Cached | Weekly, or when a new NASR cycle appears | **3 KB measured** | ~3 KB |
| 9 | NOTAMs | FAA NOTAM API (api.faa.gov), your keys | Live JSON | When an airport page opens | 5–200 KB (approx.) | None |
| 10 | Airport data (NASR) | GitHub release `nasr-latest` (from FAA NFDC) | Cached per 28-day cycle | Index on first use / new cycle; state files when you open an airport | Index **508 KB**; state file **1 KB–590 KB** (NY **182 KB**) **measured** | Index ~2 MB unpacked + opened states |
| 11 | Chart index (d-TPP) | aeronav.faa.gov | Cached per 28-day cycle | First use / new cycle | ~10–15 MB XML (approx.) | ~1–2 MB JSON |
| 12 | Chart PDFs | aeronav.faa.gov | Live, or saved via "Download for offline" | When a chart is opened | 100–500 KB per chart (approx.) | Only offline airports |
| 13 | AOPA kneeboard | aopa.org (your login) | Live, or saved offline | When opened | 200 KB–1 MB (approx.) | Only offline airports |
| 14 | Map chart tiles (VFR/TAC/IFR low/IFR high) | FAA AIS ArcGIS tile services | Saved to disk per 56-day cycle: as you browse, fill-in around the view, or area download | As you pan/zoom; fill-in 2 s after the map stops (≤ 350 tiles); area download on demand | 15–60 KB per tile; ~0.5–1.5 MB per screenful; fill-in up to ~5–12 MB per view (approx.) | Application Support/ChartTiles, auto-save limit 2 GB (setting) |
| 15 | Topo tiles | USGS National Map | Live tiles | As you pan/zoom | Similar to #14 | Same cache |
| 16 | Radar tiles | Iowa Environmental Mesonet | Live tiles | As you pan/zoom while Radar is on | 5–40 KB per tile (approx.) | Same cache |
| 17 | Obstacles (DOF) | GitHub release `dof-latest` (from FAA DOF) | Cached per 56-day cycle, manual | Download / Re-pull in About | **10.4 MB measured** | 10.4 MB file; ~25 MB in memory while shown |
| 18 | Terrain (SRTM) | GitHub release `terrain-ne` (from NASA SRTM GL1) | Cached, manual, doesn't expire | Download Northeast in About | **84 MB measured** (98 tiles, ~0.8–1.2 MB each) | 84 MB + ~23 MB of zoom levels built on the phone |
| 19 | Static GFA images | aviationweather.gov | Live image | When viewed | 100–300 KB (approx.) | Web cache |
| 20 | GDL 39 (GPS, traffic, FIS-B) | Garmin GDL 39 over Bluetooth | Local stream | GPS 1 Hz; traffic every ~3 s; ground stations 10 s; one FIS-B product every 8 s | Bluetooth only, no internet | Memory only |
| 22 | Navaids, fixes, ARTCC boundaries, class B/C/D/E airspace | GitHub release `aero-latest` (from FAA NASR + FAA AIS) | Cached per 28-day cycle | At launch when missing, expired or republished (300-byte meta check); Re-pull in About | **~6.3 MB measured** (class E5 2.29 MB, class B/C/D/E2-4 1.38 MB, approaches 0.92 MB, fixes 853 KB, SUA 297 KB, airways 234 KB, preferred routes 189 KB, navaids 44 KB, centers 15 KB, ARTCC 9 KB, OROCA 6 KB) | ~6.3 MB files; ~40–60 MB in memory |
| 21 | App builds | GitHub release `build-N` | Manual (download in Safari, install with SideStore) | When you update | **~1.3 MB measured** | n/a |

---

## 3. Source details

### 3.1 aviationweather.gov Data API (NOAA Aviation Weather Center)

* **Base URL:** `https://aviationweather.gov/api/data/`
* **Rules (from AWC):** max 100 requests per minute; most endpoints return at most 400 entries;
  set a custom User-Agent. The app sends `METARs-iOS/…`.
* **Endpoints used**

| Endpoint | Used for | Parameters |
|---|---|---|
| `metar?ids=K5B2,KBED&format=json` | Route tab METAR list | Station list |
| `metar?format=geojson&bbox=minLat,minLon,maxLat,maxLon` | Map METAR layer | Visible map area |
| `taf?format=geojson&bbox=…` | Map TAF layer | Visible map area |
| `pirep?format=geojson&age=2&bbox=…` | Map PIREP layer (last 2 h) | Visible map area |
| `navaid?format=geojson&bbox=…` | Map NAVAID layer | Visible map area |
| `airsigmet?format=geojson` | SIGMET/AIRMET layer | National |
| `gairmet?format=geojson` | G-AIRMET layer (current forecast hour only) | National |

* **Throttling in the app:** the map waits until you stop panning (1.2 s), skips station layers
  when zoomed out past ~7° of latitude ("Zoom in to load"), waits 250 ms between layer
  requests, and refreshes the national products at most every 5 minutes.
* **Retired:** `windtemp` (FB winds-aloft tables) now returns HTTP 400 ("discontinued with the
  retirement of the NAM model", NWS SCN 26-47, effective Nov 3 2026). Replaced by §3.2.

### 3.2 Winds aloft – Open-Meteo (GFS + HRRR)

* **URL:** `https://api.open-meteo.com/v1/gfs?latitude=…&longitude=…&hourly=wind_speed_<p>hPa,wind_direction_<p>hPa,geopotential_height_<p>hPa…&wind_speed_unit=kn&timezone=GMT&forecast_days=2`
* **Levels:** 1000, 975, 950, 925, 900, 850, 800, 750, 700, 650, 600 hPa (surface to about
  14,000 ft). Geopotential height turns each pressure level into an MSL altitude, and the app
  interpolates to 3,500 / 5,500 / … ft.
* **Points:** departure, destination and each leg midpoint (up to 20 per request, all in one call).
* **When:** automatically when the route changes, plus the Winds and Pull winds aloft buttons and
  the departure-time picker (now / +3 / +6 / +12 h). Results reused for 30 minutes.
* **Terms:** free for non-commercial use, no key, under 10,000 calls/day; CC BY 4.0 attribution.

### 3.3 TFRs – tfr.faa.gov

* **List:** `https://tfr.faa.gov/tfrapi/getTfrList` (JSON: notam_id, type, facility, state,
  description, mod_date).
* **Shapes:** `https://tfr.faa.gov/geoserver/TFR/ows?service=WFS&version=1.1.0&request=GetFeature&typeName=TFR:V_TFR_LOC&maxFeatures=2000&outputFormat=application/json&srsname=EPSG:4326`
  (GeoJSON polygons keyed by NOTAM_KEY).
* **Mechanism:** both fetched together; only shapes whose NOTAM is on the current list are drawn
  (the shape service also returns expired TFRs).
* **When:** on map open, then every 10 minutes while the map is shown, plus a manual refresh.
* **Detail page:** `https://tfr.faa.gov/tfr3/?page=detail_6_9929` in the in-app browser.

### 3.4 Live traffic – adsb.fi Open Data API

* **URL:** `https://opendata.adsb.fi/api/v2/lat/<lat>/lon/<lon>/dist/<nm>`
* **Centre/radius:** map centre; radius = the smaller of half the screen diagonal and the
  configured maximum (default 40 nm, up to 250 nm).
* **When:** only while enabled (About → Live traffic, or ☰ Show) and the map is open, every
  5–60 s (default 10 s). The app never sends more than one request per second (the free limit).
* **Terms:** free, no key, personal/non-commercial use.
* **Size:** a few KB in rural areas; 100+ KB near large airports at large radii (approx.).

### 3.5 D-ATIS

* **Which airports:** `nasr-latest/datis.json` (see §4.1): FAA NASR ATIS records marked "D-ATIS",
  95 airports in cycle 2026-11-26. Refreshed weekly or when the NASR cycle changes.
* **Text:** `https://atis.info/api/<ICAO>` (array of {airport, type, code, datis, time, updatedAt}),
  fetched when you tap D-ATIS. Not cached.

### 3.6 NOTAMs – FAA NOTAM API

* **URL:** `https://external-api.faa.gov/notamapi/v1/notams?domesticLocation=<ID>&responseFormat=geoJson&pageSize=200&pageNum=N`
* **Auth:** `client_id` / `client_secret` headers from api.faa.gov, entered in About and
  stored only in the iPhone Keychain.
* **When:** each time an airport page opens; up to 10 pages.
* Without keys the app offers FAA NOTAM Search (`notams.aim.faa.gov`) in the in-app browser.

### 3.7 FAA charts (d-TPP) – aeronav.faa.gov

* **Index:** `https://aeronav.faa.gov/d-tpp/<cycle>/xml_data/d-tpp_Metafile.xml` (e.g. cycle 2612).
  Downloaded once per 28-day cycle (falls back to the previous cycle if the new one isn't posted),
  turned into JSON on the phone, cached in Caches.
* **PDFs:** `https://aeronav.faa.gov/d-tpp/<cycle>/<pdf_name>` when a chart is opened.
* **Georeferencing:** read from the PDF itself (ISO 32000 geospatial viewports); no extra download.
* **Cycle:** worked out on the phone from the 28-day AIRAC schedule (cycle 2612 effective
  2026-11-26 0901Z).

### 3.8 Airport diagrams via AOPA

* **URL:** `https://www.aopa.org/Kneeboard/Kneeboard/GeneratePdf?airportId=<id>`.
* Uses your aopa.org sign-in cookies from the in-app browser if AOPA requires login.

### 3.9 Map tiles

| Layer | URL template | Native max zoom |
|---|---|---|
| VFR sectional | `https://tiles.arcgis.com/tiles/ssFJjBXIUyZDrSYZ/arcgis/rest/services/VFR_Sectional/MapServer/tile/{z}/{y}/{x}` | 12 |
| VFR terminal (TAC) | `…/VFR_Terminal/MapServer/tile/{z}/{y}/{x}` | 12 |
| IFR enroute low | `…/IFR_AreaLow/MapServer/tile/{z}/{y}/{x}` | 12 (LOD 7–12) |
| IFR enroute high | `…/IFR_High/MapServer/tile/{z}/{y}/{x}` | 9 |
| Topo | `https://basemap.nationalmap.gov/arcgis/rest/services/USGSTopo/MapServer/tile/{z}/{y}/{x}` | 16 |
| Radar (NEXRAD) | `https://mesonet.agron.iastate.edu/cache/tile.py/1.0.0/nexrad-n0q-900913/{z}/{x}/{y}.png` | 12 |
| Satellite / Street | Apple MapKit (Apple's servers) | n/a |

* Tiles past the native zoom are produced by enlarging the parent tile, so there are no extra
  downloads there.
* **VFR sectional, TAC, IFR low and IFR high** tiles are saved as files (see "Chart tiles on the
  phone" below) and read before the network. Topo and radar use a URL cache (30 MB memory,
  300 MB disk), which iOS may clear.

### 3.10 Garmin GDL 39 (local, Bluetooth)

* iOS External Accessory session on protocol `com.garmin.gdl39_a…d`, following the
  community-documented protocol (github.com/daedalus/gdl39). No internet.
* After the handshake: NMEA GPS at 1 Hz, `/RAM/TRAFFIC_STATE` every ~3 s,
  `/RAM/GROUND_STATION_LOG` every 10 s, and one FIS-B text product every 8 s in rotation.

### 3.11 Embedded web pages (no app-managed data)

1800wxBrief (`/Website/interactiveMap`, `/Website/flightplan`), AWC GFA (`/gfa/#…`) and prog
charts, LiveATC (`liveatc.net/search/?icao=…`), FAA NOTAM Search, tfr.faa.gov detail pages,
api.faa.gov. Data use depends on those sites.

---

## 4. Server-side data jobs (GitHub Actions in this repo)

These run on GitHub's servers, not on the phone. Each downloads the official file, converts it,
and uploads the result to a release with `gh release upload --clobber`.

### 4.1 `nasr.yml` – FAA NASR airport data → release `nasr-latest`

* **Schedule:** daily at 11:17 UTC; republishes only when a new 28-day cycle appears.
* **Source:** `https://nfdc.faa.gov/webContent/28DaySub/extra/<DD_Mon_YYYY>_{APT,FRQ,ATC,AWOS}_CSV.zip`
  (several MB each).
* **Script:** `tools/nasr_build.py`. Joins airports, runways/ends, remarks, contacts,
  frequencies, tower/ATIS and AWOS into one record per airport (19,451 airports).
* **Outputs (measured, cycle 2026-11-26):**
  * `index.zlib`: 508 KB (search index for every airport)
  * `state-XX.zlib`: 60 files, 1 KB–590 KB (NY 182 KB, MA 61 KB, ME 71 KB, NH 47 KB, CT 34 KB, VT 25 KB)
  * `datis.json`: 3 KB; `meta.json`: under 1 KB
  * **Total ≈ 7.0 MB.** The phone only downloads the index plus the states you open.

### 4.2 `dof.yml` – FAA Digital Obstacle File → release `dof-latest`

* **Schedule:** weekly (Wednesdays 12:41 UTC). The FAA publishes every 56 days on Tuesdays.
* **Source:** `https://aeronav.faa.gov/Obst_Data/DOF_<YYMMDD>.zip` (about 32 MB; one `.Dat` per state).
* **Script:** `tools/dof_build.py`. Parses the fixed-column records into 14-byte binary records.
* **Outputs (measured, DOF_261122):** `dof.bin.z` **10.4 MB** (1,283,147 obstacles),
  `dof-meta.json` (currency 2026-11-22, next release 2027-01-19, which the app uses as its expiry).

### 4.3 `terrain.yml` – SRTM terrain → release `terrain-ne`

* **Trigger:** manual / on script change (terrain doesn't change).
* **Source:** NASA SRTM GL1 v003 (void-filled, 1″) GeoTIFFs, mirrored publicly by OpenTopography:
  `https://opentopography.s3.sdsc.edu/raster/SRTM_GL1/SRTM_GL1_srtm/N42W074.tif` (~25 MB each).
  The USGS "SRTM Void Filled" collection (DOI 10.5066/F7F76B1X) needs an EarthExplorer
  login, so it can't be used by an unattended job.
* **Region:** N40–N47, W080–W067 (NY, New England, northern PA/NJ); 98 land tiles.
* **Processing:** each 3601×3601 1″ tile → 1200×1200 cells of 3″ (~90 m), keeping the
  **maximum** of each 3×3 block; row-delta coded and compressed.
* **Outputs (measured):** 98 × `.ter` (0.8–1.2 MB each) + `terrain-index.json`; **total 84 MB**.
* **On the phone:** the first time a tile is drawn, a max-elevation pyramid (6″, 12″, 24″, 48″)
  is built; the 12″–48″ levels are saved as `.pyr` (~23 MB for all 98 tiles).

### 4.4 `aero.yml` – navaids, fixes, ARTCC, class airspace → release `aero-latest`

* **Schedule:** daily at 11:37 UTC; republishes only when a new 28-day NASR cycle appears.
* **Sources (official FAA):**
  * NASR CSV groups `NAV` (NAV_BASE), `FIX` (FIX_BASE, FIX_CHRT) and `ARB` (ARB_BASE, ARB_SEG) from
    `https://nfdc.faa.gov/webContent/28DaySub/extra/<DD_Mon_YYYY>_<GROUP>_CSV.zip`.
  * Class airspace polygons from the NASR subscription's **Class B,C,D,E Airspace Shape Files**
    `https://nfdc.faa.gov/webContent/28DaySub/<YYYY-MM-DD>/class_airspace_shape_files.zip`
    (ESRI shapefile, NAD83 geographic, ~400 MB unpacked, 5,621 areas, 6.9 M points). Read with
    `pyshp`. Arcs are densified, so rings are simplified with Douglas-Peucker to 0.00005° (~5 m):
    6.9 M → 214 k points, 1.38 MB compressed.
  * Fallback if that download fails: the FAA AIS open-data `Class_Airspace` feature service
    (GeoJSON, ~30 m generalization).
  * Class E5 (700/1,200 ft AGL transition areas) go to a separate `classe5.zlib`, simplified to ~20 m.
  * Special use airspace (prohibited, restricted, warning, alert, MOA; 1,545 areas) comes from the
    FAA AIS `Special_Use_Airspace` feature service (GeoJSON, ~10 m generalization) → `sua.zlib`.
    The NASR AIXM 5.0 SAA file has the same areas as the official source, but it needs a GML parser.
* **Filtering:**
  * Navaids: drops VOTs, fan markers, marine NDBs and shut-down or decommissioned stations (1,513 kept).
  * Fixes: keeps only fixes that appear on a chart (67,293), with flags for enroute low, high, terminal, VFR and compulsory.
  * Class E: keeps surface areas and extensions (E2/E3/E4) only; E5 covers most of the country.
  * ARTCC: LOW and HIGH boundaries.
* **Output:** `navaids.zlib`, `fixes.zlib`, `artcc.zlib`, `airspace.zlib`, `classe5.zlib`, `sua.zlib`, `aero-meta.json` (raw DEFLATE JSON).
* **Airport index (nasr.yml, indexVersion 3):** an 11th field lists true headings of up to 4 runways, longest first, for the map symbols.

### 4.4b CIFP and preferred routes (in `aero.yml`, `tools/cifp_build.py`)

* **CIFP (FAA Coded Instrument Flight Procedures, ARINC 424 v18):**
  `https://aeronav.faa.gov/Upload_313-d/cifp/CIFP_<YYMMDD>.zip`, 28-day cycle, ~400,000 records.
  * `approaches.zlib` (~0.9 MB): every US approach with its transitions. Each fix has coordinates
    and a role: IAF, IF, FAF or MAP. Legs stop at the missed approach point.
  * `airways.zlib` (~0.23 MB): each airway's fix sequence with the MEA for the segment that follows
    each fix.
  * `oroca.zlib` (6 KB): the FAA Off-Route Obstruction Clearance Altitude for each 1° cell.
  * **Check:** procedure fix coordinates are compared with NASR FIX_BASE on every run. Median
    difference 0.000 NM, maximum 0.001 NM.
* **Preferred routes:** `https://www.fly.faa.gov/rmt/data_file/prefroutes_db.csv` → `prefroutes.zlib`
  (~0.19 MB, 13,177 routes). Routes match by origin/destination or by the Area column
  ("FROM ALB. SCH. GFL. 5B2 TO …").

### 4.5 `build.yml` – app build → release `build-N`

* On every change to the app code: runs the protocol self-tests, builds an unsigned `.ipa`
  (~1.3 MB) and publishes it. If the build fails, it opens an issue with the compiler errors.

---

## 5. What is stored on the phone

| Item | Location | Typical size | Expires / refresh |
|---|---|---|---|
| NASR index + opened states | Caches (`nasr-*`) | 2–5 MB | New 28-day cycle (checked each launch) |
| d-TPP chart index | Caches (`tpp-<cycle>.json`) | 1–2 MB | New 28-day cycle |
| D-ATIS list | Application Support | 3 KB | Weekly / new NASR cycle |
| Offline airports (charts, kneeboard, airport data) | Application Support/Offline | 2–20 MB per airport | End of the 28-day cycle (shown as EXPIRED) |
| Obstacles (DOF) | Application Support/Obstacles | 10.4 MB | Next FAA release (shown as EXPIRED) |
| Terrain + pyramid | Application Support/Terrain | ~84 MB + ~23 MB | Never |
| VFR/TAC/IFR chart tiles | Application Support/ChartTiles/<layer>/c<cycle> | Grows as you browse; auto-save stops at 2 GB (setting); area downloads ~6–220 MB per chart for the Northeast | 56-day chart cycle (expiry shown in About); one expired cycle kept as offline fallback, older deleted |
| Topo / radar tile cache | URL cache | up to 300 MB | Managed by iOS |
| Navaids, fixes, airspace, SUA, ARTCC | Application Support/Aero | ~4.9 MB | 28-day cycle (shown in About; auto re-pull) |
| User waypoints | UserDefaults | under 10 KB | n/a |
| Settings, favorites, aircraft | UserDefaults | under 100 KB | n/a |
| Pilot profile, NOTAM API keys | Keychain (this device only) | under 10 KB | n/a |

iOS may clear **Caches** when storage is low. Anything there is downloaded again automatically.
Application Support data is only removed from About or by deleting the app.

---

## 6. Rough data budget

| Scenario | Data used |
|---|---|
| First launch (NASR index, D-ATIS list, chart index) | ~11–16 MB |
| Opening an airport page (state file, METAR, NOTAMs, D-ATIS) | 0.05–0.8 MB (state file only once per cycle) |
| Opening an approach chart | 0.1–0.5 MB |
| One-time downloads in About: obstacles + Northeast terrain | ~95 MB (use Wi-Fi) |
| Map, one hour, VFR chart + METAR + TFR, moderate panning | ~10–40 MB, plus ~5–12 MB per settled view for fill-in (none for tiles already saved this cycle) |
| Area download, Northeast, VFR z11 + IFR low z10 + IFR high z9 | ~260 MB (use Wi-Fi) |
| Live traffic, 10 s polling, 40 nm, one hour | ~4–30 MB (360 polls × 10–80 KB) |
| Winds for a route | ~0.05–0.15 MB |
| GDL 39 in flight | No internet data |

**Offline (no cell coverage):** airports saved with "Download for offline" (data, charts,
kneeboard), obstacles, terrain, chart tiles saved this cycle (or the last, flagged expired) and GDL 39 GPS/traffic all keep working.
METARs, map weather, TFRs, winds, D-ATIS, NOTAMs and adsb.fi need a connection.

---

## 7. Keys and accounts

| Service | Needs | Where stored |
|---|---|---|
| FAA NOTAM API | client_id + client_secret (api.faa.gov) | iPhone Keychain |
| AOPA kneeboard | aopa.org sign-in (if required) | In-app browser cookies |
| 1800wxBrief | Leidos account (optional) | In-app browser cookies |
| GitHub data jobs | Built-in `GITHUB_TOKEN` | GitHub Actions |
| Everything else | None (free/public) | n/a |

---

## Constrained network mode (About → Constrained network)

Turns on automatically when iOS reports an ultra-constrained (carrier satellite) path (`NWPath.isUltraConstrained`, iOS 26), optionally when Low Data Mode is on, or manually. Plan for roughly 100 Kbps. Every network call goes through `NetGate` (`Sources/ConstrainedNetwork.swift`).

| Policy | Sources |
|---|---|
| **Live** (small) | METARs (Route tab), map METAR/TAF (only when the view is ≤ 2°), PIREPs, SIGMET/AIRMET (every 15 min), D-ATIS text, NOTAMs, TFR list (~10 KB), winds aloft |
| **Local** | GDL 39 over Bluetooth |
| **Saved data only** | TFR shapes, NASR airport data, navaids/fixes/airspace (aero), d-TPP index, chart PDFs and AOPA kneeboards (offline airports), saved VFR sectional / TAC / IFR low / IFR high tiles, obstacles, terrain (Topo: whatever the URL cache kept) |
| **Off** | G-AIRMETs, NAVAID layer, adsb.fi traffic, radar tiles, embedded web pages |
| **Not controlled** | Apple satellite/street base map (iOS manages it) |

**Prepare on Wi-Fi** saves: the NASR index plus every state file (~7 MB), the d-TPP index, the D-ATIS list, TFR shapes, offline packages for route and favorite airports, an area download of the charts selected in Chart downloads, obstacles, and optionally terrain.

**Entitlement:** `com.apple.developer.networking.carrier-constrained.app-optimized = true` is declared in `project.yml` and embedded in the build by ad-hoc signing in CI. It only takes effect if the signing profile allows it. Free Apple ID profiles from SideStore usually don't, so it may be removed at install.

### Chart tiles on the phone (About → Chart downloads)

VFR sectional, TAC, IFR enroute low and IFR enroute high come from the FAA AIS ArcGIS tile services (§3.9) and are saved as PNG files in `Application Support/ChartTiles/<layer>/c<yyyyMMdd>/<z>/<x>_<y>.png`. The middle folder is the 56-day chart cycle (anchor 2026-11-26). The folder is excluded from iCloud backup. They get there three ways:

1. **Save as you browse** (on by default): every tile the map downloads is written to the current-cycle folder. Looking over a route before a flight caches exactly what you saw.
2. **Fill in around the view** (on by default; optional Wi-Fi only): 2 s after the map stops moving, the app saves the visible area plus 15% margin from 3 zoom levels coarser to 2 finer. It goes no deeper than the chart's download detail + 1 and no more than 350 tiles per view, coarse levels first, 4 at a time at background priority. Tiles already saved are skipped. Panning again cancels it.
3. **Area download** (button): every tile for Northeast or for a radius around route/favorite airports, from zoom 5 to the detail set per chart. It skips tiles already saved this cycle, ignores the auto-save limit, and retries failures once.

Steps 1 and 2 stop when saved charts reach the auto-save limit (default 2 GB). Nothing is fetched in constrained mode.

**Reading order on the map:** saved tile for this cycle → network (and save it) → saved tile from the expired cycle (the map shows an orange "expired chart cycle" note) → the nearest saved coarser tile, enlarged (up to 5 levels).

**Expiry:** About shows each chart's tiles and size for this cycle and the cycle end date, in orange within 7 days. Expired cycles are listed separately. One expired cycle is kept as an offline fallback; older ones are deleted on the next scan.

| Area download, Northeast 40–47.6°N, 80–66.8°W | Default zoom | Tiles | Size (approx.) |
|---|---|---|---|
| VFR sectional | 11 | 6,246 | ~220 MB |
| IFR low | 10 | 1,610 | ~35 MB |
| IFR high | 9 (full) | 432 | ~6 MB |

Tile counts are exact for the box. Sizes are estimates until a download reports real totals.

### Map data on satellite / IFR charts (Map → Map data)

Drawn from the aero data above. Nothing is fetched while you pan.

* **Shown on:** satellite, street, IFR low and IFR high charts, and optionally on VFR/TAC/Topo.
* **Symbols:** airports (blue towered, magenta non-towered, hollow private), navaids (VOR, VOR/DME, VORTAC, TACAN, DME and NDB symbols), fixes (triangles; magenta stars for VFR waypoints), user waypoints (orange flags).
* **Outlines:** class B light blue, C magenta, D yellow dashed, E surface magenta dotted, each labeled with ceiling over floor in hundreds of feet (e.g. 70 over SFC); ARTCC boundaries as dashed lines (HIGH on IFR high, otherwise LOW).
* **Zoom limits:** airports under 5° of longitude across the screen (private airports under 1.2°), navaids under 10°, fixes under 1.6°, D under 6°, E under 3°. Fixes are filtered by chart: high on IFR high; low and compulsory on IFR low; low and VFR elsewhere.

Tapping a symbol, or long-pressing the map, opens the radial menu (D→, info, airspace at the point, weather, add to or remove from the route, user waypoint). The weather sector makes one METAR request (~1 KB).

### IFR planning (Route tab → IFR)

* **Altitudes:** odd thousands for magnetic courses 000–179°, even thousands for 180–359°.
* **14 CFR 91.177 minimum, per leg:**
  * If both ends of the leg are on the same airway: the highest CIFP MEA along that part (Part 95).
  * Otherwise: the highest terrain or obstacle within 4 NM of the course line, plus 2,000 ft in
    designated mountainous areas or 1,000 ft elsewhere.
  * Terrain comes from the downloaded SRTM tiles (max-pooled ~180 m cells, so peaks aren't missed).
    Elsewhere it comes from the Open-Meteo elevation API (Copernicus GLO-90, 0.5 NM grid, about
    17 points per NM of route, 100 per request).
  * Obstacles come from the FAA DOF, when downloaded.
  * Designated mountainous areas are the 14 CFR 95.13 (Eastern, with the Hudson/Champlain/Mohawk
    exception) and 95.15 (Western, two exceptions) boundaries, coded from the regulation text. The
    "along the border" segments are approximated.
  * The FAA OROCA along the route is shown as a cross-check.
* **Approaches:** picking a transition puts the IAF, transition, IF and FAF before the destination
  (runway and missed-approach legs are left out). The fixes are marked so a new choice replaces them.
* **Preferred routes:** "Use this route" expands airways to their fixes. SIDs/STARs stay in the route
  string only. TEC altitudes become the selected altitude.
