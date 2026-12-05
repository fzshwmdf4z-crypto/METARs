# Garmin GDL 39 — Protocol & Decoding Reference

*Engineering notes for AeroPulse. Reverse‑engineered for interoperability from the community
reference (github.com/daedalus/gdl39), the Garmin **FltPlan Go** Android APK, and live captures
against a real GDL 39 3D. Not endorsed or supported by Garmin.*

Last verified: 2026‑12‑04 against **GDL 39 3D**, System Software **4.81**, serial **3930203707**.

---

## 1. The two channels

The GDL 39 3D speaks **two completely different protocols** depending on how you reach it:

| | **Legacy ("Garmin binary")** | **Connext** |
|---|---|---|
| Transport | Classic Bluetooth **SPP / RFCOMM** (a serial COM port) | Garmin **iAP / External Accessory** protocol `com.garmin.connext`, or a BLE/Wi‑Fi service |
| Framing | DLE/ETX stuffed frames (this document) | Framed transport (`cxp_t_*`) with its own packet layer |
| Security | Reduced‑round **Blowfish** challenge/response | **ECDH (NIST P‑256)** bonding + numeric passkey, then **AES** session + zlib |
| Data | GPS, traffic, FIS‑B weather, device identity | Everything above **plus attitude/AHRS** (pitch/roll), 185+ message types |
| Who can use it | Anything that can open the SPP serial port (Windows, Linux, ESP32) | iPhone/iPad apps (Garmin Pilot, FltPlan Go) via MFi |

**This document fully covers the legacy channel**, which is what AeroPulse's `GDL39Protocol.swift`
implements and what the Python debug tool talks to. Connext is summarised in §10.

> **Important platform note.** On **iOS**, this GDL 39 3D exposes **only** `com.garmin.connext`
> to third‑party apps. iOS does not give apps raw Bluetooth SPP access, so the legacy channel
> below **is not reachable from an iPhone** for this unit. The legacy protocol is reachable from
> Windows/Linux/WSL (via a Bluetooth SPP COM port) and from older setups that advertised the
> `com.garmin.gdl39_a…d` accessory protocols. Getting GPS/traffic/attitude onto the iPhone for
> this unit therefore requires implementing Connext (§10), not the protocol below.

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

## 10. The Connext channel (summary)

Connext is the modern, encrypted protocol and the **only** one iOS exposes for this unit. It is the
path required to get **attitude (pitch/roll)**, which the legacy channel does not carry.
Reconstructed from `libDCI_CONNEXT.so` in the FltPlan Go Android APK (unencrypted, ~1200 exported
symbols) and the `com.digcy.pilot.connext.*` Java classes:

- **Layers:** `cxp_t_*` framed, checksummed transport (with retransmit/sync) under an app layer
  (`CXP_app_*`, file‑transfer manager `cxp_app_fm_*`).
- **Bonding:** commitment‑based **ECDH on NIST P‑256** (`secp256r1`, confirmed:
  `cxp_ecdh_new` calls `mbedtls_ecp_group_load(grp, 3, …)`). Each side sends a commitment (hash of
  its public key) before the public key, then a **6‑digit numeric passkey** is shown for the user to
  compare (`cb_cxp_bonding_verification(state, uuid, uint32)`, JNI `_connextReceiveBondingPasskey`).
- **Session:** AES (mbedtls) with keys via **HKDF**, optional **zlib** compression. Bonded device
  UUIDs are persisted. App‑level auth messages (`CXP_ID_AUTH_CHALLENGE/RESPONSE/USER`) also exist.
- **Attitude:** `CXP_ID_ATTITUDE_OUT_5HZ` / `CXP_ID_ATTITUDE_OUT_10HZ`, `CXP_ID_ATTITUDE_SOURCE`,
  `CXP_ID_AHRS_ZERO_ATTITUDE`, class `ConnextMessageAHRS`. 185+ `CXP_ID_*` message types total,
  including the same GPS/traffic/weather products as the legacy channel.

Implementing Connext (P‑256 bonding + passkey + AES) is the work required to read GDL 39 data —
including attitude — on an iPhone. It cannot be done by replaying legacy captures.

