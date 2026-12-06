# GNX 375 Connext support — design & reverse-engineering plan

Goal: add the Garmin **GNX 375** (WAAS GPS navigator + ADS-B In/Out GTX transponder,
installed in the aircraft) to AeroPulse alongside the GDL 39, with full parity to
Garmin Pilot: **read** (GPS / ADS-B traffic / FIS-B weather), **write** a flight plan
(flight-plan transfer), and **Database Concierge** (wireless nav-DB / chart updates).

Companion to `GDL39-Protocol.md`, `GDL39-Bonding-ECDH-notes.md`, and
`Connext-GarminPilot-vs-FltPlanGo.md`. Status labels: **[confirmed]** = verified from
the extracted app binaries or a live device; **[inferred]** = strong evidence, to be
confirmed on a live capture; **[open]** = not yet known.

---

## 0. Safety gate (READ FIRST)

The GNX 375 is a **certified IFR navigator / transponder installed in a flying
aircraft.** Standing rule — *never send unknown/fuzzed bytes to a Garmin device* —
applies with maximum force here.

* **Reads are low-risk** and come first.
* **Flight-plan upload** and **Database Concierge** are **writes to certified
  avionics.** A malformed DB package could corrupt or disable an installed navigator.
* Every write must be **SDK-exact only** (produced by the real library code under
  emulation, or byte-identical to a captured Garmin Pilot write), **never a guess**,
  and requires **explicit per-feature sign-off** before the first transmission.
* DB Concierge is the **last** phase, not the first.

---

## 1. Transport — how iOS reaches the GNX 375  [confirmed]

From `Pilot.app/Info.plist` `UISupportedExternalAccessoryProtocols`:

| iAP protocol string | device class |
|---|---|
| `com.garmin.gdl39_a` / `_b` / `_c` / `_d` | **GDL 39** (dedicated, crypto-free) |
| **`com.garmin.connext`** | **general navigator class — GTN / GNX / GPS 175 / FlightStream** |
| `_garmin-cxp._tcp`, `_garminpilot._udp` | WiFi devices (GDL 60) — N/A |

* On iOS the GNX 375 is an **MFi External Accessory** reached over **iAP
  (`EAAccessory` / `EASession`) on Bluetooth-Classic** — the *same transport AeroPulse
  already uses for the GDL 39*. No CoreBluetooth/BLE on the iOS path.
* **Action:** add `com.garmin.connext` to AeroPulse's
  `UISupportedExternalAccessoryProtocols` and open an `EASession` for it. The accessory
  must be paired in iOS Settings → Bluetooth first (the GNX shows/accepts a passkey at
  the *Bluetooth* level; the Connext *app-layer* passkey below is separate).
* MFi note: declaring `com.garmin.connext` is fine for a personal sideloaded build; it
  would not pass App Store review without an MFi license. Not a concern for AeroPulse.

The transport ARQ (C0/SYNC stop-and-wait, cumulative ACK, retransmit) is **identical**
to the GDL 39 and is already implemented/emulated (`connext_stack.py`, ported in app).

---

## 2. Bonding — ECDH + passkey + AES  [inferred, ~90% mapped]

The device-gating is now concrete: the GDL 39 has its *own* crypto-free iAP protocol,
while `com.garmin.connext` is the protocol the GDL 39 notes concluded "the crypto only
matters for." So the GNX 375 is expected to run the **`c2 01` bonding path** that the
GDL 39 never exercised.

Already proven under Unicorn emulation of `libDCI_CONNEXT.so` (see
`GDL39-Bonding-ECDH-notes.md`): P-256 keygen (`mbedtls_ecp_gen_privkey`,
`mbedtls_ecdh_gen_public`), entropy (`ctr_drbg`), SHA-512, AES, and the passkey
compare (`CXP_bonding_accept` vs stored commitment at `ctx+0x1a4`) all run with no
faults. The bonding message framing is known:

```
transport → bonding payload:  [01] [len16-LE] [type] [ ... ]   (type 0x0c carries 16-byte crypto values)
bonding wire sync = c2 01     (vs app layer sync 00 00 — the GDL 39 only ever used 00 00)
```

