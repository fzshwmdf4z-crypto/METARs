# AeroPulse – external data sources and data requirements

AeroPulse (formerly "METARs") is a personal iPhone aviation app. This document lists every external
service the app talks to: what it pulls, the URL and mechanism, how often, roughly how many bytes,
and what is kept on the phone. It also covers the GitHub Actions jobs that repackage large
government datasets, so the phone never downloads them raw.

Sizes marked **measured** come from the files published in this repository's releases for the
2026-11-26 cycle (checked November 30, 2026) or from downloads on December 4, 2026. Other sizes are
typical figures. **§2 is the one-page summary**; each row links to its details.

Every network request goes through one gate (`NetGate`, `Sources/ConstrainedNetwork.swift`), which
enforces constrained-network mode (§8).

---

## 1. How data reaches the app

| Pattern | What happens | Examples |
|---|---|---|
| **Live** | The phone calls the provider's API when the data is shown, sometimes on a timer. Little or nothing is kept. | METARs, TAFs, map weather, TFRs, winds aloft, terrain samples for IFR minimums, adsb.fi traffic, D-ATIS text, NOTAMs, GFA weather maps, LAMP |
| **Repackaged and cached** | A GitHub Actions job downloads the official file, converts it into small compressed files and publishes them as a GitHub **release**. The phone downloads them once per data cycle and keeps them. | FAA NASR airport data, D-ATIS list; navaids, fixes, airspace, special use airspace, approaches, airways, preferred routes; FAA obstacles; SRTM terrain |
| **Fetched once and saved** | The phone downloads the official file directly and keeps it until the cycle ends. | d-TPP chart index, chart PDFs for offline airports, FAA chart tiles (VFR/TAC/IFR), TFR shapes, weather charts, GFA weather maps, LAMP |
| **Embedded web page** | The app shows the provider's own page in an in-app browser. Data use depends on the page. | 1800wxBrief, interactive AWC pages, LiveATC, FAA NOTAM Search, tfr.faa.gov detail pages |
| **Local** | No internet. | Garmin GDL 39, Bad Elf / Dual XGPS GPS over Bluetooth; diagnostic logs |

Repackaged files are served from
`https://github.com/fzshwmdf4z-crypto/METARs/releases/download/<release-tag>/<file>`.

---

## 2. At a glance: every data source

**Kind:** *Live* = downloaded when shown; *Cached* = downloaded once per data cycle and kept;
*Saved* = kept on the phone after viewing or an explicit download; *Local* = Bluetooth, no internet.
**Satellite** = constrained-network mode (§8): *Yes* = still fetched live, *Saved only* = shows what's
on the phone, *No* = off. Everything works on **Wi-Fi** and **cellular**; ⚠ marks large downloads
best done on Wi-Fi. Sizes are per pull; **measured** where noted, otherwise approximate.