### 10.1 Connext transport framing (confirmed — live + APK)

The `cxp_t_*` transport layer is decoded and checksum‑verified (`tools/gdl39/dump_all.py --connext`).
On the RFCOMM channel each frame is:

```
C0 | 01 | len16 LE | id | flags | payload… | checksum
└flag┘ └const┘ └total len┘  │     │         └2's-comp┘
                           id   flags
```

- **Header = 6 bytes:** `[0]=0xC0`, `[1]=0x01`, `[2..3]=len16` (total frame length incl. `C0` and
  checksum, LE), `[4]=id`, `[5]=flags`. (Corrected from an earlier 9‑byte guess — the `00 25 40`
  that looked like header bytes is actually the first three bytes of the *sync payload*. Confirmed by
  the device's 8‑byte ACK below, which leaves no room for a 9‑byte header.)
- **Checksum** (last byte) = `cxp_t_checksum` = two's complement of the sum of every preceding byte
  **including the `C0`**. Verified on every frame seen.
- **The device's repeating hello** (`id=0x03`, `flags=0x01`, ~1 Hz until answered) is the transport
  equivalent of the legacy `10/178` wake:
  ```
  C0 01 16 00 | 03 01 | 00 25 40 02 01 00 04 10 27 ff ff <counter32> | <cksum>
  └ header ──┘         └──────────── 15-byte sync payload ───────────┘
  ```
  The trailing `counter32` increments with device uptime. `ff ff` is a limit (max frame size,
  0xFFFF); `10 27` = 0x2710 (10000), likely a timeout.

**Transport sync handshake — VERIFIED LIVE.** The client answers the hello with its own sync frame
(same `id=0x03` structure, our counter), and the device accepts it and advances:

```
host→dev   C0 01 16 00 03 01 00 25 40 02 01 00 04 10 27 ff ff 00 00 00 00 84   (client sync)
dev→host   C0 01 08 00 02 02 01 32                                             (id=0x02 sync ACK)
```

The device then **stops the hello** and waits for the client to drive bonding (no retransmit when the
client is quiet, so the ACK is one‑shot). So `id=0x02` is the transport ACK frame type. This is the
first live step of the Connext client (`tools/gdl39/sync_probe.py`). It is a link‑layer sync, not an
app‑layer `CXP_ID_*` command, so it is safe to send.

**Two frame shapes** (both start `C0 01 <len16>`; len includes `C0` and the trailing checksum):
- **Control frames** — 6‑byte header `[C0, 01, len16, type, flags]` + payload + 1 checksum. Used by
  sync (`type=0x03`) and ack (`type=0x02`). Verified live.
- **Data frames** (`cxp_t_hdr_bld`, carry app/bonding PDUs) — 8‑byte header
  `[C0, 01, len16, type|0x02, flags(=state+0x99), seq(=state+0x91), hdr_checksum]` + payload +
  trailing checksum, where `hdr_checksum = cxp_t_checksum(buf, 7)` (a checksum over the first 7
  header bytes) and `len = payload + 9`. The `seq` byte is an outgoing counter for the RTO/retransmit
  system (`cxp_t_pkt_mngr_*`, `cxp_t_rto_*`); `type|0x02` appears to flag "ack‑required".

Reversing aid: the lib's `bl`/`blx` calls go through ARM PLT veneers; resolve a stub to its symbol with
`GOT = stub+8 + imm(w0) + imm(w1) + (w2&0xFFF)`, then look up `GOT` in `.rel.plt`. (`tools`‑side script
in scratchpad.) This lets every function be read with real callee names (`CXP_put_u8`, `CXP_get_u16`,
`cxp_t_checksum`, …).

Still ahead (the hard, multi‑session core): the bonding exchange (`CXP_bonding_*`, 194‑byte state),
ECDH P‑256 (`cxp_ecdh_*`) with commitment exchange, the passkey, CRAM, and the AES/HKDF session
(`connext_cxp_decrypt`) — then message decode (`CXP_ID_ATTITUDE_OUT_*` for AHRS). Layering:
`connext_cxp_*` (top/JNI) → `CXP_bonding_*` / `CXP_app_*` → `CXP_t_*` (transport).

### 10.1.1 Emulating the native stack (the strategy for the crypto)

Rather than reimplement Garmin's ECDH/HKDF/CRAM/AES, we **emulate the real `libDCI_CONNEXT.so`** (mbedtls
is statically linked into it) and bridge its byte output to the live device. `tools/gdl39/cxpemu.py`
(Unicorn) loads the `.so`, applies ARM relocations, stubs the 72 libc imports via a trap‑page hook, and
calls Thumb functions. Validated: `cxp_t_checksum` returns the correct frame checksums.

