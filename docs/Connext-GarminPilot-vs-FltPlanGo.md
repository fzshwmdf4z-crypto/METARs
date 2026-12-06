# Connext: Garmin Pilot vs. FltPlan Go — do they link to the GDL 39 differently, and does one get more?

**Question investigated.** We replicated FltPlan Go's way of talking to the GDL 39 3D (app‑layer MD5
auth, then unencrypted sensor streaming — see `GDL39-Protocol.md` §10). Does **Garmin Pilot** authenticate
or link **differently**, and does that give it **extra features** a third‑party app can't get — e.g. "MapMX"
/ sharing flight‑plan routes to a GNX 375?

**Short answer.**
1. **No — both apps link to the GDL 39 the exact same way.** They embed the *same* Garmin Connext
   library (`libDCI_CONNEXT.so`) and use the *same* app‑layer MD5 challenge/response. Garmin Pilot has no
   secret better pipe to a GDL 39.
2. **Garmin Pilot does have many more Connext features** — flight‑plan transfer, Database Concierge
   (nav‑DB/chart push), "Enhanced" per‑product FIS‑B, GSR 56 Iridium sat‑phone SMS/voice, biometrics, etc.
   **But every one of those is gated by the *device*, not the app.** They light up only with hardware that
   implements them (GTN 650/750, GNX 375, GPS 175, FlightStream 210/510, GSR 56…). **The GDL 39 implements
   none of them** — it is a receive‑only sensor (GPS/ADS‑B/FIS‑B/AHRS/pressure).
3. **"MapMX" is real but unrelated** — it's a legacy Garmin **RS‑232 serial** format (panel GPS → MFD/EFIS
   moving‑map), *not* Connext and not in either app (zero hits). The feature you mean — pushing a route from
   the app to a GNX 375 — is Garmin's **Connext flight‑plan transfer** (`ConnextMessageFlightPlanTransfer`),
   which both apps have and which needs a panel navigator. A GDL 39 can't receive a flight plan either way.

So: switching to Garmin Pilot would get us **nothing additional from the GDL 39**. The ceiling is the
device, not the app or its credentials.

---

## 1. Evidence base

