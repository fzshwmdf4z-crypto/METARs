# Garmin GDL 39 — Protocol & Decoding Reference

*Engineering notes for AeroPulse. Reverse‑engineered for interoperability from the community
reference (github.com/daedalus/gdl39), the Garmin **FltPlan Go** Android APK, and live captures
against a real GDL 39 3D. Not endorsed or supported by Garmin.*

Last verified: 2026‑12‑05 against **GDL 39 3D**, System Software **4.81**, serial **3930203707**.
Connext app layer, MD5 auth and attitude/pressure decode verified live (§10). **Key iOS finding
(2026‑12‑05): iAP carries the app layer with NO transport/ARQ wrapper — the RFCOMM `C0`/SYNC layer does
not apply over iAP** (§10.2, §11.4). iOS end‑to‑end streaming pending on‑device confirmation.

---

## 1. The two channels

The GDL 39 3D speaks **two completely different protocols** depending on how you reach it:

| | **Legacy ("Garmin binary")** | **Connext** |
|---|---|---|
| Transport | Classic Bluetooth **SPP / RFCOMM** (a serial COM port) | Garmin **iAP / External Accessory** protocol `com.garmin.connext`, or a BLE/Wi‑Fi service |
| Framing | DLE/ETX stuffed frames (this document) | Framed transport (`cxp_t_*`) with its own packet layer |
| Security | Reduced‑round **Blowfish** challenge/response | **Third‑party apps: app‑layer MD5** challenge/response + embedded license blob, data **in clear** (§10). First‑party pairing path also has ECDH P‑256 + passkey + AES, but it is **not required** to read data (§10.10). |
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

> **Headline result (verified live, 2026‑12‑05).** Third‑party apps do **not** need Garmin's ECDH
> bonding, the 6‑digit passkey, or an AES session to read this GDL 39 3D over Connext. The device
> authenticates a *licensed host app* with a simple **app‑layer MD5 challenge/response** keyed by a
> credential embedded in FltPlan Go, and then streams **sensor data in clear text** (plain little‑endian
> structures — no encryption, no compression on the attitude/pressure/GPS messages). We drove the full
> chain against the real unit and decoded live 5 Hz attitude and pressure. The heavy ECDH/AES/passkey
> machinery in `libDCI_CONNEXT.so` is the **first‑party Garmin‑Pilot pairing path** and is **not on the
> path used here** (§10.10).

AeroPulse implements this directly in Swift (no native lib, no emulation): `Sources/ConnextProtocol.swift`
(framing + decode), `Sources/ConnextClient.swift` (the session state machine), `Sources/ConnextCredential.swift`
(the embedded secret). The Python reference that proved it live is `tools/gdl39/live_data.py` /
`capture_exchange.py`; a full annotated capture is in `docs/GDL39-Connext-exchange.log`.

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
identify "a licensed Connext host application" to the receiver, the same for every install. They live in
`ConnextCredential.swift`, intentionally kept in‑repo so the client is reproducible. (`AUTH_RESPONSE =
MD5(token‖challenge)` was confirmed byte‑for‑byte on the wire; selftest vector in `tools/selftest/main.swift`.)

### 10.2 Transport layer (`cxp_t_*`) — framing, checksums, ARQ

Every Connext frame on the wire:

```
C0 | 01 | len16 LE | type | flags | seq | hdrCk | payload… | ck
└───────── 7-byte header ─────────┘        │                 └ payload checksum
                                        header checksum (over the 7 header bytes)
```

- `C0 01` — constant start marker. This whole transport/ARQ layer applies to **RFCOMM/SPP only**.
  **On iOS iAP (`com.garmin.connext`) there is NO transport layer at all** — no `C0`, no SYNC, no
  seq/ack. The device speaks the **application layer (§10.3) directly** over the External Accessory
  stream, which is already reliable and ordered. Verified live: the GDL 39 3D's first reply to a freshly
  opened iAP session was a bare app record `01 0f00 02 00000000 00 00 00 00 00 01 14` (its hello) with
  **no leading `C0`** — a transport frame's `hdrCk` over those header bytes would not be `0x00`, so it is
  not transport‑framed. See §11.4. The rest of §10.2 describes the RFCOMM transport only.