The stack is built by **`CXP_new(layers[], count)`** (count 1–5) from three self‑contained layer vtables
(static data in the lib, each a 5‑function struct `{active, delete, incoming, new, outgoing}`):
`CXP_t_layer_callbacks` (transport) → `CXP_bonding_layer_callbacks` → `CXP_app_layer_callbacks`.
`incoming` flows up (device→app), `outgoing` flows down (app→device). Plan: construct the 3‑vtable array,
call `CXP_new`, provide the transport's physical‑send callback (→ RFCOMM socket) and the app's
message‑delivery callback (← decoded messages incl. attitude), then let Garmin's own code run the
handshake against the live GDL 39.

**Update — `connext_cxp_new` works in emulation.** Driving `connext_cxp_new` (rather than `CXP_new`)
builds the whole stack itself from a platform ops table and returns a live instance: it allocates the
`0x10ec` manager, runs `CXP_bonding_new` (which **generates an ECDH keypair** via mbedtls, DRBG seeded
from an emulated `/dev/urandom`), persists bonding state to NV, and initializes the protocol/message
layers — ~221 native calls, no faults, and remarkably only **one** platform callback was needed; libc
stubs cover the rest. The emulator (`tools/gdl39/cxpemu.py`) adds VFP/NEON, a robust trap‑return
(emu_stop+restart), string/mem/NV stubs, and entropy. Harness proven on the `cxp_t_checksum` oracle.

### 10.1.2 The driver contract — `ConnextProtocol` (Java JNI boundary)

The real API the app uses is the Java class `com.digcy.pilot.connext.ConnextProtocol`, whose `native`
methods bind 1:1 to the lib's `connext_cxp_*` functions. The signatures are simple and **pull/push via
`ByteBuffer`** — there is *no* physical‑send callback to implement:

| Java `native` method | Maps to | Role |
|---|---|---|
| `connextNew(short[] ids, String name) → long` | `connext_cxp_new` | create instance; `ids` = subscribed message IDs, `name` = device/NV name; returns a handle |
| `connextAdd(long h, int, int) → boolean` | `connext_cxp_add` | add/configure a connection on the handle |
| `connextIncoming(long h, ByteBuffer)` | `connext_cxp_incoming` | **feed bytes received from the device** |
| `connextOutgoing(long h, ByteBuffer) → int` | `connext_cxp_outgoing` | **pull bytes to send to the device** (returns length) |
| `connextDecrypt(long h, ByteBuffer, int)` | `connext_cxp_decrypt` | decrypt a message in place |
| `connextAuthenticate(long h, long, ByteBuffer, ByteBuffer) → boolean` | `connext_cxp_auth` | auth challenge/response |
| `connextNotify(long h, int)` / `connextRqst(long h, int)` / `connextRqstMode(long h, int,int,int)` | `connext_cxp_notify/rqst/rqst_mode` | notify/request message streams |
| `MathCrc32Update(byte, long)` / `MathCrc32BlkUpdate(ByteBuffer, long, long)` | — | CRC helpers |

So the loop is: `h = connextNew(ids, name)` → `connextAdd(h, …)` → then pump
`connextOutgoing(h, buf)` to the socket and `connextIncoming(h, deviceBytes)` back in, and the lib runs
`sync → bonding → ECDH → AES` internally; decoded messages (incl. `ConnextMessageAHRS`) come back out.
This is exactly what the emulator will drive against the live RFCOMM channel (the JNI wrapper lib that
translates `ByteBuffer`→`(ptr,len)` is what the emulator replaces).