| # | Data | Source | Size per pull | Kind | Wi-Fi | Cellular | Satellite | Details |
|---|---|---|---|---|---|---|---|---|
| 1 | Route METARs (route corridor or one airport/navaid/fix, 5–50 NM) | aviationweather.gov | 5–60 KB per route | Live | Yes | Yes | Yes | [§3.1](#src-awc) |
| 2 | WX sheet (METAR, nearest METARs, TAF) | aviationweather.gov | 2–20 KB | Live | Yes | Yes | Yes | [§3.1](#src-awc) |
| 3 | Radial-menu flight-category badge | aviationweather.gov | ~1 KB | Live | Yes | Yes | Yes | [§3.1](#src-awc) |
| 4 | Map layers: METAR, TAF, PIREP, NAVAID | aviationweather.gov | 20–400 KB per layer | Live | Yes | Yes | METAR/TAF (view ≤ 2°), PIREP; NAVAID no | [§3.1](#src-awc) |
| 5 | Map layers: SIGMET/AIRMET, G-AIRMET | aviationweather.gov | 50–500 KB each | Live | Yes | Yes | SIGMET every 15 min; G-AIRMET no | [§3.1](#src-awc) |
| 6 | GFA weather maps on the map (cig/vis, clouds, precip, thunderstorms, temps, winds, turbulence, icing) | aviationweather.gov (web-app endpoint) | 12–122 KB per image **measured** | Live, saved 30 min | Yes | Yes | Saved only | [§3.11](#src-gfa) |
| 7 | LAMP (experimental): flight category, ceiling, visibility, probabilities, 38 h | NOAA NOMADS (NWS MDL) | 4.5 MB per hourly run **measured** | Live, saved until a newer run | Yes | Yes ⚠ | Saved only | [§3.12](#src-lamp) |
| 8 | Weather charts (Charts tab): GFA surface & clouds, icing, prog charts | aviationweather.gov | 120–670 KB per image **measured**; "Save all" ~10 MB | Live or Saved | Yes | Yes | Saved only | [§3.13](#src-wxcharts) |
| 9 | Interactive AWC pages, 1800wxBrief, LiveATC, FAA pages | those sites | page-dependent (MB) | Live (web) | Yes | Yes | No | [§3.10](#src-web) |
| 10 | Winds aloft | Open-Meteo | 30–150 KB per route | Live (30 min in memory) | Yes | Yes | Yes | [§3.2](#src-openmeteo) |
| 11 | Terrain samples for IFR minimums | Open-Meteo elevation | 1–2 KB per 100 points | Live | Yes | Yes | Yes | [§3.2](#src-openmeteo) |
| 12 | TFRs (list + shapes) | tfr.faa.gov | list ~10 KB, shapes 0.5–2 MB | Live; shapes saved | Yes | Yes | List only (saved shapes) | [§3.3](#src-tfr) |
| 13 | Live traffic | adsb.fi | 5–150 KB per poll | Live | Yes | Yes ⚠ | No | [§3.4](#src-adsbfi) |
| 14 | D-ATIS text | atis.info | 1–3 KB | Live | Yes | Yes | Yes | [§3.5](#src-datis) |
| 15 | NOTAMs | FAA NOTAM API (your keys) | 5–200 KB | Live | Yes | Yes | Yes | [§3.6](#src-notam) |
| 16 | Airport data (NASR) + D-ATIS list | GitHub release `nasr-latest` | index 526 KB, state 1–590 KB, all 6.7 MB **measured** | Cached (28 days) | Yes | Yes | Saved only | [§4.1](#src-nasr) |
| 17 | Navaids, fixes, airspace, SUA, approaches, airways, preferred routes | GitHub release `aero-latest` | 6.0 MB **measured** | Cached (28 days) | Yes | Yes | Saved only | [§4.4](#src-aero) |
| 18 | Chart index (d-TPP) | aeronav.faa.gov | 10–15 MB XML | Cached (28 days) | Yes | Yes ⚠ | Saved only | [§3.7](#src-tpp) |
| 19 | Approach plates / diagrams (PDF) | aeronav.faa.gov | 100–500 KB per chart | Live, or saved for offline airports | Yes | Yes | Saved only | [§3.7](#src-tpp) |
| 20 | AOPA kneeboard | aopa.org (your sign-in) | 0.2–1 MB | Live, or saved for offline airports | Yes | Yes | Saved only | [§3.7](#src-tpp) |
| 21 | Chart tiles: VFR sectional, TAC, IFR low/high | FAA AIS tile services | 15–60 KB per tile; area downloads up to ~220 MB | Saved (56-day cycle) | Yes | Yes ⚠ | Saved only | [§3.8](#src-tiles), [§6](#src-tiles-notes) |
| 22 | Topo tiles | USGS National Map | 15–60 KB per tile | Live (web cache) | Yes | Yes | Whatever the cache kept | [§3.8](#src-tiles) |
| 23 | Radar tiles | Iowa Environmental Mesonet | 5–40 KB per tile | Live (web cache) | Yes | Yes | No | [§3.8](#src-tiles) |
| 24 | Apple satellite / street base map | Apple MapKit | managed by iOS | Live (iOS cache) | Yes | Yes | iOS decides | [§3.8](#src-tiles) |
| 25 | Obstacles (DOF) | GitHub release `dof-latest` | 10.2 MB **measured** | Saved, manual (56 days) | Yes | Yes ⚠ | Saved only | [§4.2](#src-dof) |
| 26 | Terrain (SRTM, Northeast) | GitHub release `terrain-ne` | 84 MB **measured** | Saved, manual (never expires) | Yes | Yes ⚠ | Saved only | [§4.3](#src-terrain) |
| 27 | Garmin GDL 39 | Bluetooth | no internet | Local | n/a | n/a | Works (no internet) | [§3.9](#src-gdl39) |
| 28 | External GPS (Bad Elf, Dual XGPS) | Bluetooth | no internet | Local | n/a | n/a | Works (no internet) | [§3.14](#src-extgps) |
| 29 | App builds | GitHub release `build-N` | 2.8 MB **measured** (build 79) | Manual | Yes | Yes | n/a | [§4.5](#src-build) |
| 30 | Diagnostic logs | on the phone | up to 25 MB, only when you share | Local | n/a | n/a | n/a | [§5](#src-storage) |

---

## 3. Live sources

<a id="src-awc"></a>
### 3.1 aviationweather.gov Data API (NOAA Aviation Weather Center)

* **Base URL:** `https://aviationweather.gov/api/data/`
* **Rules (from AWC):** max 100 requests per minute; most endpoints return at most 400 entries;
  send a custom User-Agent (the app sends `METARs-iOS/…`).

| Endpoint | Used for |
|---|---|
| `metar?bbox=minLat,minLon,maxLat,maxLon&format=json` | Route tab: one box around the route (or one airport/navaid/fix) padded by the off-route distance (About → Route METARs, 5–50 NM, default 25). The app keeps departure first, destination last and only stations within the distance and between the ends. Skipped instantly with no connection; pulled when one returns. |
| `metar?ids=K5B2,KBED&format=json` | WX sheet, radial-menu flight category |
| `metar?bbox=minLat,minLon,maxLat,maxLon&format=json` | WX sheet: three nearest reports when a field has no METAR (box ±0.8° lat) |
| `taf?ids=KALB&format=raw` | WX sheet TAF |
| `metar` / `taf` / `pirep` (`age=2`) / `navaid` `?format=geojson&bbox=…` | Map layers, visible area |
| `airsigmet?format=geojson`, `gairmet?format=geojson` | National map layers |

* **Map throttling:** waits until you stop panning (1.2 s), skips station layers when zoomed out
  past ~7° of latitude, waits 250 ms between layers, refreshes national products at most every 5 min.
* **Retired:** `windtemp` (FB winds-aloft tables) returns HTTP 400 since the NAM retirement
  (NWS SCN 26-47, Nov 3 2026). Replaced by §3.2.

<a id="src-openmeteo"></a>
### 3.2 Open-Meteo (winds aloft and terrain elevation)

* **Winds aloft:** `https://api.open-meteo.com/v1/gfs?latitude=…&longitude=…&hourly=wind_speed_<p>hPa,wind_direction_<p>hPa,geopotential_height_<p>hPa…&wind_speed_unit=kn&timezone=GMT&forecast_days=2`
  * Levels 1000–600 hPa (surface to ~14,000 ft). Heights convert levels to MSL altitudes, interpolated.
  * Points: departure, destination and each leg midpoint (up to 20, one call).
* **Elevation (IFR minimums):** `https://api.open-meteo.com/v1/elevation?latitude=…&longitude=…`
  (Copernicus GLO-90 DEM, metres).
  * Only for off-airway legs outside the downloaded Northeast terrain.
  * Grid: every 0.5 NM along the leg and every 0.5 NM across ±4 NM (17 points per step), 100 points per call.
* **Terms:** free for non-commercial use, no key, under 10,000 calls/day; CC BY 4.0 attribution.

<a id="src-tfr"></a>
### 3.3 TFRs – tfr.faa.gov

* **List:** `https://tfr.faa.gov/tfrapi/getTfrList`
* **Shapes:** `https://tfr.faa.gov/geoserver/TFR/ows?service=WFS&version=1.1.0&request=GetFeature&typeName=TFR:V_TFR_LOC&maxFeatures=2000&outputFormat=application/json&srsname=EPSG:4326`
* **Mechanism:** both fetched together; only shapes whose NOTAM is on the current list are drawn.
  The shapes file is saved (`Caches/tfr-shapes.geojson`), so constrained mode can refresh only
  the 10 KB list.
* **When:** on map open, then every 10 minutes while the map is shown.

<a id="src-adsbfi"></a>
### 3.4 Live traffic – adsb.fi Open Data API

* **URL:** `https://opendata.adsb.fi/api/v2/lat/<lat>/lon/<lon>/dist/<nm>`. Centre is the map
  centre; radius is the smaller of half the screen diagonal and the setting (default 40 NM, max 250).
* **When:** only while enabled and the map is open, every 5–60 s. Never more than 1 request/s.
* **Terms:** free, no key, personal/non-commercial use.

<a id="src-datis"></a>
### 3.5 D-ATIS – atis.info

* **Which airports:** `nasr-latest/datis.json` (FAA NASR ATIS records marked D-ATIS; 95 airports).
* **Text:** `https://atis.info/api/<ICAO>`, fetched when you tap D-ATIS or open the WX sheet of a
  D-ATIS airport. Not cached.

<a id="src-notam"></a>
### 3.6 NOTAMs – FAA NOTAM API

* **URL:** `https://external-api.faa.gov/notamapi/v1/notams?domesticLocation=<ID>&responseFormat=geoJson&pageSize=200&pageNum=N`
* **Auth:** `client_id` / `client_secret` from api.faa.gov, entered in About, kept in the Keychain.
* **When:** each time an airport page opens (up to 10 pages). Without keys: FAA NOTAM Search in
  the in-app browser.

<a id="src-tpp"></a>
### 3.7 FAA charts (d-TPP) – aeronav.faa.gov

* **Index:** `https://aeronav.faa.gov/d-tpp/<cycle>/xml_data/d-tpp_Metafile.xml`, once per 28-day
  cycle (falls back to the previous cycle if the new one isn't posted), turned into JSON on the phone.
* **PDFs:** `https://aeronav.faa.gov/d-tpp/<cycle>/<pdf>`. Georeferencing comes from the PDF itself.
* **AOPA kneeboard:** `https://www.aopa.org/Kneeboard/Kneeboard/GeneratePdf?airportId=<id>`,
  using your aopa.org cookies from the in-app browser.

<a id="src-tiles"></a>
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

<a id="src-gdl39"></a>
### 3.9 Garmin GDL 39 (Bluetooth, no internet)

* **iPhone:** iOS External Accessory. A GDL 39 3D on firmware 4.81 offers only `com.garmin.connext`
  (Garmin Connext), which is encrypted (ECDH key exchange, then AES). AeroPulse opens the session,
  records the first 10 s for the diagnostic log, then releases the unit and shows "not supported yet".
  Older firmware offering `com.garmin.gdl39_a…d` uses the community protocol below.
* **Community protocol** (github.com/daedalus/gdl39; verified from a PC over Bluetooth serial):
  NMEA GPS at 1 Hz, `/RAM/TRAFFIC_STATE` every ~3 s, `/RAM/GROUND_STATION_LOG` every 10 s, one
  FIS-B text product every 8 s.
* **Full research:** `aeropulse/gdl39_research/README.md`.

<a id="src-web"></a>
### 3.10 Embedded web pages

1800wxBrief, the interactive AWC pages (GFA, prog charts) in the Charts tab, LiveATC (`liveatc.net/search/?icao=…`), FAA NOTAM Search,
tfr.faa.gov detail pages, api.faa.gov. Data use depends on those sites.

<a id="src-gfa"></a>
### 3.11 GFA weather maps on the map (aviationweather.gov)

* **What:** Map → ☰ → *Weather maps (GFA)*. One product at a time, drawn on AeroPulse's map:
  flight category, ceiling, visibility, cloud cover/tops/bases, precipitation, thunderstorms,
  temperature, winds, turbulence (GTG), icing severity. Altitude where it applies; now to +18 h.
* **Request:** `https://aviationweather.gov/api/site/model?model=gfaak&level=<level>&type=<product>&date=<YYYYMMDDHHmm valid>`
  (the request AWC's own GFA page makes; not a documented public API). Returns a transparent
  1570×1110 Web Mercator GIF placed at [[-0.196746, -215.69104], [76.97271, -39.508957]].
  HTTP 204 means no forecast for that time.
* **Size (measured):** 12–122 KB per image (flight category 44 KB, thunderstorms 12 KB, icing 65 KB,
  turbulence 122 KB).
* **Pacing:** slider changes are debounced (0.45 s); at most one request every 1.5 s.
* **Kept:** `Caches/gfa/`, reused for 30 min; shown with its age when offline or on satellite.
* **Research:** `aeropulse/awc_research/README.md`.

<a id="src-lamp"></a>
### 3.12 NWS LAMP (experimental) – NOAA NOMADS

* **What:** Map → ☰ → *LAMP (experimental)*: airport dots (optional 25 NM shading) for flight
  category, ceiling, visibility, and the chance of ceiling < 1,000 ft, ceiling < 3,000 ft and
  visibility < 3 SM, hourly for 38 h. Tap a dot for that airport's full forecast.
* **Request:** `https://nomads.ncep.noaa.gov/pub/data/nccf/com/lmp/prod/lmp.<YYYYMMDD>/lmp.t<HH>30z.fltcat.f001-f038.txt`
  (official NWS MDL product; the same LAMP bulletins AWC's ceiling & visibility dashboard uses).
* **Size (measured):** 4.5 MB per run (1,818 airports × 38 h). Runs hourly at HH:30, posted a few
  minutes later; the app downloads only when a newer run should exist.
* **Kept:** `Caches/lamp/fltcat.txt` until the next run. Positions come from the NASR index.
* **Not used (too large for the phone):** gridded LAMP GRIB2, 11–21 MB per field. See
  `aeropulse/awc_research/README.md`.

<a id="src-wxcharts"></a>
### 3.13 Weather charts (Charts tab)

* **What:** a *Live* / *Saved (offline)* toggle and **Save all charts for offline**: GFA surface
  (ceiling & visibility, precipitation, thunderstorms, surface winds) and GFA clouds for the chosen
  region (+3 to +18 h), FIP icing severity and probability (0 to +18 h), WPC prog charts (analysis to
  +6 days).
* **Requests:** `https://aviationweather.gov/data/products/` +
  `gfa/F<hh>_gfa_{sfc,clouds}_<region>.png`, `icing/F<hh>_fip_max_{sev,prob}.gif`,
  `progs/F000_wpc_sfc.gif`, `progs/F<hhh>_wpc_prog.gif`.
* **Size (measured):** GFA 460–670 KB per image, icing ~120 KB, prog ~135–145 KB; "Save all" ≈ 50
  images ≈ 10 MB.
* **Pacing:** one image at a time with a 0.6 s pause; stops on HTTP 429/5xx; no repeat full download
  within 15 min; live viewing reuses copies fetched in the last 10 min.
* **Kept:** `Caches/wxcharts/`, shown with its age (warning after 6 h).

<a id="src-extgps"></a>
### 3.14 External GPS – Bad Elf, Dual XGPS (Bluetooth, no internet)

* iOS External Accessory protocols `com.bad-elf.gps` and `com.dualav.xgps170`. The app reads NMEA
  (checksum-checked) for position, speed, track and altitude. The GDL 39 takes priority when it has a
  fix. XGPS170 ADS-B data isn't decoded.

---

## 4. Server-side data jobs (GitHub Actions in this repo)

These run on GitHub's servers. Each downloads the official files, converts them and uploads the
result to a release (`gh release upload --clobber`). Data files are raw-DEFLATE JSON, decoded on
the phone with `NSData.decompressed(using: .zlib)`.

<a id="src-nasr"></a>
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

<a id="src-dof"></a>
### 4.2 `dof.yml` – FAA Digital Obstacle File → `dof-latest`

* **Schedule:** weekly (Wednesdays 12:41 UTC); the FAA publishes every 56 days.
* **Source:** `https://aeronav.faa.gov/Obst_Data/DOF_<YYMMDD>.zip` (~32 MB).
* **Output (measured):** `dof.bin.z` **10.2 MB** (1,283,147 obstacles, 14-byte records) plus
  `dof-meta.json` (next release date = expiry in the app).

<a id="src-terrain"></a>
### 4.3 `terrain.yml` – SRTM terrain → `terrain-ne`

* **Trigger:** manual / script change (terrain doesn't change).
* **Source:** NASA SRTM GL1 v003 (void-filled, 1″) from OpenTopography's public mirror
  `https://opentopography.s3.sdsc.edu/raster/SRTM_GL1/SRTM_GL1_srtm/N42W074.tif`.
* **Region:** N40–N47, W080–W067 (98 land tiles).
* **Processing:** each tile becomes 1200×1200 cells of 3″, keeping the **maximum** of each 3×3 block,
  row-delta coded and compressed.
* **Output (measured):** 98 `.ter` files + index, **84 MB**.
* **On the phone:** a max-elevation pyramid is built per tile; the coarse levels are saved (~23 MB).

<a id="src-aero"></a>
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

<a id="src-build"></a>
### 4.5 `build.yml` – app → `build-N`

On every app change: protocol self-tests, Xcode 26 build of an unsigned `.ipa` (2.8 MB as of build 79), ad-hoc
signing to embed the entitlements, release. A failed build opens an issue with the compiler errors.

---

<a id="src-storage"></a>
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
| GFA weather map images | Caches/gfa | 12–122 KB each | Reused 30 min; replaced as viewed |
| LAMP station file | Caches/lamp | 4.5 MB | Replaced by the next hourly run |
| Saved weather charts (Charts tab) | Caches/wxcharts | ~10 MB per "Save all" | Overwritten by the next save; age shown |
| Diagnostic logs | Documents/Logs (visible in the Files app) | up to 25 MB per file | Until you delete them (About → Diagnostics) |
| User waypoints, favorites, aircraft, settings | UserDefaults | under 100 KB | n/a |
| Pilot profile, NOTAM API keys | Keychain (this device only) | under 10 KB | n/a |

iOS may clear **Caches** when storage is low; those files download again automatically.
Application Support data is removed only from About or by deleting the app.

---

## 6. Feature notes that affect data use

<a id="src-tiles-notes"></a>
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
| GFA weather map, stepping through 18 hours of one product | ~0.2–2 MB |
| LAMP, one run (covers 38 hours) | ~4.5 MB per hour it's refreshed |
| Weather charts "Save all" (Charts tab) | ~10 MB |
| GDL 39 in flight | No internet |

**Offline (no connection), these keep working:**
- Airport data you've opened, and airports downloaded for offline (charts, kneeboard)
- All map data: airspace, special use airspace, navaids and fixes
- Approaches, airways and preferred routes
- IFR minimums, wherever terrain is downloaded
- Obstacles and terrain
- Chart tiles saved this cycle (last cycle's tiles too, flagged expired)
- TFR shapes as last saved
- GFA weather maps, LAMP and weather charts as last saved (with their age)
- GDL 39 GPS and traffic

METARs, TAFs, map weather, TFR updates, winds, D-ATIS, NOTAMs and adsb.fi need a connection.
With no connection the Route tab still plans the route and shows a *Pull METARs* button.

---

## 8. Constrained network mode (About → Constrained network)

Turns on automatically when iOS reports an ultra-constrained (carrier satellite) path
(`NWPath.isUltraConstrained`, iOS 26), optionally with Low Data Mode, or manually. Plan for
~100 Kbps.

| Policy | Sources |
|---|---|
| **Live** (small) | METARs, WX sheet, map METAR/TAF (view ≤ 2°), PIREPs, SIGMET/AIRMET (every 15 min), D-ATIS text, NOTAMs, TFR list (~10 KB), winds aloft, Open-Meteo terrain samples for IFR minimums |
| **Local** | GDL 39, Bad Elf / Dual XGPS |
| **Saved data only** | TFR shapes, NASR airport data, aero data (map data, approaches, airways, preferred routes), d-TPP index, chart PDFs and kneeboards (offline airports), saved chart tiles, obstacles, terrain, GFA weather maps, LAMP, weather charts (Charts tab) |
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
