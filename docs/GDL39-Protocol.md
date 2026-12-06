# Garmin GDL 39 — Protocol & Decoding Reference

*Engineering notes for AeroPulse. Reverse‑engineered for interoperability from the community
reference (github.com/daedalus/gdl39), the Garmin **FltPlan Go** Android APK, and live captures
against a real GDL 39 3D. Not endorsed or supported by Garmin.*

Last verified: 2026‑12‑05 against **GDL 39 3D**, System Software **4.81**, serial **3930203707**.
**The full Connext chain is reverse‑engineered and working with no Garmin library and no CPU emulation:**
a pure‑Python client (`tools/gdl39/pyconnext.py`) authenticates with MD5 and streams 5 Hz attitude,
pressure and GPS indefinitely over RFCOMM (§10). **Key iOS finding: iAP carries the app layer with NO
transport/ARQ wrapper** — the RFCOMM `C0`/SYNC layer does not apply over iAP (§10.2, §10.13, §11.4); the
Swift client reproduces the same app‑layer dialogue, with iOS end‑to‑end streaming in on‑device test.
§10 is written as a standalone spec — with the secrets in §10.1 and the byte templates in §10.6 you can
reimplement a working client without repeating the reverse‑engineering.

---

## 1. The two channels

The GDL 39 3D speaks **two completely different protocols** depending on how you reach it:

| | **Legacy ("Garmin binary")** | **Connext** |
|---|---|---|
| Transport | Classic Bluetooth **SPP / RFCOMM** (a serial COM port) | Garmin **iAP / External Accessory** protocol `com.garmin.connext`, or a BLE/Wi‑Fi service |
| Framing | DLE/ETX stuffed frames (this document) | Framed transport (`cxp_t_*`) with its own packet layer |
| Security | Reduced‑round **Blowfish** challenge/response | **Third‑party apps: app‑layer MD5** challenge/response + embedded license blob, data **in clear** (§10). First‑party pairing path also has ECDH P‑256 + passkey + AES, but it is **not required** to read data (§10.14). |
| Data | GPS, traffic, FIS‑B weather, device identity | Everything above **plus attitude/AHRS** (pitch/roll/heading/turn/accel), 185+ message types |
| Who can use it | Anything that can open the SPP serial port (Windows, Linux, ESP32) | iPhone/iPad apps (Garmin Pilot, FltPlan Go) via MFi; also any RFCOMM client (dev) |

**This document covers both channels:** the legacy channel (§2–§9, implemented in `GDL39Protocol.swift`)
and the Connext channel (§10, implemented in `ConnextProtocol.swift` / `ConnextClient.swift`).