### 10.2 Attitude message — `ConnextMessageAHRS` (decompiled from Java)

The application messages are serialized/parsed in Java (`com.digcy.pilot.connext.messages.*`), decoded
here with `androguard`. The AHRS/attitude message (`CXP_ID_ATTITUDE_OUT_5HZ/10HZ`) carries:

| Field | Type | Notes |
|---|---|---|
| `roll`, `pitch` | int16 | radians via `RADIAN_TO_S16_SCALE_FACTOR` (S16 ↔ radians) |
| `trnRte` (turn rate) | int16 | `TURN_RATE_SCALE_FACTOR` |
| `trkAngHdg` (track angle / heading) | int16 | validity + "true track" vs "mag heading" in status bits |
| `latBdyAcc`, `norBdyAcc` (body accel) | int16 | `ACCELERATION_SCALE_FACTOR` |
| `stsVal` (status word) | bitfield | `MASK_ROLL_VALID`, `MASK_PITCH_VALID`, `MASK_TRACK_ANGLE_VALID`, `MASK_TURN_RATE_VALID`, `MASK_MAG_HEADING`, `MASK_NO_GPS`, `MASK_GPS_INVALID`, `MASK_HW_FAIL`, `MASK_SOLUTION_COASTING`, body-accel-valid bits |
| `attiStg`, `attiStgCmp` | int | alignment stage + percent complete |

Parser entry points: `connextRead(ByteBuffer)` / `deserializeMessageFromBuffer(InputStream)`; getters
`getRoll()/getPitch()/getTurnRate()/getTrackAngleHeading()/…` return scaled floats. So once the AES
session delivers an attitude message, pitch/roll/turn‑rate decode directly. (Every other message type —
GPS, traffic, weather — has an equivalent `ConnextMessage*` class recoverable the same way.)

### 10.3 Bonding sequence & the passkey question

Where the two layers live:
- **Native** (`libDCI_CONNEXT.so`): the transport (`cxp_t_*`), bonding (`CXP_bonding_*`), ECDH
  (`cxp_ecdh_*`), and the AES/HKDF session (`connext_cxp_*`, mbedtls). This is the hard, stripped‑ARM
  part.
- **Java** (`com.digcy.pilot.connext.*`): connectivity (`BluetoothChatService`, `BLEConnectionManager`),
  device/session management, and application‑message serialize/parse (`ConnextMessage*`). Readable via
  `androguard`.