**[open] — the three things to finish (from the notes):**
1. **Outgoing trigger** — make `CXP_bonding_outgoing` (`@0x3968a`) emit *our*
   commitment then P-256 pubkey instead of repeating the hello (state selector
   `0x3a2dc`; gated on `bond[4] & 0x20000`).
2. **Subtype decode** — map handlers `0..7` in the crypto dispatcher `@0x39c9c`
   (commitment / 64-byte pubkey / confirm) and how `CXP_bonding_incoming` strips the
   `01 len 0c 02 00 00 00` prefix before dispatch.
3. **Session key** — device pubkey → `cxp_ecdh_get_dhkey` /
   `mbedtls_ecdh_compute_shared` → AES session key → decrypt the data stream.
   Passkey UX: native fires `_connextReceiveBondingPasskey`; GNX shows a 6-digit code,
   user confirms in-app → `CXP_bonding_accept(bond, passkey16, flag)`.

These were left open only because the GDL 39 never used them; a **live capture of the
GNX's `c2 01` frames** (Phase 0 below) is what unblocks finishing them in emulation.

---

## 3. App-layer auth & data  [confirmed algorithm, reused]

Inside the (AES) channel the app layer is expected to be the same as the GDL 39:

* MD5 token challenge/response: `h1 = MD5(token[0:48] ‖ challenge[16])`,
  `resp = MD5(token[0:48] ‖ h1)`. (The app ships its own 48-byte token; the GNX may
  use the same `com.garmin.connext` token already derived — `derive_auth_token.py`.)
* Type registration (`CXP_app_add`), stream request (`connext_cxp_rqst[_mode]`), pump.
* Read CxpIds reused from `GDL39-Protocol.md`: GPS 0x2000-05, traffic 0x3000/01,
  FIS-B 0x3010. The GNX exposes a **richer capability directory** — to be dumped live.

---

## 4. Writes — flight-plan transfer & Database Concierge  [open]

* **Flight-plan transfer:** Java `ConnextMessageFlightPlanTransfer` /
  `FlightPlanDirectToDownload` / `FPLStarSidSelector`. Format = Garmin FPL. Wire layout
  **[open]** — RE from the lib + a captured Garmin Pilot upload.
* **Database Concierge:** `ConnextMessageDbTfr*` + `libConnextPackager.so`
  (`CPLCreateFlightStreamTarUpdatePackage` builds the signed nav-DB/Jeppesen package).
  Format **[open]**, signed. Highest risk — last phase, SDK-exact only.

---

## 5. Phased plan

**Phase 0 — Live bonding capture (needs aircraft powered; SAFE, read-only).**
Add a GNX capture mode to AeroPulse: declare `com.garmin.connext`, open the
`EASession`, **log every incoming byte, transmit nothing** (except the transport-level
SYNC/ACK the library itself produces — no app commands). Captures the GNX's real
`c2 01` bonding handshake + capability directory. Mirrors the existing flight-capture
→ zip → share feature. This is the gate on all crypto work and is the **immediate next
build**.

**Phase 1 — Bonding/AES in emulation (off-device).** Feed the captured frames to the
`cxpemu.py` harness; finish §2 open items; derive the AES session key; decrypt the
captured data stream. Port the verified handshake to Swift.

**Phase 2 — Read-only live.** Connect, bond (passkey UX), auth, request GPS / traffic /
FIS-B, decrypt & decode. Dump the full GNX capability directory.

**Phase 3 — Flight-plan transfer (write; sign-off required).** RE the FPL message from
the lib; validate byte-for-byte against a captured Garmin Pilot upload before any send.

**Phase 4 — Database Concierge (write; highest risk; sign-off required).** Emulate
`libConnextPackager.so`; only after Phase 3 is proven stable.

---

## 6. Open questions to resolve on the next capture

1. Does `com.garmin.connext` to the GNX actually use `c2 01` bonding (confirm §2), or
   is it plaintext like the GDL 39 after iAP-level pairing? **Decides Phase 1 size.**
2. Is the app-layer auth still the MD5 token, and does the existing `com.garmin.connext`
   token work for the GNX?
3. The GNX's full capability directory (which CxpIds it advertises — esp. the write/FPL
   and DB-concierge ids).