Examined the real shipping packages in `phone_apps/` (decompiled strings from the Android builds, which
share Garmin's `com.digcy.*` codebase with the iOS builds):

| Package | Connext native libs present | Java Connext msg types¹ |
|---|---|---|
| **Garmin Pilot** `com.digcy.pilot` | `libDCI_CONNEXT.so`, **`libConnextPackager.so`**, `libDCI_FISBIG.so`, `libDCI_GMAP.so`, `libDCI_OBSTACLE.so`, `libDCI_TERRAIN.so`, `libadb-lib.so` | **201** |
| **FltPlan Go** `com.fltplan.go` | `libDCI_CONNEXT.so`, `libDCI_FISBIG.so`, `libDCI_NAVDB.so`, `libDCI_OBSTACLE.so`, `libadb-lib.so` | **166** |

¹ distinct `ConnextMessage*` classes found in the dex.

**Key fact: FltPlan Go is Garmin‑owned and built on the same `com.digcy.*` Connext SDK as Garmin Pilot.**
That's why FltPlan Go *also* contains flight‑plan‑transfer, Database‑Concierge, Enhanced‑FIS‑B and
bonding/passkey classes (hit counts in FltPlan Go's dex: `FlightPlanTransfer` 17, `DbTfr` 39,
`DbConcierge` 80, `EnhancedFisB` 56, `BondingListener` 3, `passkey` 7). The two apps are not using
different *protocols*; they're the same stack with different product surface and a couple of extra native
libraries in Garmin Pilot.

---

## 2. How each app authenticates / links

Both apps carry the **same two Connext auth paths** inside `libDCI_CONNEXT.so`, and which one is used is
decided by the **device**, not the app:

| Path | Used with | What it is | Where we stand |
|---|---|---|---|
| **App‑layer license auth** (MD5) | **GDL 39**, FlightStream, most receivers | `AUTH_RESPONSE = MD5(token ‖ challenge)`; sensor data then streams **in clear** (no AES, no compression). Each licensed app ships its own 48‑byte token + GRM_SALT "E" blob. | **Replicated** (§10). We used FltPlan Go's token; Garmin Pilot does the identical handshake with its own token. |
| **ECDH bonding + passkey** (P‑256 + AES) | **GTN 650/750, GNX 375, GPS 175, FlightStream 510…** | Full pairing: P‑256 key exchange (`TYPE_SIMPLE_PAIRING_RANDOMIZER_R256`), 6‑digit passkey (`_connextReceiveBondingPasskey`, `dispatchBondingPasskey`), then an AES session. Classes: `ConnextBondingListener`, `CxpAuthStatusType`. | Reverse‑engineered in `libDCI_CONNEXT.so` (see memory/bonding notes) but **the GDL 39 never uses it** — it advertises auth without an ECDH challenge and streams plaintext (`GDL39-Protocol.md` §10.14). |

**Conclusion on auth:** Garmin Pilot does **not** use a different or privileged handshake for the GDL 39.
The bonding/passkey machinery both apps carry is for *panel navigators*, which the GDL 39 isn't. For the
GDL 39 the MD5 app‑auth we already implemented is the whole story.

> Note: `AesObfuscator` / `com.digcy.obfuscator.AESObfuscator` in both apps is Google LVL license‑string
> obfuscation for stored credentials — **not** part of the Connext data path. Don't confuse it with the
> bonding AES session.

---

## 3. Why Garmin Pilot *looks* more capable — it's device‑gated

Garmin Pilot's extra 35 Connext message types over FltPlan Go are almost entirely **GSR 56 Iridium
sat‑phone** and in‑app messaging UI, plus a few housekeeping types:

- `ConnextMessageDatalinkGsr56SendSms / SendEmail / ReceiveSmsEmailList / StatusList / …`,
  `ConnextMessageDatalinkMakePhoneCall / BasicPhoneCallCommand / AdvancedPhoneCallCommand / Ivr /
  PhoneCommandResult` → **satellite phone / SMS / email / voice via a GSR 56 (GTN‑connected Iridium)**.
- `ConnextMessageFromCabinet`, `ConnextMessageChannel`, `ConnextMessageWirelessState`,
  `ConnextMessageDbFlowVersion`, `ConnextMessageFlightDataLogRequestFileOffsets`, and the Compose
  `ConnextMessages*` chat UI.

And Garmin Pilot alone ships the **native database/chart packager** (`libConnextPackager.so`), with
entry points like `CPLCreateConnectedDeviceTarUpdatePackage`, `CPLCreateFlightStreamTarUpdatePackage`,
`CPLCreateFlightStreamJeppesenChartTarUpdatePackage` — i.e. it can **build and push nav‑DB / Jeppesen‑chart
updates to a connected navigator** (Database Concierge). FltPlan Go references the DbConcierge classes but
lacks this native packager, so it can't actually build those packages.

**What each capability needs (none are a GDL 39):**

| Capability | Connext classes | Required hardware | On a GDL 39? |
|---|---|---|---|
| Flight‑plan / route transfer, Direct‑To | `ConnextMessageFlightPlanTransfer`, `ConnextMessageFlightPlanDirectToDownload`, `FPLStarSidSelector`, `ConnextFlightPlanTransferFragment` | GTN 650/750, GNX 375, GPS 175, FlightStream 210/510 | ❌ |
| Database / chart push (Database Concierge) | `ConnextMessageDbTfr*`, `libConnextPackager.so` | GTN/GNX/GPS 175 + FlightStream, Flight Stream 510 Wi‑Fi | ❌ |
| File transfer / File Cabinet | `ConnextMessageFileTransfer*`, `ConnextMessageFileCabinet` | GTN/GNX | ❌ |
| GSR 56 sat‑phone SMS / email / voice | `ConnextMessageDatalinkGsr56*` | GSR 56 (Iridium) via GTN | ❌ |
| Biometrics (HR / SpO₂) | `ConnextMessageBiometricHeartRate / PulseOx` | Garmin D2 watch / connext biometrics | ❌ |
| "Enhanced" per‑product FIS‑B | `ConnextMessageEnhancedFisB{Metar,Taf,Notam,Airmet,Sigmet,Pirep,Sua,Winds,NexradConus,NexradRegional,Traffic,MetarGraphical}` | decoded from the uplink via `libDCI_FISBIG.so` (both apps have it) | see §5 |
| **GPS / ADS‑B traffic / FIS‑B uplink / AHRS / pressure** | `ConnextMessageAHRS`, `…AdsbTraffic…`, FIS‑B uplink, `…BarometricPressure` | **GDL 39** | ✅ (what we already stream) |

The GDL 39's own capability directory (captured live, §10) advertises **only** the sensor ids — product
`0x1000`, GPS `0x2000–0x2005`, PVT `0x2010`, attitude `0x2100/0x2101`, pressure `0x2200`, traffic
`0x3000/0x3001`, FIS‑B uplink `0x3010`. No flight‑plan, database, file‑transfer or datalink ids are offered,
so even Garmin Pilot cannot invoke those against this unit.

---

## 4. "MapMX" — real, but a different thing entirely

**MapMX is a real Garmin protocol — but it's a legacy *wired RS‑232 serial* format, not Connext and not an
app feature.** It's how older panel GPS units (e.g. GNS 430W/530W, GTN) output flight‑plan + map/overlay
data over a serial wire to drive an external moving‑map display, MFD or EFIS. Installers configure a unit's
serial port for "MapMX" output. It lives entirely in the panel‑to‑panel wiring world.

Consistent with that, **"mapmx" has zero hits** across every `.so` and every dex in *both* Garmin Pilot and
FltPlan Go — because it isn't part of the phone/Connext path at all. So you've conflated two separate
route‑sharing mechanisms:

| | MapMX | Connext flight‑plan transfer |
|---|---|---|
| Medium | RS‑232 serial wire | Bluetooth / Wi‑Fi (Connext) |
| Endpoints | panel GPS → MFD/EFIS/moving‑map | **phone app ↔ panel navigator** |
| In the apps? | No (wiring/installer feature) | Yes — `ConnextMessageFlightPlanTransfer` |

The capability you actually want — **push a route from the app to a GNX 375** — is **Connext flight‑plan
transfer**: Garmin Pilot (or FltPlan Go — both have the class) sends the active route to a compatible
navigator over Bluetooth, directly or bridged by a FlightStream 210/510, as a `ConnextMessageFlightPlanTransfer`
carrying a Garmin **FPL** (Garmin's flight‑plan XML, the same `.fpl` used for import/export), with
file‑transfer messages for larger payloads. Supported targets include GTN 650/750, GNS 430W/530W, GPS 175,
GNX 375 and G3X Touch; the pilot must accept the incoming plan on the navigator before it goes active.

A **GDL 39 can never be a flight‑plan target by either mechanism** — it has no serial map output and
advertises no Connext flight‑plan capability. It's a receiver.

---

## 5. What this means for us

- **Nothing more to gain from the GDL 39 by switching apps or auth methods.** We already reach this unit's
  full capability. The MD5 app‑auth + unencrypted streaming is exactly what Garmin Pilot uses here too.
- **Big practical win for decoding the flight capture:** both apps ship **`libDCI_FISBIG.so`** (and we have
  it extracted), and Garmin's own `ConnextMessageEnhancedFisB*` classes decode the raw FIS‑B uplink
  (`0x3010`) into structured METAR/TAF/NOTAM/AIRMET/SIGMET/PIREP/SUA/Winds/NEXRAD/Traffic objects. Rather
  than re‑implement RTCA DO‑358 from scratch (§10.12.2), we can **emulate `libDCI_FISBIG.so`** the same way
  we emulated `libDCI_CONNEXT.so` (Unicorn harness, `tools/gdl39/cxpemu.py`) and feed it the `0x3010` bodies
  from a flight capture to get decoded products — a high‑fidelity reference decoder for free.
- **If flight‑plan‑to‑navigator is ever a goal**, it is a *separate* project targeting a GTN/GNX/GPS 175 (or
  a FlightStream), using the bonding/passkey path and `ConnextMessageFlightPlanTransfer` — unrelated to the
  GDL 39.

---

## 6. On‑wire stream requests — the three clients compared (Bluetooth HCI, 2026‑12‑06)

We captured each client's live Bluetooth (`tools/gdl39/capture_iphone_bluetooth.py`, iPhone 18 Pro via
`pymobiledevice3 btlogger`) and de‑wrapped the iAP2 → Connext records. All three authenticate identically
(MD5) and stream in clear; they differ only in **which streams they subscribe to and the request encoding**.

### cxpId rate pairs (measured from the NMEA `HHMMSS.ss` timestamps)

The directory pairs ids as **even = base rate, odd = fast rate**, same payload:

| Sentence / data | base (≈1 Hz) | fast | fast rate (measured) |
|---|---|---|---|
| `$GPGGA` | `0x2000` | `0x2001` | **5.0 Hz** (0.20 s gaps) |
| `$GPRMC` | `0x2002` | `0x2003` | **5.0 Hz** |
| `$GPGSA` | `0x2004` | `0x2005` | **5 Hz** |
| AHRS attitude | `0x2100` (5 Hz) | `0x2101` | **10 Hz** |

GPS tops out at the receiver's ~5 Hz fix rate; the AHRS genuinely produces 10 Hz on `0x2101`.

### What each client subscribes to

| cxpId | meaning | FltPlan Go | Garmin Pilot | **AeroPulse (now)** |
|---|---|---|---|---|
| 0x1000 | product data | ✅ | ✅ | ✅ |
| 0x1001 | product‑status (replies `00 00`) | ✅ | ✅ | ✅ |
| 0x1003 | product/control metadata (descriptor + ack) | — | ✅ | ✅ |
| 0x2001 | `$GPGGA` 5 Hz | ✅ | ✅ | ✅ |
| 0x2003 | `$GPRMC` 5 Hz | ✅ | ✅ | ✅ |
| 0x2005 | `$GPGSA` 5 Hz (sats‑in‑use, 2D/3D fix, PDOP/HDOP/VDOP) | — | ✅ | ✅ |
| 0x2010 | PVT binary (only a 2‑byte `3f 05` ctrl frame seen on bench) | — | ✅ | ✅ |
| 0x2100 | attitude 5 Hz | — | ✅ (used 5 Hz) | — |
| 0x2101 | attitude 10 Hz | ✅ | — | ✅ (we take 10 Hz) |
| 0x2200 | pressure altitude | — | — | ✅ (AeroPulse adds it) |
| 0x3000 | ADS‑B / TIS‑B traffic | ✅ | (none in range) | ✅ |
| 0x3010 | FIS‑B uplink | ✅ | (no uplink on bench) | ✅ |

Notes:
- **Attitude rate is not universal:** FltPlan Go asked for 10 Hz (`0x2101`), Garmin Pilot for 5 Hz
  (`0x2100`). AeroPulse takes the higher **10 Hz**.
- **Of Garmin Pilot's extras, only `0x2005` (GPGSA 5 Hz) carries usable data** — satellite count, fix
  type, and DOP/accuracy. `0x2010` and `0x1003` are control/metadata with no aviation payload on the bench;
  we subscribe to them anyway to mirror Garmin Pilot exactly (device‑accepted, receive‑only).
- Weather/traffic are **not** in the `0x100x` family — Garmin's dex has separate
  `Metar/Taf/Pirep/Notam/Tfr/RadarConus/RadarRegional/WindsAloft/Traffic/GroundStationUplinkCount`
  dispatchers, all derived from the `0x3010` FIS‑B uplink.

### Three request encodings (all accepted by the device)

Each client frames the subscription list differently — there is **no single canonical format**:

- **AeroPulse:** per‑entry `00 00 | cxpId(4 LE) | 01`. This is the layout the GDL 39 proved‑accepts;
  **reformatting it (e.g. to FltPlan Go's shape) makes the device reject the whole request and stream
  nothing** (build #100 regression). Change only the cxpId bytes, never the layout.
- **FltPlan Go:** per‑entry `cxpId(4 LE) | 01 0a 00` (mode/param/sep), with a separate first app record
  subscribing to `0x1001`, then the main list — both in one iAP2 frame.
- **Garmin Pilot:** full 32‑bit ICD ids (`group<<16 | sub`) with its own mode/rate bytes, one app record
  per stream.

AeroPulse now sends `0x1001` as a separate first record (like FltPlan Go), then its main list including
`0x1003/0x2005/0x2010`. The same changes are mirrored in the pure‑Python reference client
(`tools/gdl39/pyconnext.py`, driven by `live_view.py -noemu`); the live view exposes the new streams on
toggle **6** (`PVT / product‑meta`) and folds `0x2005` into the GPS toggle.

> ICD id encoding (from the Garmin Pilot APK dex, `icd_msg_0x<32bit>`): the on‑wire 16‑bit id is the ICD
> **group** (top 16 bits). `0x1000`=Product Data (36+ sub‑messages); `0x1001` has exactly two
> (`0x10010000/0x10010001`, a request/response pair). The exact human label for `0x1001`/`0x1003` is not
> recoverable from strings (the `CXP_ID_*` enum is alphabetical, no id↔name table) — would need `jadx`.

---

## 7. cxpId reference — seen in the APK but NOT yet used by us

These are referenced by Garmin Pilot (`com.digcy.gdl39.*` handlers / `CXP_ID_*` names) and apply to a
GDL 39, but we have **never subscribed to or captured** them. They are catalogued in code as
`Connext.CxpIdReference` (all `nil` — see below) and must stay unused until their numeric id is confirmed
**and** verified on‑wire **one at a time** (the device rejects the whole request on one bad entry — build
#105). We could not recover the numeric ids: the APK's `CXP_ID_*` enum is alphabetical with no id↔value
table in the strings, and no decompiler (`jadx`/`baksmali`/`dexdump`) was available in this environment.

### Receive streams (GDL 39‑applicable — each has a `com.digcy.gdl39.data.*Dispatcher`)

| CXP_ID name | id | what it is | value |
|---|---|---|---|
| `GRND_STATION_UPLINK_CNT_PERIOD_0DOT2HZ` | TBD | FIS‑B **ground‑station uplink counter**, every 5 s | **Best in‑air FIS‑B reception‑health signal** — ticks before any product decodes |
| `BATTERY_STATUS` | TBD | GDL 39 3D internal battery level | real GDL 39 stream |
| `GRND_UPLINK_LOG_PRIORITY_1/2/3` | TBD | raw UAT uplink log frames, by priority | likely the raw FIS‑B frame source |
| `UAT_GRND_UPLINK_LOG_1HZ` (`_LIGHTNING`, `_GAIRMET`) | TBD | raw UAT frames @1 Hz | raw FIS‑B |
| `SYSTEM_CURRENT_DATE_TIME` | TBD | device clock | diagnostic |
| `PRESSURE_SENSOR_STATUS` | TBD | baro‑sensor health | diagnostic |
| `CONNECTIVITY_INFO` | TBD | link info | diagnostic |
| `DEVICE_LOG` | TBD | device log | diagnostic |

### Commands (device **writes** — observation‑only; never send without per‑command sign‑off)

| CXP_ID name | id | note |
|---|---|---|
| `AHRS_ZERO_ATTITUDE` | TBD | "Reset pitch/roll" (observed from Garmin Pilot) |
| `AHRS_SET_HEADING_CALIBRATION` | TBD | |
| `ENABLE_DISABLE_PRESSURE_SENSOR` | TBD | |
| `CLEAR_DEVICE_LOG` | TBD | |
| `REBOOT_UNIT_CMD` | 0x20001103 *(candidate, UNVERIFIED)* | last TX before reboot; payload = unit name `GDL39` |

### Not device streams — FIS‑B decoded products

`CXP_ID_ENHANCED_FISB_{METAR_SPECI, GRAPHICAL_METAR_SPECI, TAF_AMEND, SIGMET, AIRMET, PIREP, NOTAM,
SUA_STATUS, WINDS_TEMPS_ALOFT, CONUS_NEXRAD, REGIONAL_NEXRAD}` are produced by **Garmin Pilot decoding the
`0x3010` UAT uplink locally** via `libDCI_FISBIG.so` — not separate subscriptions. (Our plan to decode
FIS‑B is to emulate that same lib — see §5.)

---

## Appendix — method

Decompiled strings only (no code executed from the packages). Native symbols via `strings` on the `.so`
files; Java classes/constants via `strings` on `classes*.dex`. Message‑type counts are distinct
`ConnextMessage*` class names. Packages: `phone_apps/GarminPilot.xapk` (base `com.digcy.pilot.apk` +
`config.arm64_v8a.apk`) and `phone_apps/FltPlanGo.xapk` (base `com.fltplan.go.apk` +
`config.armeabi_v7a.apk`).