Bonding sequence (from the Stratux #75 reverse‑engineers + the native symbol names):
1. Establish transport & negotiate parameters (max frame size, etc.) — this is the `cxp_t` sync the
   `id=0x03` hello drives.
2. **Exchange UUIDs** — each side's identifier (`CXP_bonding_get_our_uuid`, `..._get_bonded_uuid`).
3. **ECDH P‑256** with a commitment exchange (`cxp_ecdh_get_commitment` before `..._get_pubkey`).
4. **Passkey** — a 6‑digit numeric compare (`cb_cxp_bonding_verification(state, uuid, uint32)`).
   **Open question / promising lead:** a Stratux RE (zyv) believes the passkey "is only used if not
   already taken care of by the physical layer." Over **classic Bluetooth RFCOMM** the BT pairing may
   already satisfy it, so this step could be a **no‑op on the PC/WSL channel** — to be confirmed live.
5. **CRAM** (challenge/response) and **establish the symmetric AES key** — bonding complete; UUID
   persisted (`CXP_bonding_get_all_bonded_uuids`, the bonding file).
6. Application messages flow, AES‑encrypted and optionally zlib‑compressed.

Development approach: build and verify this in Python against the live RFCOMM channel (§11.4), deriving
every sent byte from the lib's logic — not fuzzing — then port the verified client to Swift.

### 10.3.1 Emulated full stack (2026‑12‑04)

Driving `connext_cxp_new` under the Unicorn harness (`tools/gdl39/cxpemu.py`) now builds the **complete
three‑layer CXP** — app + bonding + transport — provided the platform ops callbacks return the right
values: `ops[0x2ac] → 6` and `ops[0x2e8] → a 12‑byte transport‑config struct`
`{u8@0,u8@2,u8@4, u16@6,u16@8,u16@0xa}` = `{packets_out, retry, cumul_ack, packet_size, timeout_retry,
timeout_cack}`. With those, `connext_cxp_new → CXP_new` builds and chains:

| idx | layer | vtable |
|----|-------|--------|
| 0 | app | `CXP_app_layer_callbacks` (data = cxp) |
| 1 | bonding | `CXP_bonding_layer_callbacks` (ECDH keypair generated) |
| 2 | transport | `CXP_t_layer_callbacks` (`CXP_t_new`, physical callbacks at `phys_ops[0]` offsets 0/8/0x10) |

`CXP_bonding_get_our_uuid` returns a real 16‑byte client UUID. Message I/O is a 16‑byte `CXP_msg`
`{cur, base, end, flags}` (`CXP_msg_init`); `CXP_outgoing(cxp, msg)` drains the top layer into the buffer.
Subscriptions go through `connext_cxp_add(cxp, _, _, _, cxpId, rate)` (6‑arg; `cxpId ≥ 0x1000`), e.g.
`CXP_ID_ATTITUDE_OUT_10HZ = 0x2101`.

### 10.3.2 Live transport handshake — **verified against the GDL 39** (2026‑12‑04)

Tool: `tools/gdl39/live_handshake.py`. The device idles, broadcasting its sync (`id=0x03`) ~1 Hz. The
handshake that advances it, sending only lib‑derived frames:

1. **→ our sync** `c0 01 16 00 03 01 00 25 40 02 01 00 04 10 27 ff ff 00 00 00 00 84` — device **instantly
   replies** transport ACK `c0 01 08 00 02 02 01 32` and **stops broadcasting the hello**.
2. **→ our ACK** `c0 01 08 00 02 02 01 32` — device then sends a transport **data frame carrying the
   bonding layer's first message**:
   ```
   c0 01 18 00 02 02 01 22 | 01 0f 00 02 00 00 00 00 00 00 00 00 00 01 14 | d9
   └ 8-byte data header ───┘ └──── 15-byte bonding payload ────────────┘ └ck┘
   ```
   Header: `[C0 01 | len=0x18 | type=0x02 | flags=0x02 | seq=0x01 | hdrck=0x22]` where
   `0x22 = cxp_t_checksum(first 7 bytes)` ✓. The device **retransmits this every ~10 s**
   (= `timeout_retry` 0x2710 ms) until we ACK its sequence and respond — i.e. the device is now driving
   the **bonding** exchange. (The 15‑byte payload is an early bonding stage — too short for a P‑256
   pubkey.)

**Endgame:** bridge the emulated full stack's `CXP_incoming` (feed received frames) / `CXP_outgoing`
(drain to socket) to the live RFCOMM socket, so Garmin's own transport + bonding + ECDH + AES code drives
the real device (handling acks/sequencing itself). That avoids hand‑rolling the fragile transport
sequencing.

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
The framing relationship to iOS:
- **RFCOMM (PC/WSL):** `c0` start flag + `01 <len16 LE> <payload>` + trailing checksum.
- **iOS iAP:** the bare `01 <len16 LE> <payload>` (iAP supplies the outer framing).

The **inner Connext frame is identical on both transports**, so the entire Connext stack (transport,
ECDH bonding, passkey, AES/HKDF, message decode including attitude) can be developed and verified in
Python against the real device from WSL, then ported to Swift — leaving only the iOS `EASession`
shim, on‑device bonding/passkey, and app integration to do on the iPhone.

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

### 11.3 Verified device values (2026‑12‑04)
- System Software **4.81**, ATmega **232**, MT3329 GPS **2.70**
- Serial / unit id **3930203707**
- SPP on `COM5`, Garmin Bluetooth VID `0x0087`, MAC `14:8F:21:A2:87:4D`
- No attitude on the legacy channel (Connext only).

---

*See `GDL39Protocol.swift` / `GDL39Manager.swift` (AeroPulse) and `tools/gdl39/` (Python) for the
reference implementations.*