> **Important platform note.** On **iOS**, this GDL 39 3D exposes **only** `com.garmin.connext`
> to third‑party apps. iOS does not give apps raw Bluetooth SPP access, so the legacy channel
> below **is not reachable from an iPhone** for this unit. The legacy protocol is reachable from
> Windows/Linux/WSL (via a Bluetooth SPP COM port) and from older setups that advertised the
> `com.garmin.gdl39_a…d` accessory protocols. Getting GPS/traffic/**attitude** onto the iPhone for
> this unit therefore requires **Connext** (§10) — which we now implement natively in Swift: the
> device authenticates a licensed host with MD5 and streams sensor data unencrypted, so no ECDH/AES
> pairing is needed on this path.

---

## 2. Physical transport & framing

### 2.1 Link
Legacy data rides a Bluetooth **Serial Port Profile (SPP, RFCOMM channel 1)** link. On Windows it
appears as an outgoing COM port (e.g. `COM5`, Garmin Bluetooth VID `0x0087`). Baud is nominal
(115200) — it's a virtual serial port, so the rate is cosmetic.

### 2.2 Frame structure
Every message is wrapped in a **DLE/ETX** frame with byte‑stuffing:

```
DLE  <body…>  DLE ETX
DLE = 0x10   ETX = 0x03
```

- Any `0x10` **inside the body** is doubled (`0x10 0x10`) so it isn't mistaken for a frame marker.
  The decoder collapses `0x10 0x10` back to a single `0x10`.
- A lone `DLE` followed by a non‑`ETX`, non‑`DLE` byte means the sender lost sync and a new frame
  is starting — resync there.

### 2.3 Body layout

```
id | len | [len_hi] | [ext_lo ext_hi] | payload… | checksum
```

| Field | Size | Notes |
|---|---|---|
| `id` | 1 byte | Message id. `id == 0` means "extended", and the real type is in `ext`. |
| `len` | 1 or 2 bytes | Number of bytes after the length field up to (not including) the checksum. 2 bytes once the "big length" mode is negotiated (§7). For `id == 0`, `len` **includes** the 2 ext bytes. |
| `ext` | 2 bytes, little‑endian | Present only when `id == 0`. The extended message number. |
| `payload` | `len − (id==0 ? 2 : 0)` | |
| `checksum` | 1 byte | `(256 − (sum of all preceding body bytes mod 256)) mod 256` — i.e. the body bytes plus the checksum sum to 0 mod 256. |

A packet is identified by a **key**: `"<id>_"` normally, or `"0_<ext>"` when `id == 0`
(e.g. `255_`, `0_307`).

### 2.4 Two length widths (L8 / L16)
Frames start with **1‑byte** lengths. During setup the host asks the device to switch to **2‑byte**
lengths so larger file chunks can be sent (§7). The device starts using 2‑byte lengths for its own
packets *before* the host flips the flag, so a robust decoder tries the expected width first and
falls back to the other width if the frame isn't self‑consistent (declared length must exactly
account for the bytes between header and checksum). AeroPulse's `Decoder.parse` does exactly this.

---

## 3. Message type reference (legacy)

Short ids:

| Key | Direction | Meaning |
|---|---|---|
| `10_` | both | **Wake** / link keep‑alive. Device sends `B2 00` (`B2` = 178) ~1 Hz until answered. |
| `6_` | both | **ACK**. Payload = `[id, 0]` for short ids, `[0,0,ext_lo,ext_hi]` for extended. |
| `249_` | both | **Inquiry**. Device asks who you are; host also sends it to ask the device. |
| `255_` | both | **Identity**. Shorts (4 bytes) + NUL‑separated ASCII strings. |
| `253_` | device→host | Status/heartbeat (`50 00 00 4C 01 00 41 0A 00 41 96 03 44 96 03` observed; fields not fully decoded). |
| `21_` | device→host | Link‑level status seen pre‑handshake (`0A 00`, `BB 00`, …). Not application data. |

Extended ids (`id == 0`):

| Key | Direction | Meaning |
|---|---|---|
| `0_32` | both | Capability/handshake step. Host replies with `0_33`. |
| `0_33` | both | Integer device id (serial). Device payload is the 4‑byte serial, LE. Host sends a dummy (`DE AD BE EF`). |
| `0_34` | both | **Blowfish challenge/response** (§6). 8‑byte signature. |
| `0_305` | device→host | Auth nonce used in the Blowfish key (`00 00 77 01 00 00` observed). |
| `0_306` | host→device | Enable GPS NMEA: `[rate, sentences]`. rate = 1 or 5 (Hz); sentences bitmask (bit0 GPGGA, bit1 GPRMC, bit2 GPGSA). `01 03` = 1 Hz, GPGGA+GPRMC. |
| `0_307` | device→host | **GPS NMEA** sentence(s) as ASCII. |
| `0_309` | both | Enable/ack flag (`01`). |
| `0_96` | device→host | Periodic ~5 s one‑byte status (`00`), meaning unknown. |
| `0_16` / `0_17` | both | Packet‑size negotiation request/ack (§7). |
| `0_1` | device→host | **File header** (transfer start). |
| `0_2` | device→host | **File data** chunk. |
| `0_3` | device→host | **File abort** (device gave up on a transfer). |
| `0_8` | host→device | File ack (header ack `01 …`, data ack `02 …`). |

---

## 4. The handshake, step by step

This is the exact sequence AeroPulse runs (stages 0→20) and the Python tool reproduces. Verified
end to end against the live unit.

```
stage 0  (wake)
  device → 10 : B2 00                      (every ~1 s)
  host   → 10 : B2 00                       ← mirror it
  host   → 249                              ← inquiry
         (if the device is quiet / mid-session and never sends the wake, the host sends
          10/B2 00 + 249 on its own after ~2 s — see "proactive wake" below)

stage 1  (identify)
  device → 255 : <shorts><firmware strings>
  host   → 0_32
  host   → file request /RAM/TRAFFIC_STATE  (needed for the auth key, below)

stage 2/3 (authenticate)   needs: 249 seen, 0_32 seen, 0_305 seen, first TRAFFIC_STATE decoded
  device → 0_305 : <nonce>
  device → 0_33  : <serial>
  host   → 0_34  : <8-byte Blowfish signature>     (§6)

stage 4
  device → 0_34  : <device's signature>     → authenticated

stage 10 (packet size)
  host   → 0_16  : 00 08                     (ask for 0x0800 = 2048-byte packets)
  device → 0_17  : 00 08
  host   → raw   : 10 0A 02 00 3A 00 BA 10 03   (finalize, sent pre-formatted)

stage 11
  host resends the finalize raw frame until it sees ≥4 ACKs in the new 2-byte-length format,
  then flips to L16 ("big length").

stage 20 (running)
  host   → 0_309 : 01
  host   → 0_306 : 01 03                     (1 Hz, GPGGA + GPRMC)
  host   → file request /RAM/TRAFFIC_STATE   (repeat every ~3 s)
  … GPS (0_307), traffic & weather files stream in.
```

Side exchanges handled throughout:
- On **`249`** from the device → host replies **`255`** with its own identity
  (`42 00 13 00 "Abcdef Ghijk" 00`).
- On **`0_32`** → host replies **`0_33`** = `DE AD BE EF`.
- Every packet in the **ack set** (`255, 10, 253, 249, 0_305, 0_32, 0_33, 0_34, 0_309`) is ACKed
  with a `6` packet.

**Proactive wake (robustness).** A GDL 39 that is powered on but was left mid‑session from a prior
connection may *not* emit the `10/B2 00` wake on a fresh link — it sits quiet or emits only `21_`
link frames. A purely reactive client then stalls at stage 0 forever. The fix (verified live) is:
if nothing has moved us off stage 0 within ~2 s, send the `10/B2 00` wake and the `249` inquiry
ourselves. The device answers with `255` immediately and the rest of the handshake follows.

---

## 5. Identity (`255`) — firmware & serial

Device `255` payload:

```
3F 05 E1 01 | "GDL39 3D System Software 4.81\0" "GDL39 ATmega Software 232\0" "MT3329 Software 2.70\0"
└─ shorts ─┘  └──────────────────── NUL-separated ASCII strings ─────────────────────────────────┘
```

- Bytes `[0:2]` and `[2:4]` are little‑endian shorts used as part of the Blowfish key (§6).
- The text is the firmware banner: system software, the ATmega co‑processor, and the MT3329
  (MediaTek) GPS firmware.

The **serial / unit id** arrives separately in `0_33` as a 4‑byte little‑endian integer
(`3B 26 42 EA` → `3930203707`).

---

## 6. Blowfish authentication

Garmin "proves" the app is authorised with a reduced‑round Blowfish challenge/response. The Android
app's class names confirm the design: `com.digcy.gdl39.auth.CipherBlowfish`,
`CipherClientPublicKey`, `CipherServerPublicKey`, `AuthenticationCrypt`.

### 6.1 Reduced‑round Blowfish
Standard Blowfish with the round count reduced:
- The key schedule runs for `rounds + 2` P‑array entries (16 or 11 rounds) instead of 18.
- Everything else (the F function, 4 S‑boxes, the P/S‑box initialisation from π) is standard.
- Sanity vectors still match standard Blowfish at 16 rounds:
  key `00·8`, plaintext `00·8` → `4E F9 97 45 61 98 DD 78`.

### 6.2 The response (`0_34`)
Three inputs are gathered during the handshake:
- `remoteVersion` — the device `255` payload.
- `dt` — the first ≥30 bytes of the decompressed `/RAM/TRAFFIC_STATE` file (it carries the device's
  current date/time, which seeds the key).
- `remoteID` — the `0_33` serial.
- `p305` — the `0_305` nonce.

**Step 1 — build the 16‑byte key `base`:**

```
base = remoteVersion[2:4]                         # identity short
     + [ dt[24], dt[25], dt[22], dt[23], dt[26], dt[28] ]   # year lo/hi, month, day, hour, minute
     + remoteID[0:4]                              # serial
     + remoteVersion[0:2]                         # identity short
     + p305[2:4]                                  # nonce short
```

Verified live: this produced `E1 01 EA 07 0C 04 15 21 3B 26 42 EA 3F 05 77 01`
(= identity `E1 01`, 2026‑12‑04 21:33, serial `3B 26 42 EA`, identity `3F 05`, nonce `77 01`).

**Step 2 — derive a second key from the identity text:**

```
text = "Abcdef Ghijk" padded to 56 bytes with 0xA5 (165)
bf   = ReducedBlowfish(base, rounds=16)
for each 8-byte block of text:
    cipher += reverse( bf.encrypt( reverse(block) ) )     # 56 bytes total
```

**Step 3 — encrypt the fixed KEY1 with the derived key:**

```
bf2  = ReducedBlowfish(cipher, rounds=11)
KEY1 = [90, 107, 15, 126, 0xCB, 50, 85, 0xAA]
response = reverse( bf2.encrypt( reverse(KEY1) ) )        # the 8 bytes sent in 0_34
```

Note the recurring **reverse → encrypt → reverse** idiom (big/little‑endian block handling).

---

## 7. Packet‑size negotiation

Default frames use 1‑byte lengths (max ~255‑byte payloads). To transfer files efficiently the host:
1. Sends `0_16 = 00 08` (request 0x0800 = 2048‑byte packets).
2. Device replies `0_17 = 00 08`.
3. Host sends the pre‑formatted raw finalize frame `10 0A 02 00 3A 00 BA 10 03` and keeps resending
   it until it has seen ≥4 ACKs arriving in the **new 2‑byte‑length** format.
4. Host flips to L16 for all subsequent frames.

---

## 8. File transfer

Weather, traffic, and the ground‑station log are pulled as **files** from the device's `/RAM/`
filesystem.

**Request** (`0_0`, i.e. `id=0 ext=0`):
```
00 00 CE 02 00 00 <type> 00 00 00 00 00 00 00  "/RAM/PATH"
```

**Header** (`0_1`):
```
offset 2..5  : file size (uint32 LE)
offset 14    : file type
offset 16    : transfer handle (1 byte, wraps)
```
Host acks with `0_8 = 01 00 <handle> 00 00 00 00 00`. A size of 0 means the file isn't available.

**Data** (`0_2`):
```
offset 0     : handle
offset 1     : 0
offset 2..5  : position (uint32 LE)
offset 6..   : payload bytes
```
Host acks each chunk with `0_8 = 02 00 <first 6 bytes of the data message>`. The device **retransmits**
headers and chunks if it doesn't see the ack; dedupe by `(handle, position)` and don't restart a
transfer that just finished (handles are only 1 byte and reused quickly — treat as duplicate only
within ~15 s).

**Abort** (`0_3`): device gave up; free the request so the periodic loop re‑asks.

**Decompression:** completed file bodies are **zlib** streams (`78 5E …`). Inflate before decoding.

File types:

| Type | Path | Contents |
|---|---|---|
| 21 | `/RAM/TRAFFIC_STATE` | Ownship + traffic targets (§9.2) |
| 20 | `/RAM/GROUND_STATION_LOG` | ADS‑B ground stations received (§9.3) |
| 7 | `/RAM/METAR` | METARs (segmented FIS‑B, §9.4) |
| 11 | `/RAM/TAF` | TAFs |
| 10 | `/RAM/PIREP` | PIREPs |
| 5 | `/RAM/AIRMET` | AIRMETs |
| 6 | `/RAM/SIGMET` | SIGMETs |
| 9 | `/RAM/NOTAM` | NOTAMs / TFRs |
| 4 | `/RAM/W_T_ALOFT` | Winds aloft |
| — | `/RAM/REG_NEXRAD`, `/RAM/CONUS_NEXRAD`, `/RAM/SUA`, `/RAM/GRPH_METAR` | Other FIS‑B products |

---

## 9. Data decoding

All multi‑byte values are **little‑endian**. Lat/lon in the binary files are **radians**
(× 180/π → degrees). Strings are fixed‑width ASCII, NUL/space padded.

### 9.1 GPS — NMEA (`0_307`)
Standard NMEA 0183 sentences as ASCII. With `0_306 = 01 03` you get **GPGGA** and **GPRMC** at 1 Hz.

Example (live):
```
$GPGGA,213742.20,4305.903268,N,07349.446388,W,1,06,01.4,00150.9,M,0033.3,M,,*48
$GPRMC,213741.20,A,4305.903473,N,07349.445979,W,0000.6,089.3,041226,013.9,W,A*0A
```
GPGGA → UTC time, lat, lon, fix quality, satellites, HDOP, MSL altitude (m), geoid separation (m).
GPRMC → status (A/V), ground speed (kt), course (°T), date (ddmmyy), magnetic variation.

### 9.2 Traffic — `/RAM/TRAFFIC_STATE` (type 21)
After inflate: a 30‑byte header (date/time + flags), then **ownship**, a **uint32 target count**,
then that many **target** records.

**Header time** (offsets into the file):
```
[22] month  [23] day  [24:26] year(uint16)  [26:28] hour(uint16)  [28] min  [29] sec
```

**Ownship** (starts at offset 30):
| Field | Type |
|---|---|
| latitude | f64 (radians) |
| longitude | f64 (radians) |
| ground speed | f32 (kt) |
| track | f32 (°) |
| heading | f32 (°) — 0 when no magnetometer heading (e.g. stationary) |
| pressure altitude | f32 (ft) |
| geometric altitude | f32 (ft) |
| aircraft length, width, HFOM, crab | 4 × f32 (skip) |
| address | u32 |
| (unknown) | u8 |
| callsign | 8‑byte ASCII |
| flight id | 8‑byte ASCII (skip) |
| (pad) | u8,u8,u8,u32,u8,u8 |

**Target count:** u32.

**Each target** (fields AeroPulse extracts; many more exist — see the byte map at the end):
| Field | Type |
|---|---|
| id | u32 |
| address (ICAO, hex) | u32 |
| (reserved, link type, reserved, airborne) | u8 × 4 |
| state age | f32 |
| (id age, caps, prio, pad) | skip 4+3+2+1 |
| latitude, longitude | f64, f64 (radians) |
| (closure) | skip 4 |
| pressure alt, geometric alt, relative alt | 3 × f32 (ft) |
| (relative direction) | skip 4 |
| track, distance (NM) | f32, f32 |
| (relative bearing) | skip 4 |
| ground speed (kt) | f32 |
| (EW/NS speed) | skip 8 |
| vertical speed (fpm) | f32 |
| (rel speed/deg, CPA nm/sec) | skip 16 |
| (rel‑alt src … VV dir) | skip 5 |
| alert, emitter category | u8, u8 |
| (emergency prio … correlation) | skip 4 |
| is‑TIS‑B | u8 |
| (ac len/width) | skip 8 |
| callsign | 8‑byte ASCII |
| (flight id, valid flags) | skip 8 + 4 |

### 9.3 Ground stations — `/RAM/GROUND_STATION_LOG` (type 20)
After inflate: byte 1 = **count of stations**; then per station (from byte 6): site id (4), lat
(f64 radians), lon (f64 radians), count (4), different count (4). AeroPulse currently reports only
the count.

### 9.4 FIS‑B weather (segmented)
Weather files share a segmented container:
```
int32  decoded size
int32  number of segments
for each segment: int32 offset, int32 length
```
Segment 0 is metadata; segments > 0 are each independently zlib‑compressed and grouped by type
(e.g. NOTAMs may have one segment for locations, one for geometry, one for text). AeroPulse inflates
each segment and extracts readable ASCII runs; full structured decoding of each product is future
work.

---


## 10. The Connext channel

Connext is Garmin's modern protocol and the **only** channel iOS exposes for this unit (§11). It is the
path required to get **attitude / AHRS (pitch, roll, heading, turn rate, body accelerations)**, which the
legacy channel does not carry, **plus** GPS, pressure altitude, ADS‑B traffic and FIS‑B weather.

> **Headline result — verified live, fully reproducible.** A third‑party app does **not** need Garmin's
> ECDH bonding, the 6‑digit passkey, or an AES session to read this GDL 39 3D over Connext. The device
> authenticates a *licensed host app* with a simple **app‑layer MD5 challenge/response** keyed by a
> credential embedded in Garmin's FltPlan Go, then streams **sensor data in clear text** (plain
> little‑endian structures — no encryption, no compression). We drove the full chain against the real unit
> with **no native Garmin library and no CPU emulation** — a ~350‑line pure‑Python client
> (`tools/gdl39/pyconnext.py`) authenticates and streams 5 Hz attitude, pressure and GPS indefinitely over
> Bluetooth RFCOMM. The same app‑layer dialogue is reimplemented in Swift for iOS (`ConnextClient.swift`).

This section is written to be **self‑contained**: with the three secrets in §10.1 and the byte templates in
§10.6, you can reimplement a working client from scratch without repeating any reverse‑engineering. The
heavy ECDH/AES/passkey machinery in `libDCI_CONNEXT.so` is Garmin's *first‑party* Garmin‑Pilot pairing path
and is **not** on the path used here (§10.14).

### 10.1 What you need — crypto & secrets

| Requirement | Detail |
|---|---|
| **Crypto** | **MD5 only.** `AUTH_RESPONSE = MD5( token ‖ challenge )`. No ECDH, no AES, no HKDF, no zlib on the sensor messages. |
| **Secret 1 — token** | 48‑byte auth token (the MD5 key). The licensed‑host identity from FltPlan Go. |
| **Secret 2 — E / "GRM_SALT" blob** | 694‑byte licensing blob presented to the device during auth (sent as app message `cxpId = 0x0001`, type `0x0c`). Begins with the ASCII `GRM_SALT`. |
| **Secret 3 — userId** | `1` (the user/key index advertised in the auth handshake). |

Both binary secrets were recovered offline from the **public FltPlan Go APK** (`libDCI_CONNEXT.so` is
unencrypted and still carries ~1200 symbols; the blobs are Google‑LVL‑obfuscated `ConnextA` resources,
de‑obfuscated offline — see `GDL39-Bonding-ECDH-notes.md`). They are **not personal secrets**: they
identify "a licensed Connext host application" to the receiver, the same for every install. In this repo
they live in `Sources/ConnextCredential.swift` (Swift) and `tools/gdl39/auth.json` (Python), intentionally
kept in‑repo so the client is reproducible. The MD5 relationship was confirmed byte‑for‑byte on the wire;
the CI selftest vector is in `tools/selftest/main.swift`.

### 10.2 Two layers, and which transport carries them

Connext has **two independent layers**. Keeping them separate is the key to understanding the protocol:

1. **Transport layer** (`cxp_t_*`, §10.3) — a reliable, ordered, sequence‑numbered packet layer with its
   own framing, checksums and stop‑and‑wait ARQ. **This exists only on RFCOMM/SPP** (and BLE/Wi‑Fi).
2. **Application layer** (§10.4) — the `hello → advertise → provision → auth → requests → stream` dialogue
   and all sensor messages. This is **transport‑independent** and is where every interesting behaviour
   lives (auth, provisioning, the receive‑confirm, decode).

| | RFCOMM / SPP (dev: WSL, Windows, ESP32) | **iOS iAP** (`com.garmin.connext`) |
|---|---|---|
| Transport layer (§10.3) | **Yes** — `C0`‑framed SYNC/DATA, seq/ack, retransmit | **No** — none at all |
| Application records (§10.4) | Yes, carried inside DATA payloads | **Yes, sent bare** on the EA stream |

**On iOS the transport layer does not exist.** iAP's External Accessory stream is already reliable and
ordered, so the device speaks the application layer *directly*: bare app records with **no `C0`, no SYNC,
no seq/ack**. Verified live — the GDL 39 3D's first reply to a freshly opened iAP session was the bare app
record `01 0f 00 02 00000000 00 00 00 00 00 01 14` (its hello) with no leading `C0`. So **§10.3 applies to
RFCOMM only**; everything from §10.4 onward applies to **both** transports (iOS just drops the wrapper).
See §10.13 for the one iAP‑specific wrinkle.

### 10.3 Transport layer (RFCOMM only) — framing, checksums, stop‑and‑wait ARQ

Every transport frame on the wire:

```
C0 | 01 | len16 LE | type | flags | seq | hdrCk | payload… | ck
└───────── 7-byte header ─────────┘        │                 └ payload checksum (over payload only)
                                        header checksum (over the 7 header bytes C0 01 lenLo lenHi type flags seq)
```

- `C0 01` — constant start marker.
- `len16` — total frame length (LE), **including** the leading `C0` and the trailing `ck`
  (= `8 + len(payload) + 1`).
- `type` — **0x03 = SYNC**, **0x02 = DATA/ACK**.
- `flags` — **cumulative ACK**: the next `seq` the sender expects *from the peer*. Everything below it is
  acknowledged.
- `seq` — this frame's sequence number. SYNC is `seq = 0`; DATA frames start at `seq = 1` and increment per
  **payload‑bearing** frame, independently on each side.
- `hdrCk = (256 − Σ header[0..6]) & 0xFF` — two's‑complement checksum of the 7 header bytes.
- `ck = (256 − Σ payload) & 0xFF` — two's‑complement checksum of the payload.

Reference encoder (identical in Python and Swift):

```python
def cksum(bs):          return (256 - (sum(bs) & 0xFF)) & 0xFF
def enc_frame(ftype, flags, seq, payload):
    total = 8 + len(payload) + 1
    hdr   = [0xC0, 0x01, total & 0xFF, (total >> 8) & 0xFF, ftype, flags, seq]
    hdr.append(cksum(hdr))
    return bytes(hdr) + bytes(payload) + bytes([cksum(payload)])
```

**SYNC.** Resets sequence state and negotiates session params. The device broadcasts SYNC ~1 Hz while idle
(the transport analogue of the legacy `10/178` wake) and stops once the client answers.
- Host SYNC payload: `01 03 01 00 04 | DC 05 (MTU 1500) | 96 00 (window 150) | 00 | <ms16 LE> | 00 00`,
  sent as `enc_frame(type=0x03, flags=1, seq=0, …)`.
- Device SYNC payload begins `40 02 01 00 04 10 27 FF FF …` (`10 27` = `timeout_retry` 10000 ms).

> **Two SYNC behaviours — both want the first hello at `flags = 2`.** The device either (a) sends SYNC
> `seq = 1` directly, or (b) sends SYNC `seq = 0` **then an empty DATA `seq = 1`**. Track
> `rxExpected = deviceSeq + 1` and **only send the hello once `rxExpected ≥ 2`**. Hard‑coding
> `rxExpected = 1` sends the hello with `flags = 1`, and on path (b) the device loops on SYNC forever.
> (This was a real bug; see `pyconnext.py` `_handle`.)

**ARQ is stop‑and‑wait (one outstanding frame).** Each side increments its own `seq` per payload frame;
empty DATA frames (payload len 0) are pure ACKs carrying only an updated `flags`. A sender retransmits an
unacked frame (~10 s) until the peer's `flags` moves past its `seq`. **Re‑ACK duplicates:** if the device
retransmits its last frame (`seq < rxExpected`), send an empty ACK so its cumulative ack advances —
otherwise it can stall or re‑SYNC (e.g. it retransmits `seq = 2` a few times before releasing the auth
challenge).

> ⚠️ **The transport ACK is not the whole story.** During *streaming* the device also waits for an
> **application‑layer** receive‑confirm (§10.7) before sending the next sensor frame. An empty transport
> ACK alone makes the stream stall after exactly one frame. This is the single most important streaming
> detail and applies to **both** transports.

### 10.4 Application layer — record framing

Inside a DATA payload (RFCOMM) or directly on the EA stream (iAP), one or more **app records** are
concatenated:

```
01 | len16 LE | type | cxpId32 LE | body…
│    │          │      └ message id (CxpId, §10.9)
│    │          └ 0x0c = data message, 0x02 = control/request message
│    └ total record length (incl. this 8-byte header) = 8 + len(body)
└ record start marker
```

```python
def enc_app(mtype, cxp, body):
    total = 8 + len(body)
    return bytes([0x01, total & 0xFF, (total >> 8) & 0xFF, mtype,
                  cxp & 0xFF, (cxp >> 8) & 0xFF, (cxp >> 16) & 0xFF, (cxp >> 24) & 0xFF]) + bytes(body)
```

Split an incoming payload by walking `len16`. On RFCOMM several records often pack into one DATA frame
(e.g. the device's hello echo + directory arrive together). On iAP they arrive as a byte stream — buffer
and split on `len16` exactly the same way.

### 10.5 The connection sequence (verified live, end‑to‑end)

The whole handshake is **driven reactively off received content**, not off a fixed script — that is what
makes one client tolerant of both the device's retransmits and its two auth orderings (§10.5.1). Below is
the live flow on fw 4.81 (the `seq` column is RFCOMM; **on iAP delete the SYNC/seq/ack rows** and exchange
the app records bare):

```
TX  SYNC             seq0 flags1   01 03 01 00 04 dc 05 96 00 <ms> 00 00         open transport
RX  SYNC (+empty)    seq0/seq1     40 02 01 00 04 10 27 ff ff …                  device params; SYNC stops
TX  DATA hello       seq1          app 02/cxp0   00 00 00 00 00 01 14
RX  DATA             seq2          app 02/cxp0 (hello echo) + app 0c/cxp0  …04 00 00 00 02 00 00 00
                                                    └ directory: "I want auth user 2"
TX  DATA advertise   seq2          app 02/cxp0 (…01 13…) + app 0c/cxp0  02 01 00 00 03 00 00 00 01 00 00 00
                                                    └ advertise: auth user 1, response id 3
RX  DATA auth-adv    seq3          app 02/cxp0   00 03 … 00 01 …     ← this fw advertises auth but withholds
                                                                      the challenge and loops (§10.5.1)
TX  DATA provision   seq3          app 02/cxp0  04 00 00 00 00
                                 + app 0c/cxp0  <directory echo, §10.6>
                                 + app 0c/cxp0001  <694-byte GRM_SALT E blob>     ← provision FIRST to unlock
RX  DATA challenge    seq4          app 0c/cxp0002  <16-byte nonce>
TX  DATA auth-resp    seq4          app 0c/cxp0003  01 00 00 00 | MD5(token‖nonce)[16] | 78×16
RX  DATA directory    seq5          app 0c/cxp0004 (auth OK) + big app 0c/cxp0 capability list
TX  DATA requests     seq5          app 02/cxp0  01 | <subscription blob, §10.6>
RX  DATA stream       …            app 0c/cxp2100 attitude, 0c/cxp2200 pressure, 0c/cxp200x GPS … (5 Hz)
TX  DATA confirm      (per frame)   app 02/cxp0  04 <cxpId32 LE> per id received   ← REQUIRED (§10.7)
```

#### 10.5.1 Two firmware orderings — provision can come **before** the challenge

There are two orderings in the wild, and a content‑keyed client handles both:

- **Challenge‑first** (older capture / emulator): after the host's advertise, the device immediately sends
  the `cxp0002` challenge; the host answers MD5, the device returns `cxp0004` + directory, *then* the host
  provisions and requests.
- **Provision‑first** (live GDL 39 3D, fw 4.81): after the advertise the device sends its auth
  advertisement (`app 02/cxp0`, body starting `00 03`) **without** a `cxp0002` challenge and loops forever.
  The unlock is to send the host's **provisioning up front** — the directory echo + the `cxp0001`
  `GRM_SALT` E‑blob — *before* auth. The device then issues the `cxp0002` challenge; the host answers MD5;
  the device returns `cxp0004` + directory.

**Rule that covers both:** send the MD5 response whenever a `cxp0002` challenge is seen; **if** auth is
advertised (`type 0x02`, `cxp0`, body starts `00 03`) *without* a challenge in the same batch, provision
first to unlock it. **Do not provision twice** — after `cxp0004`, if you already provisioned early, go
straight to requests. A duplicate provision desyncs the device: it stops acking and the requests frame
never goes out (the stream never starts). This is exactly the logic in `pyconnext.py._process` and
`ConnextClient.process`.

### 10.6 Host → device byte templates (copy‑paste reference)

Everything the host ever sends. Each is one app record `enc_app(type, cxpId, body)` (§10.4); several may be
concatenated into one transport DATA frame on RFCOMM. Bytes are verified on the wire.

| Step | `type` | `cxpId` | `body` (hex) |
|---|---|---|---|
| **hello** | `0x02` | `0` | `00 00 00 00 00 01 14` |
| **advertise** (record 1) | `0x02` | `0` | `04 00 00 00 00 00 04 00 00 00 01 13 00 02 00 00 00 01 13` |
| **advertise** (record 2) | `0x0c` | `0` | `00 00 00 00 02 01 00 00 03 00 00 00 01 00 00 00` |
| **provision** (marker) | `0x02` | `0` | `04 00 00 00 00` |
| **provision** (directory echo) | `0x0c` | `0` | `00 00 00 00 02 01 00 00  00 10 00 00  00 20 00 00  02 20 00 00  00 21 00 00  00 22 00 00  00 30 00 00  10 30 00 00  03 00 00 00  01 00 00 00` |
| **provision** (E‑blob) | `0x0c` | `0x0001` | the 694‑byte `GRM_SALT` blob (§10.1) |
| **auth‑response** | `0x0c` | `0x0003` | `01 00 00 00` ‖ `MD5(token[48] ‖ challenge[16])` (16 B) ‖ `0x78 × 16` |
| **requests** (subscribe) | `0x02` | `0` | `01 00 10 00 00 00 00 20 00 00 01 00 00 02 20 00 00 01 00 00 00 21 00 00 01 00 00 00 22 00 00 01 00 01 00 30 00 00 01 10 30 00 00` |
| **receive‑confirm** | `0x02` | `0` | `04 <cxpId32 LE>` repeated, one per id received this frame (§10.7) |

Notes:
- **advertise** declares the host (licensed *auth user 1*, *response id 3*). Send it only in response to
  the device's directory (`type 0x0c`, `cxp0`), never on the hello echo — firing early desyncs RFCOMM.
- The **directory echo** lists the stream ids the host accepts (little‑endian 16‑bit ids: `0x1000` product,
  `0x2000` GPGGA, `0x2002` GPRMC, `0x2100` attitude, `0x2200` pressure, `0x3000` traffic, `0x3010` FIS‑B)
  followed by `03 00 00 00 01 00 00 00` (user 1, response id 3).
- The **requests** blob subscribes product + GPS + attitude + pressure + traffic. It is an opaque TLV that
  was not fully field‑decoded, but **this exact blob is verified to start the stream** — copy it verbatim.
  (`mode` codes elsewhere in the protocol: `0 = off`, `1 = periodic`, `2 = on request`, `3 = continuous`.)
- The **auth‑response** trailing sixteen `0x78` bytes are fixed padding observed on the wire.

### 10.7 The receive‑confirm — the key to a flowing stream

**The GDL 39 is stop‑and‑wait at the application layer during streaming.** After it sends one or more
sensor records, it waits for an app‑layer acknowledgement that lists the ids it just sent, and will **not**
send the next frame until it arrives. An empty transport ACK (RFCOMM) or simply reading the bytes (iAP) is
**not** enough — without the confirm the stream stalls after exactly one frame.

For every batch of data records received (any record with `cxpId ≥ 0x1000`), reply with one app record:

```
type = 0x02,  cxpId = 0,  body = for each received id:  04 <cxpId32 LE>
```

e.g. after an attitude (`0x2100`) + pressure (`0x2200`) frame the confirm body is
`04 00 21 00 00  04 00 22 00 00`. On RFCOMM this confirm *is* the next DATA frame, so it also serves as the
transport ACK (don't also send an empty ACK). On iAP just write the bare record. This single behaviour is
why the earlier iOS build saw one attitude value and then nothing.

### 10.8 Authentication summary (`CXP_ID_AUTH_*`)

```
authUser      cxpId 0x0001   host advertises the licensed user id (1) and presents the GRM_SALT E blob
authChallenge cxpId 0x0002   device → host: 16-byte random nonce
authResponse  cxpId 0x0003   host → device: 01 00 00 00 | MD5(token[48] ‖ challenge[16]) | 0x78 × 16
```

`AUTH_RESPONSE = MD5(token ‖ challenge)` over the 48‑byte token concatenated with the 16‑byte challenge.
Once accepted (`cxp0004`), the device sends its capability directory and honors stream requests. There is
no session key — subsequent traffic is plaintext.

### 10.9 Stream catalog — what data is available (`CxpId` dictionary)

Message ids are 32‑bit. (`libDCI_CONNEXT.so` enumerates **185+** `CXP_ID_*` ids; the ones relevant to a
GDL 39 3D and implemented/known here:)

| CxpId | Name | Payload | Status |
|---|---|---|---|
| `0x0001` | AUTH_USER | license user + GRM_SALT blob | used in auth |
| `0x0002` | AUTH_CHALLENGE | 16‑byte nonce | used in auth |
| `0x0003` | AUTH_RESPONSE | MD5 digest | used in auth |
| `0x1000` | PRODUCT_DATA | device product/ident | requestable |
| `0x2000` | GPS **GPGGA** (1 Hz) | NMEA‑derived position/fix | GPS |
| `0x2002` | GPS **GPRMC** (1 Hz) | NMEA‑derived speed/track/date | GPS |
| `0x2004` | GPS **GPGSA** (1 Hz) | satellites / DOP | GPS |
| `0x2010` | GPS **PVT** | binary position/velocity/time | GPS |
| `0x2100` | **ATTITUDE_OUT_5HZ** | AHRS, 16 bytes (§10.10) | **decoded** |
| `0x2101` | **ATTITUDE_OUT_10HZ** | AHRS, 16 bytes (§10.10) | **decoded** |
| `0x2110` | ATTITUDE_SOURCE | AHRS source/health | known |
| `0x2200` | **PRESSURE_ALT** | float32 LE, feet (§10.11) | **decoded** |
| `0x2201` | BARO | barometric setting / pressure | known |
| `0x3000` | **ADS‑B TRAFFIC** (filtered) | traffic targets | known |
| `0x3001` | ADS‑B TRAFFIC (unfiltered) | all targets | known |
| `0x3010` | **FIS‑B UPLINK** | raw FIS‑B frames → **METARs, TAFs, NOTAMs, AIRMET/SIGMET, PIREP, winds aloft, NEXRAD** | known |

The full FIS‑B weather set arrives over Connext as **FIS‑B uplink frames (`0x3010`)**, the same products
the legacy channel exposes as `/RAM/` files (§8–§9.4); reassemble/decode with the same FIS‑B logic. Traffic
(`0x3000`) and GPS (`0x2000`/`0x2002`) mirror the legacy content. Attitude (`0x2100`/`0x2101`) is
**Connext‑only** — the legacy channel has no AHRS.

### 10.10 Attitude message — `ConnextMessageAHRS` (`0x2100` / `0x2101`), **decoded & verified**

16‑byte body, all little‑endian. Field order and scale factors recovered from the Java
`com.digcy.pilot.connext.messages.*` classes and verified against live frames:

| Off | Field | Type | Decode |
|---|---|---|---|
| 0 | `attiStg` | u8 | AHRS alignment stage |
| 1 | `attiStgCmp` | u8 | alignment % complete (100 = converged) |
| 2 | `stsVal` | u16 | status/validity bitfield (below) |
| 4 | `trkAngHdg` | i16 | heading/track = `× 9.587379924285257e‑05 rad` → deg |
| 6 | `pitch` | i16 | `× 9.587379924285257e‑05 rad` → deg |
| 8 | `roll` | i16 | `× 9.587379924285257e‑05 rad` → deg |
| 10 | `latBdyAcc` | i16 | `× 0.009999999776482582` g |
| 12 | `norBdyAcc` | i16 | `× 0.009999999776482582` g |
| 14 | `trnRte` | i16 | `× 1/1024` °/s |

Scale‑factor provenance: `RADIAN_TO_S16_SCALE_FACTOR` (radians/count), `ACCELERATION_SCALE_FACTOR`
(float `0x3C25EC8A`), `TURN_RATE_SCALE_FACTOR` (float `0x3A800000` = 1/1024).

**Status bits (`stsVal`):** `0x0001 TRACK_VALID`, `0x0002 PITCH_VALID`, `0x0004 ROLL_VALID`,
`0x0008 LAT_ACCEL_VALID`, `0x0010 NOR_ACCEL_VALID`, `0x0020 TURN_RATE_VALID`, `0x0040 HW_FAIL`,
`0x0080 MAG_INVALID`, `0x0100 NO_GPS`, `0x0200 GPS_INVALID`, `0x0400 SOLUTION_COASTING`,
`0x0800 TRUE_TRACK`, `0x1000 MAG_HEADING`.

Verified decode (unit sitting flat, converged): stage 3, 100 %, pitch ≈ 0.22°, roll ≈ 0.07°, heading
≈ 79.53°, turn rate 0, all‑valid — matches the frame byte‑for‑byte (selftest in `main.swift`).

### 10.11 Pressure altitude (`0x2200`), **decoded**

Body = a single **float32 little‑endian in feet**. (Verified: `D6 9F 96 43` → 301.25 ft.) `BARO`
(`0x2201`) carries the barometric setting/pressure (not yet decoded).

### 10.12 GPS / traffic / weather over Connext

- **GPS** (`0x2000`/`0x2002`/`0x2004`): the same position/velocity/track/date the legacy NMEA path provides
  (§9.1); feed into the app's position source exactly like the legacy fix.
- **Traffic** (`0x3000`/`0x3001`): ADS‑B/TIS‑B/ADS‑R targets — same semantics as the legacy
  `/RAM/TRAFFIC_STATE` decode (§9.2). Full source breakdown in **§10.12.3**.
- **Weather** (`0x3010`): FIS‑B uplink frames reassemble into the products in §9.4 (METAR/TAF/etc.). Full
  product‑ID catalog in **§10.12.2**.

AeroPulse currently decodes attitude and pressure from Connext; GPS, traffic and FIS‑B decode reuse the
existing legacy decoders once the corresponding `ConnextMessage*` bodies are mapped (the field layouts
match the legacy binary structures).

#### 10.12.1 Complete GPS catalog (live‑probed, fw 4.81)

The device's capability directory advertises exactly these GPS‑range ids, and nothing else:

| id | content |
|---|---|
| `0x2000` / `0x2001` | **GPGGA** at 1 Hz / 5 Hz (identical sentence, different rate) |
| `0x2002` / `0x2003` | **GPRMC** at 1 Hz / 5 Hz |
| `0x2004` / `0x2005` | **GPGSA** at 1 Hz / 5 Hz |
| `0x2010` | binary **PVT** — returns only a 2‑byte stub (`3f 05`); not usable |

The GPS messages are plain NMEA ASCII (`$GPGGA,…`, `$GPRMC,…`, `$GPGSA,…`). GPGSA gives the
satellites‑used PRN list (up to 12) and PDOP/HDOP/VDOP; GPGGA gives fix quality, satellite count and
HDOP; GPRMC gives UTC date/time, speed and track.

> **There is no GPGSV and no satellite‑status message.** Per‑satellite **azimuth/elevation and SNR are
> not available over Connext**, so a sky‑plot or signal‑strength bar chart (e.g. a Garmin 696 "GPS STATUS"
> page) **cannot** be built — only a fix/DOP/satellites‑used status panel. `tools/gdl39/live_view.py` shows
> exactly this in its GPS STATUS box.

**Subscribing a stream.** The stream‑request message (app type `0x02`, cxp 0) is `01` followed by one
entry per stream: `00 00 <id32 LE> 01` (the trailing `01` = periodic mode). The ids must also appear in
the directory echo sent during provisioning (§10.6). Adding `0x2004` (GPGSA) to both is what makes the
satellites‑used list available (done in `pyconnext.py`).

**Device identity is NOT on Connext.** Firmware, serial and part number are *not* carried by any Connext
message — the capability directory has no product string, `CXP_app_rqst(0x1000/0x1001/0x1003)` returns
nothing (confirmed with Garmin's own library), and Windows exposes only the Bluetooth name + MAC. On iOS
the app gets firmware/serial from the **iAP accessory metadata** (`EAAccessory.firmwareRevision` /
`.serialNumber`), not from Connext. A Connext‑only client (the Python dashboard) therefore cannot show them.

#### 10.12.2 FIS‑B weather product catalog

> **There is no per‑product Connext id.** Despite tables seen "on the internet" that list ids like
> `0x20000010` / `0x200000a0` per product, **those are not real on the GDL 39** — they appear nowhere in
> the device's capability directory, in Garmin's libraries, or on the wire. **Every** FIS‑B weather product
> arrives inside the **single Connext stream `0x3010`** (priority variants `0x3011`–`0x3013`). To get a
> specific product you: (1) subscribe `0x3010`; (2) reassemble the **UAT ground‑uplink APDUs** carried in
> those frames (RTCA DO‑358); (3) read the **11‑bit FIS‑B Product ID** at the start of each APDU
> (`((b0 & 0x1f) << 6) | (b1 >> 2)`); (4) decode by product type. This is the same product set the legacy
> channel exposes as `/RAM/` files (§9.4) — identical decode logic.

The **Product IDs below are UAT/FIS‑B identifiers** (RTCA DO‑358 / FAA SBS), cross‑checked against the
stratux `dump978` decoder (`uat_decode.c`). They are **not** Connext ids. "Decode" = state of our own
decoder (`AeroPulse`/`tools`). **"Seen live" is ✗ for every row** — our unit has only ever been tested
indoors with no FIS‑B ground‑station reception, so while the raw `0x3010` subscription is *accepted* by the
device (§10.5/§10.6), **no actual weather product has yet been received or verified on this hardware.**

**Text / bulletin products** (DLAC‑compressed text inside the APDU):

| Product | FIS‑B Product ID(s) | Our decode | Seen live? |
|---|---|---|---|
| METAR / SPECI | `0`,`20` (legacy text); **`413`** (generic text, current FAA deployment) | best‑effort ASCII | ✗ |
| TAF / TAF.AMD | `1`,`21`; `413` | best‑effort ASCII | ✗ |
| PIREP | `5`,`25`; `413` | best‑effort ASCII | ✗ |
| Winds & Temps Aloft | `7`,`27`; `413` | best‑effort ASCII | ✗ |
| SIGMET | `2`,`22` (text); `12` (aerodrome/airspace) | best‑effort ASCII | ✗ |
| Convective SIGMET | `3`,`23` | best‑effort ASCII | ✗ |
| AIRMET | `4`,`24` (text); `11` (aerodrome/airspace) — *being phased out → G‑AIRMET* | best‑effort ASCII | ✗ |
| AWW (Alert Weather Watch) | `6`,`26` | not decoded | ✗ |
| NOTAM (incl. TFR) + Service Status | `8` | best‑effort ASCII (§9.4) | ✗ |
| SUA (Special Use Airspace) Status | `13` | not decoded | ✗ |
| D‑ATIS | `9` | not decoded | ✗ |
| TWIP (Terminal Wx Info for Pilots) | `10` | not decoded | ✗ |
| Generic Textual Data Product | `402`/`411` (fmt 1), `405`/**`413`** (fmt 2) | `413` = report‑type‑split text | ✗ |

**Graphical products** (binary rasters / symbolic — substantial decode, none implemented):

| Product | FIS‑B Product ID(s) | Our decode | Seen live? |
|---|---|---|---|
| NEXRAD Regional | `63` (global‑block, Type 4 / 8‑level); `55`–`58` | not decoded | ✗ |
| NEXRAD CONUS | `64` (global‑block); `51`–`54` ("national") | not decoded | ✗ |
| Radar Echo / Cloud Tops | `81` (16‑level), `82` (8‑level) | not decoded | ✗ |
| Storm Tops & Velocity | `83` | not decoded | ✗ |
| Lightning | `101` (pixel), `102` (grid element) | not decoded | ✗ |
| AIRMET / SIGMET bitmap | `254` | not decoded | ✗ |
| Generic Symbolic Product (graphic) | `412` | not decoded | ✗ |
| Point phenomena (vector) | `151` | not decoded | ✗ |
| Surface conditions / winter precip | `201` | not decoded | ✗ |
| Surface weather systems | `202` | not decoded | ✗ |

**System / infrastructure frames** (not weather, but present in the uplink):

| Frame | FIS‑B Product ID | Note |
|---|---|---|
| System Time | `351` | uplink timestamp |
| Operational Status | `352` | ground‑station op status |
| Ground Station Status | `353` | station health |

**Not found in our reference** (defined by the FAA but absent from `dump978`'s table; verify in DO‑358
before relying on an id): **G‑AIRMET**, **Graphical METAR**, **CWA** (Center Weather Advisory),
**Turbulence/Icing forecasts** (some sources cite `70`/`71`/`90`/`91` but numbering conflicts between the
FAA SBS registry and `dump978`'s format labels — do not treat those numbers as confirmed).

#### 10.12.3 Traffic — ADS‑B / TIS‑B / ADS‑R catalog

Unlike FIS‑B weather, traffic **does** have real Connext ids:

| Connext id | Meaning | Status |
|---|---|---|
| `0x3000` | **TRAFFIC (filtered / alerting)** — the normal traffic report | known, requestable |
| `0x3001` | **TRAFFIC (unfiltered)** — all targets, no range/altitude filter | known, requestable |

There is **no separate Connext id per traffic source.** A single traffic report carries **ownship + N
targets**, and each target's **source** is a field *inside* the record, not its own message. The three
sources:

| Source | What it is | How it's distinguished |
|---|---|---|
| **ADS‑B** (direct) | Targets heard directly from aircraft (1090ES or 978 UAT) | per‑target "link type" / address‑type byte (§9.2) |
| **TIS‑B** | Ground rebroadcast of **radar / non‑ADS‑B** traffic, only inside an ADS‑B ground‑station service volume and only when triggered by an ADS‑B‑Out client nearby | same per‑target byte; targets flagged TIS‑B |
| **ADS‑R** | Ground rebroadcast of ADS‑B traffic from the **opposite** datalink (so a 978 receiver sees 1090ES traffic and vice‑versa) | same per‑target byte |

**Seen live: ✓** (2026‑12‑06). The Connext traffic report is **not** the legacy `/RAM/TRAFFIC_STATE`
f64‑radian file layout of §9.2 — it is a **compact, bit‑packed format** decoded from real captures of four
overflying airliners (FedEx `FDX6174`/`ABFE45` and `FDX5303`/`ABB6B5`, JAL `84118C`, Cathay `CPA843`, all
direct 1090ES ADS‑B at FL296–FL360).

**Record:** ownship block (32 B) · **target‑count byte at offset 31** · `count` × **27‑byte target blocks**
from offset 32 (so a 1‑target report is 59 B, 2‑target 86 B). Target‑block layout (byte offsets within the
27‑byte block):

| rel | field | encoding | status |
|---|---|---|---|
| 0 | status / flags | — | layout unverified |
| 1–3 | **ICAO address** | 24‑bit **little‑endian** | ✓ matches Garmin Pilot (`b5 b6 ab` = `ABB6B5`) |
| 4–6 | **latitude** | signed 24‑bit LE × `180/2²³` rad/count (≈ 0.00122913°/count) | ✓ |
| 7–9 | **longitude** | signed 24‑bit LE, same scale | ✓ |
| 10–11 | **pressure altitude** | 12‑bit `(b10 | (b11 & 0x0F)<<8)`, then `·25 − 1000 ft` (GDL‑90) | ✓ = GP's 34000 ft |
| 11 hi‑nibble, 12 | flags / NIC | — | unverified |
| 13, 14 lo‑nibble | **ground speed** (horizontal velocity) | `b13 | (b14 & 0x0F)<<8` knots (`0xFFF` = no data) | ✓ (A3370B 383 kt == iAP detail GS 383; FDX6174 ≈ GP) |
| 14 hi‑nibble, 15 | — (not vertical speed) | — | VS is **not** in the compact report — see §10.12.4 |
| 16 | **track / heading** | `·360/256` deg | ✓ within ~3° of the iAP detail track (FDX6174 233°) |
| 17 | **emitter category** | GDL‑90 category (1 light … 7 rotorcraft …) | likely (not cross‑checked) |
| 18–25 | **callsign** | 8 ASCII (space/null padded) | ✓ `FDX6174`, `FDX5303` |
| 26 | — | — | unverified |

The lat/lon scale was **calibrated off the device's own ownship field** (same encoding, at body bytes 4–9)
against a simultaneous `$GPGGA`: 35055 counts ↔ N43.0984°, −60048 ↔ W73.8241° — latitude and longitude
agree to 5 significant figures. **Ground speed and track** (rel13/14, rel16) were confirmed against the
detailed iAP record (§10.12.4): for `A3370B` the compact `hvel` was **383 kt**, exactly the detailed
record's ground speed; track agreed within ~3° on three aircraft, and `FDX6174` decoded to a dead‑straight
FL360 track at **≈415 kt / 233°**. **Vertical speed, geometric altitude and the Mode‑3/A squawk are NOT in
the compact report** — they exist only in the detailed iAP record (§10.12.4). The **per‑target source
field** (ADS‑B vs TIS‑B vs ADS‑R) is **not yet mapped**; AeroPulse treats all targets uniformly. Reference
decoder: `Connext.decodeTraffic` (Swift), `decode_traffic` (`pyconnext.py`); selftest vector in
`tools/selftest/main.swift`.

#### 10.12.4 Detailed traffic (**iAP only**) — cxpId `0x20000102`

The GDL 39 exposes **two different Connext protocol surfaces depending on the Bluetooth channel**, and they
carry **different traffic messages**:

| Channel | Who uses it | Traffic message | Has squawk / velocity vector / VS / geo‑alt? |
|---|---|---|---|
| **RFCOMM Serial Port** (UUID `58e1f790‑…`) | Windows `pyconnext` / `live_view.py` | compact `0x3000` (§10.12.3) | **no** |
| **iAP** (External Accessory, `com.garmin.connext`) | iPhone: Garmin Pilot, FltPlan Go, **AeroPulse iOS** | detailed `0x20000102` + compact `0x3000` | **yes** |

This is proven by capture: the iAP capture contains the whole 32‑bit‑ICD family (`0x20000102`,
`0x20000100`, `0x20000000`, …) and **zero** `0x00003000`; a simultaneous RFCOMM capture contains `0x3000`
and **zero** `0x2000xxxx`. The device never sends `0x20000102` on the serial channel nor `0x3000` on iAP.
A non‑Apple host **cannot** open the iAP channel (it is gated by Apple MFi / iAP2 auth), so the detailed
record is unreachable from the Windows tools — but **the iOS app gets it**, because it connects over iAP
exactly like Garmin Pilot.

**Subscription** (replayed byte‑exact from Garmin Pilot): a type `0x02`, cxpId `0` app message with body
`00 | 02 01 00 20 | 01 | e1` (mode `01` = subscribe, `00` = cancel). AeroPulse sends this as its own
message after the sensor request so it can't disturb the verified sensor stream.

**Record** (one target per message). Body offsets:

| off | field | encoding |
|---|---|---|
| 0–3 | sub‑header (`02 01 02 00`) | — |
| 4–7 | **ICAO address** | u32 LE (address‑type in the high byte) |
| 8–15 | **latitude** | IEEE‑754 **f64 radians** |
| 16–23 | **longitude** | f64 radians |
| 24–27 | **pressure altitude** | f32 feet |
| 28–31 | **geometric altitude** | f32 feet |
| 32–35 | **N/S velocity** | f32 knots (+north) |
| 36–39 | **E/W velocity** | f32 knots (+east) |
| 40–43 | **vertical speed** | f32 fpm (+up) |
| 78–85 | **Mode‑3/A squawk** | 8‑byte **ASCII** (e.g. `"0563"`, `"1200"`; NUL/space padded) |
| 86–93 | **callsign** | 8‑byte ASCII |

**Validated byte‑exact against Garmin Pilot** (iphone‑bt‑20261206‑111631.pcapng): `N1989F`/`A1897C` → N/S
157 kt, E/W 517 kt, VS −1408 fpm, squawk `"0563"`; `N569FL` (UAT, squawk `1200`), `EJA252`/`SWA2467`/`EJA306`
all match. Note the **squawk is stored as ASCII text**, not a packed integer — a leading‑zero code like
`0563` is preserved literally. Reference decoder: `Connext.decodeTrafficDetailed` (Swift),
`decode_traffic_detailed` (`pyconnext.py`); selftest vector (`N1989F`) in `tools/selftest/main.swift`.
AeroPulse merges it into the compact targets by ICAO address and shows it on the **Traffic** tab.

> **Practical note:** all live targets so far are **direct ADS‑B** (1090ES airliners overflying at cruise).
> TIS‑B and ADS‑R only appear when airborne (or on a ramp) within range of an ADS‑B ground station **and**
> with a nearby ADS‑B‑Out aircraft establishing the service volume — a reception/geometry constraint, **not**
> a protocol gap on the GDL 39. (Earlier notes guessed `ABFE45` was TIS‑B from a big‑endian misread of the
> address; corrected — it is US‑registered direct ADS‑B.)

### 10.13 iOS / iAP specifics

Over iAP everything from §10.4 onward is identical **except** the transport wrapper is gone (§10.2) and one
device quirk observed on the first on‑device capture (2026‑12‑05):

- **The device emits one leftover attitude frame *before* the handshake.** Immediately after the host's
  hello, the GDL 39 sent a single `0x2100/0x2101` attitude record, *then* its hello echo and directory.
  A client must **not** treat that stray frame as "we're streaming" and skip the handshake — do not advance
  the state machine to *streaming* until requests have actually been sent. (This bit the first iOS build:
  the stray frame flipped it to streaming, the advertise/auth never ran, and the device dropped the link
  after ~90 s. Fixed by gating the streaming transition on `requestsSent`.) The decoded value can still be
  shown; it just must not short‑circuit auth.
- The directory (`type 0x0c`, `cxp0`) **is** sent over iAP, so the same strict advertise trigger as RFCOMM
  works.
- The receive‑confirm (§10.7) is still required — send the bare `04 <cxpId>` record for each frame.

### 10.14 The ECDH / AES bonding path — present in the lib, **not required here**

`libDCI_CONNEXT.so` does contain a full commitment‑based **ECDH on NIST P‑256** (`cxp_ecdh_*`,
`mbedtls_ecp_group_load(grp, 3=secp256r1,…)`), a **6‑digit numeric passkey**
(`cb_cxp_bonding_verification`), CRAM, and an **AES/HKDF** session (`connext_cxp_*`, mbedtls) with persisted
bonded‑device UUIDs. That is the **device‑pairing path Garmin Pilot uses** for first‑party bonding. On this
GDL 39 3D it is **not** what gates third‑party data: the licensed‑host **MD5** auth (§10.8) is a separate,
simpler app‑layer mechanism, and the sensor messages ride **unencrypted**. We confirmed this by decoding
live plaintext attitude/pressure with no decrypt step. (A Stratux reverse‑engineer's note that the passkey
"is only used if not already taken care of by the physical layer" fits: over an already‑paired Bluetooth
link the heavyweight bonding is bypassed for licensed hosts.)

*History:* an earlier plan emulated the native stack (Unicorn, `cxpemu.py`) to let Garmin's own ECDH/AES
code run the handshake. That work confirmed the transport and framing, but once the MD5 licensed‑host path
was found it proved unnecessary — the clients reimplement only transport + MD5 + message framing, and the
fully emulator‑free `pyconnext.py` superseded it. The emulation notes remain in
`GDL39-Bonding-ECDH-notes.md` for reference.

### 10.15 Implementation & tools

| Piece | Where |
|---|---|
| **Pure‑Python client — no lib, no emulation (proved everything live)** | `tools/gdl39/pyconnext.py` |
| Live dashboard (`--noemu` default, `--hybrid`, `--help`) | `tools/gdl39/live_view.py` |
| Framing, checksums, MD5, auth, attitude/pressure decode (Swift) | `Sources/ConnextProtocol.swift` |
| Session state machine (ARQ + handshake + requests + confirm) | `Sources/ConnextClient.swift` |
| Embedded credential (token, E‑blob, userId) | `Sources/ConnextCredential.swift` / `tools/gdl39/auth.json` |
| iOS `EASession` wiring, publish/log decoded data | `Sources/GDL39Manager.swift` |
| Live UI + exportable decoded stream | `Sources/GDL39View.swift` (`ConnextStreamView`) |
| Full annotated wire capture | `docs/GDL39-Connext-exchange.log` |
| Selftest vectors (CI) | `tools/selftest/main.swift` |

**Verification status.** Transport framing + checksums, the full `hello → advertise → provision → MD5 auth
→ requests → stream` handshake (both orderings, §10.5.1), the receive‑confirm (§10.7), and attitude/pressure
decode are all **verified live over RFCOMM** by the emulator‑free `pyconnext.py` (streams 5 Hz attitude,
pressure and GPS indefinitely), and covered by CI selftests. On **iOS iAP** the device is confirmed to reply
with bare app records and no transport layer, and the Swift client reproduces the same app‑layer dialogue
(provision‑before‑challenge + receive‑confirm, plus the stray‑frame guard of §10.13); end‑to‑end iOS
streaming is the current on‑device test (the device sleeps between sessions, so it needs a power‑cycle per
attempt).

---

## 11. How each app and OS connects (IPA + APK survey)

To settle *which* protocol other EFB apps actually use with this GDL 39 3D, the shipping apps were
inspected directly: iOS IPAs (via `ipatool` + the owner's Apple ID — only the unencrypted
`Info.plist` was read; the FairPlay‑encrypted binaries were not touched) and Android XAPKs (via
APKPure). Survey date 2026‑12‑04. IPAs/APKs kept under `../phone_apps/`.

### 11.1 iOS — gated by declared External Accessory protocols
iOS only lets an app see an accessory if one of the accessory's advertised protocol strings is listed
in the app's `UISupportedExternalAccessoryProtocols`. iOS gives apps **no raw Bluetooth SPP/RFCOMM
access**, so the legacy serial channel (§2–§8) is unreachable on iOS. What each app declares for
Garmin:

| iOS app (build) | Garmin EA protocol(s) declared |
|---|---|
| FltPlan Go **for iPhone** `com.Fltplan.Go.iPhone` 5.0.32 (1158) | **`com.garmin.connext` only** (+ XGPS170, DAC GDC64 — other receivers) |
| ForeFlight `com.foreflight.ForeFlightMobile` 18.9.5 (3209) | **`com.garmin.connext` only** (+ nvc.bt.iap, Bad Elf, XGPS150, GDC64) |
| Garmin Pilot `com.digitalcyclone.pilot` 26.11 (45) | `com.garmin.connext` **+ `com.garmin.gdl39_a…_d`** (+ inReach, Bad Elf) |

- The `com.garmin.gdl39_a…_d` strings Garmin Pilot carries are **app‑side support for *older* GDL 39
  firmware** that advertised a legacy iAP protocol. **This fw‑4.81 unit does not advertise them** —
  confirmed by AeroPulse's own accessory log (`protocols [com.garmin.connext]`) and by the fact that
  declaring `gdl39_a…_d` in AeroPulse made iOS show *no* accessory at all.
- **Conclusion:** on iPhone, every one of these apps reaches this GDL 39 **only through
  `com.garmin.connext`**. There is no legacy stream to use on iOS.

### 11.2 Android — no protocol gate; apps carry both transports
Android has no External‑Accessory allow‑list. An app opens classic‑Bluetooth **SPP/RFCOMM** or **BLE**
directly, so apps simply ship whatever GDL 39 code they support. Both Android apps carry **both**
protocols:

| Android app | Legacy SPP / Blowfish | Connext | Evidence |
|---|---|---|---|
| FltPlan Go `com.fltplan.go` 5.0.21 | ✅ | ✅ | `com.digcy.gdl39.auth.CipherBlowfish`, `createRfcommSocketToServiceRecord`, SPP UUID `00001101`; **and** `libDCI_CONNEXT.so`, `com.digcy.pilot.connext.*`, Connext UUID `58e1f790` |
| Garmin Pilot `com.digcy.pilot` 26.11 | ✅ | ✅ | same, plus `libConnextPackager.so` (first‑party Connext message serializer) |

Neither Android app contains the `com.garmin.*` EA strings — those are an iOS‑only concept.

### 11.3 The takeaway: it's Apple's sandbox, not the device
The GDL 39 3D genuinely serves **both** protocols over classic Bluetooth at once (SDP shows SPP on
RFCOMM ch 1 **and** the custom Connext service `58e1f790`). Android apps use both; iOS apps can use
only Connext because Apple withholds raw SPP from third‑party apps. So the "Connext‑only" constraint
on iPhone is an **iOS limitation, not a GDL 39 limitation**.

### 11.4 Connext is reachable from a PC/WSL for development
The same custom RFCOMM Connext service the Android apps use (`58e1f790-aa26-11e3-a5e2-0800200c9a66`)
is reachable from Windows/WSL (`tools/gdl39/btuuid.py`, Windows Bluetooth sockets). It sends a hello
every ~1 s:
```
c0 01 16 00 03 01 00 25 40 02 01 00 04 10 27 ff ff <counter32> <checksum>
```
The transport relationship to iOS (**corrected from live on‑device capture, 2026‑12‑05**):
- **RFCOMM (PC/WSL):** full transport/ARQ layer — `c0 01 <len16 LE> <type flags seq hdrCk> <payload> ck`,
  with SYNC broadcast ~1 Hz and seq/ack reliability (§10.3).
- **iOS iAP:** **no transport layer.** The device delivers **app records (§10.4) directly** on the
  External Accessory stream — no `C0`, no SYNC, no seq/ack. The EA stream is already reliable/ordered,
  so Garmin drops the ARQ layer there. The GDL 39 3D's first iAP reply was the bare app record
  `01 0f00 02 00000000 00 00 00 00 00 01 14` (hello), confirming this.

So the **application layer and message decode are identical** on both transports (same app records, same
MD5 auth, same attitude/pressure/GPS payloads); only the outer transport differs — present on RFCOMM,
absent on iAP. The Python/WSL work validated the app layer and MD5 auth; the Swift client carries both
paths (`ConnextClient(iap:)`, default `true` for iOS).

---

## 12. Practical notes

### 11.1 Connecting from WSL / Windows for debugging
WSL2 has no Bluetooth stack. Reach the SPP port through Windows:
```powershell
# one-time
py -m pip install --user pyserial
# live dump of every decoded stream
py METARs\tools\gdl39\dump_all.py COM5 --seconds 16
```
`dump_all.py` runs the full handshake (with the proactive‑wake kick) and prints identity, GPS,
ownship, traffic targets, ground stations, and a raw sample of every message key. `fw_serial.py` is
a smaller variant that just pulls firmware + serial.

### 11.2 Firmware safety
GDL 39 firmware updates over Bluetooth were historically **unauthenticated** (CCS'14,
"A Security Analysis of an In‑Cockpit…"). **Never send the device unknown/fuzzed commands.** Only
the documented, verified handshake packets above are safe.

### 11.3 Verified device values (2026‑12‑04/05)
- System Software **4.81**, ATmega **232**, MT3329 GPS **2.70**
- Serial / unit id **3930203707**
- SPP on `COM5`, Garmin Bluetooth VID `0x0087`, MAC `14:8F:21:A2:87:4D`
- Connext RFCOMM service UUID `58e1f790-aa26-11e3-a5e2-0800200c9a66`; iAP protocol `com.garmin.connext`.
- **Attitude is Connext‑only** (not on the legacy channel). Verified live over Connext: 5 Hz AHRS +
  pressure altitude, MD5 auth accepted, data in clear (§10).

---

*See `GDL39Protocol.swift` / `GDL39Manager.swift` (legacy) and `ConnextProtocol.swift` /
`ConnextClient.swift` / `ConnextCredential.swift` (Connext) in AeroPulse, and `tools/gdl39/` (Python) for
the reference implementations.*