- `len16` — total frame length (LE), **including** `C0` and the trailing `ck`.
- `type` — **0x03 = SYNC**, **0x02 = DATA/ACK**.
- `flags` — **cumulative ACK**: the next `seq` the sender expects from the peer. (Everything below it is
  acknowledged.)
- `seq` — this frame's sequence number. SYNC is `seq = 0`; DATA frames start at `seq = 1` and increment
  per payload‑bearing frame on each side independently.
- `hdrCk = (256 − Σ header[0..6]) & 0xFF` — two's‑complement checksum of the 7 header bytes
  (`C0 01 lenLo lenHi type flags seq`).
- `ck = (256 − Σ payload) & 0xFF` — two's‑complement checksum of the payload.

**ARQ / reliability.** The transport is stop‑and‑wait in practice (lockstep request/response during the
handshake):
- Each side increments its own `seq` for each new payload frame; empty DATA frames (`payload len 0`) are
  **pure ACKs** that carry only an updated `flags`.
- A sender retransmits an unacked frame until the peer's `flags` advances past its `seq`
  (`timeout_retry ≈ 0x2710 ms = 10 s` in the device's advertised config).
- **SYNC** resets the sequence state. The device broadcasts SYNC ~1 Hz while idle (the transport
  equivalent of the legacy `10/178` wake) and **stops** once the client answers.
- The SYNC payload carries session params; ours = `01 03 01 00 04 | dc 05 (MTU 1500) | 96 00 (window
  150) | 00 | <ms timestamp> | 00 00`; the device offers `… 10 27 (10000) ff ff …`.

> **Timing lesson (why it originally failed):** the outgoing scheduler gates the armed auth response on a
> real millisecond clock, and the ARQ needs prompt ACKs. Under emulation a constant‑zero `cxp_ms_timer`
> stalled it, and a 1 s read loop made ACKs late enough to trigger a re‑SYNC. The fix — a real monotonic
> ms clock and a tight ~50 ms pump/ACK loop — is baked into the Swift client's `tick()` cadence.

### 10.3 Application layer — message framing

Inside a DATA frame's payload, one or more **app messages** are concatenated:

```
01 | len16 LE | type | cxpId32 LE | body…
│    │          │      └ message id (CxpId, §10.6)
│    │          └ 0x0c = data message, 0x02 = control/request message
│    └ total record length (incl. this 8-byte header)
└ record start marker
```

Multiple app messages pack into one transport DATA payload; split by walking `len16`.

### 10.4 The connection sequence (verified; full capture in the exchange log)

Driven reactively off what the device sends. Seq/flags shown are from the **RFCOMM** live capture. **On
iOS iAP the transport rows (SYNC/ACK/seq) do not exist** — strip them and exchange the app records bare:
the session opens with the host's `hello` app record, and the same `hello → advertise → challenge/auth →
directory → provision → requests → stream` app‑layer dialogue follows (the Swift client's `iap` mode,
default on, does exactly this).

```
TX  SYNC            seq0 flags1   01 03 01 00 04 dc 05 96 00 <ts>            (open transport)
RX  SYNC            seq0 flags1   40 02 01 00 04 10 27 ff ff <ts>            (device params; hello stops)
TX  DATA hello      seq1 flags…   app 02/cxp0  00 00 00 00 00 01 14
RX  DATA            seq2          app 02/cxp0 + 0c/cxp0  (device asks for auth user 2)
TX  DATA advertise  seq2          app 02/cxp0 …01 13… + 0c/cxp0  02 01 00 00 03 00 00 00 01 00 00 00
                                                  (advertise: auth user 1, response id 3)
RX  DATA challenge  seq3          app 0c/cxpId 0x0002  <16-byte nonce>
TX  DATA auth-resp  seq3          app 0c/cxpId 0x0003  01 00 00 00 | MD5(token‖nonce)[16] | 78×16
RX  DATA directory  seq4          app 0c/cxpId 0x0004 + big 0c/cxp0 capability list
TX  DATA provision  seq4          app 02/cxp0  04 00 00 00 00
                                + app 0c/cxp0  <directory echo>
                                + app 0c/cxpId 0x0001  <694-byte GRM_SALT E blob>
TX  DATA requests   seq5          app 02/cxp0  01 | <cxpId32, mode> pairs…   (request streams)
RX  DATA stream      …            app 0c/cxpId 0x2100 attitude, 0x2200 pressure, … (5 Hz)
```

Every payload‑bearing device frame is answered with an ACK (`flags = next expected seq`); the device
retransmits each step (~10 s) until acknowledged. The Swift client (`ConnextClient.swift`) keys the
handshake off **content** (sees the challenge → sends MD5; sees the directory → sends E‑blob + requests),
so it is tolerant of the device's retransmits and ordering.

#### 10.4.1 Two firmware behaviours — provision can come **before** the challenge

The sequence above (challenge at `seq3`, *then* provision) is what the emulator capture shows. On the
live GDL 39 3D (fw 4.81) a second, reproducible behaviour appears: after the host's advertise the device
sends its auth advertisement (`app 02/cxp0` body starting `00 03 … 00 01 …`) **without** the `cxp0002`
challenge and loops, never issuing one. The fix, **verified live and now the basis of the fully
emulator‑free client** (`tools/gdl39/pyconnext.py`, and `live_view.py -noemu`):

> When the device advertises auth at `seq3` but omits the `cxp0002` challenge, the host sends its
> **provisioning up front** — the directory echo + the `cxp0001` `GRM_SALT` E‑blob — *before* auth. The
> device then immediately issues the `cxp0002` challenge; the host answers with the MD5 response and the
> device returns `cxp0004` (auth OK) + directory. Do **not** re‑send the provision afterwards: a duplicate
> desyncs the device and it stops acking, so the stream request never goes out.

A content‑keyed client handles both orderings: send MD5 whenever a `cxp0002` challenge is seen; if auth is
advertised without one, provision first to unlock it. This is the exact app‑layer dialogue the iOS client
must perform (iOS/iAP just omits the `C0`/ARQ transport wrapper around these same app records).

### 10.5 Authentication (`CXP_ID_AUTH_*`)

```
authUser      cxpId 0x0001   host advertises the licensed user id (1) and presents the E/GRM_SALT blob
authChallenge cxpId 0x0002   device → host: 16-byte random nonce
authResponse  cxpId 0x0003   host → device: 01 00 00 00 | MD5(token[48] ‖ challenge[16]) | 0x78 × 16
```

The MD5 is over the 48‑byte token concatenated with the 16‑byte challenge. The trailing sixteen `0x78`
bytes are fixed padding observed on the wire. Once accepted, the device sends its capability directory and
honors stream requests.

### 10.6 Stream catalog — what data is available (`CxpId` dictionary)

Message ids are 32‑bit. Each stream is requested with a **mode**: `0 = off`, `1 = periodic`,
`2 = on request`, `3 = continuous`. (`libDCI_CONNEXT.so` enumerates **185+** `CXP_ID_*` ids; the ones
relevant to a GDL 39 3D and implemented/known here:)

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
| `0x2100` | **ATTITUDE_OUT_5HZ** | AHRS, 16 bytes (§10.7) | **decoded** |
| `0x2101` | **ATTITUDE_OUT_10HZ** | AHRS, 16 bytes (§10.7) | **decoded** |
| `0x2110` | ATTITUDE_SOURCE | AHRS source/health | known |
| `0x2200` | **PRESSURE_ALT** | float32 LE, feet (§10.8) | **decoded** |
| `0x2201` | BARO | barometric setting / pressure | known |
| `0x3000` | **ADS‑B TRAFFIC** (filtered) | traffic targets | known |
| `0x3001` | ADS‑B TRAFFIC (unfiltered) | all targets | known |
| `0x3010` | **FIS‑B UPLINK** | raw FIS‑B frames → **METARs, TAFs, NOTAMs, AIRMET/SIGMET, PIREP, winds aloft, NEXRAD** | known |

So the full FIS‑B weather set — **METARs**, TAFs, PIREPs, AIRMETs/SIGMETs, NOTAMs/TFRs, winds aloft and
NEXRAD radar — arrives over Connext as **FIS‑B uplink frames (`0x3010`)**, the same products the legacy
channel exposes as `/RAM/` files (§8–§9.4); they are reassembled/decoded by the same FIS‑B logic. Traffic
(`0x3000`) and GPS (`0x2000`/`0x2002`) likewise mirror the legacy content. Attitude (`0x2100`/`0x2101`) is
**Connext‑only** — the legacy channel has no AHRS.

### 10.7 Attitude message — `ConnextMessageAHRS` (`0x2100` / `0x2101`), **decoded & verified**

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

### 10.8 Pressure altitude (`0x2200`), **decoded**

Body = a single **float32 little‑endian in feet**. (Verified: `D6 9F 96 43` → 301.25 ft.) `BARO`
(`0x2201`) carries the barometric setting/pressure (not yet decoded).

### 10.9 GPS / traffic / weather over Connext

- **GPS** (`0x2000`/`0x2002`/`0x2004`): the same position/velocity/track/date the legacy NMEA path
  provides (§9.1); feed into the app's position source exactly like the legacy fix.
- **Traffic** (`0x3000`): ADS‑B/TIS‑B targets — same semantics as the legacy `/RAM/TRAFFIC_STATE`
  decode (§9.2).
- **Weather** (`0x3010`): FIS‑B uplink frames reassemble into the products in §9.4 (METAR/TAF/etc.).

AeroPulse currently decodes attitude and pressure from Connext; GPS, traffic and FIS‑B decode reuse the
existing legacy decoders once the corresponding `ConnextMessage*` bodies are mapped (straightforward — the
field layouts match the legacy binary structures).

### 10.10 The ECDH / AES bonding path — present in the lib, **not required here**

`libDCI_CONNEXT.so` does contain a full commitment‑based **ECDH on NIST P‑256** (`cxp_ecdh_*`,
`mbedtls_ecp_group_load(grp, 3=secp256r1,…)`), a **6‑digit numeric passkey**
(`cb_cxp_bonding_verification`), CRAM, and an **AES/HKDF** session (`connext_cxp_*`, mbedtls) with persisted
bonded‑device UUIDs. That is the **device‑pairing path Garmin Pilot uses** for first‑party bonding. On this
GDL 39 3D it is **not** what gates third‑party data: the licensed‑host **MD5** auth (§10.5) is a separate,
simpler app‑layer mechanism, and the sensor messages ride **unencrypted**. We confirmed this by decoding
live plaintext attitude/pressure with no decrypt step. (A Stratux reverse‑engineer's note that the passkey
"is only used if not already taken care of by the physical layer" fits: over an already‑paired Bluetooth
link the heavyweight bonding is bypassed for licensed hosts.)

*History:* an earlier plan emulated the native stack (Unicorn, `cxpemu.py`) to let Garmin's own ECDH/AES
code run the handshake. That work (and the `connext_cxp_new`/`CXP_new` three‑layer analysis) confirmed the
transport and framing, but once the MD5 licensed‑host path was found it proved unnecessary for reading
data — the Swift client reimplements only transport + MD5 + message framing. The emulation notes remain in
`GDL39-Bonding-ECDH-notes.md` for reference.

### 10.11 Implementation & tools

| Piece | Where |
|---|---|
| Framing, checksums, MD5, auth, attitude/pressure decode | `Sources/ConnextProtocol.swift` |
| Session state machine (ARQ + handshake + requests) | `Sources/ConnextClient.swift` |
| Embedded credential (token, E‑blob, userId) | `Sources/ConnextCredential.swift` |
| iOS `EASession` wiring, publish/log decoded data | `Sources/GDL39Manager.swift` |
| Live UI + exportable decoded stream | `Sources/GDL39View.swift` (`ConnextStreamView`) |
| Python reference client (proved live) | `tools/gdl39/live_data.py`, `capture_exchange.py` |
| Full annotated wire capture | `docs/GDL39-Connext-exchange.log` |
| Selftest vectors (CI) | `tools/selftest/main.swift` |

**Verification status:** transport framing + checksums, MD5 auth (on‑wire match), and attitude/pressure
decode are all verified live over **RFCOMM** (WSL) and covered by CI selftests. On **iOS iAP** the first
on‑device capture (2026‑12‑05) confirmed the device replies with **bare app records and no transport
layer** — the Swift client's `iap` mode now exchanges app records directly (§10.2, §11.4). End‑to‑end iOS
streaming is pending confirmation of the full handshake on‑device (the device sleeps between sessions, so
it needs a power‑cycle per test).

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
  with SYNC broadcast ~1 Hz and seq/ack reliability (§10.2).
- **iOS iAP:** **no transport layer.** The device delivers **app records (§10.3) directly** on the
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
