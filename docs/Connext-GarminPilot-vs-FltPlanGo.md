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

## Appendix — method

Decompiled strings only (no code executed from the packages). Native symbols via `strings` on the `.so`
files; Java classes/constants via `strings` on `classes*.dex`. Message‑type counts are distinct
`ConnextMessage*` class names. Packages: `phone_apps/GarminPilot.xapk` (base `com.digcy.pilot.apk` +
`config.arm64_v8a.apk`) and `phone_apps/FltPlanGo.xapk` (base `com.fltplan.go.apk` +
`config.armeabi_v7a.apk`).
