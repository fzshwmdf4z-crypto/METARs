# GDL 39 Connext Bonding / ECDH — reverse-engineering notes

Analysis of the bonding (pairing) layer in `libDCI_CONNEXT.so` (FltPlan Go,
`armeabi-v7a`), driven under Unicorn emulation and verified live against a
real GDL 39 3D. Companion to `GDL39-Protocol.md`. Addresses are file offsets
(Thumb); the emulator loads the image at `BASE = 0x10000000`.

## Layer / object model

`connext_cxp_new(ctx, cfg, 6, path)` builds a 3-layer stack whose per-layer
objects live in the CXP object:

| layer | index | object pointer |
|-------|-------|----------------|
| app       | 0 | `u32(cxp + 0*0x10 + 0x109c)` |
| bonding   | 1 | `u32(cxp + 1*0x10 + 0x109c)` |
| transport | 2 | `u32(cxp + 2*0x10 + 0x109c)` |

The **transport** layer (`CXP_t_active/incoming/outgoing`) owns the wire
protocol — sync, ACK, sequence numbers, retransmit — and cascades payloads up
into **bonding**. Driving the stack is a byte-shuttle: device bytes →
`CXP_t_incoming`; `CXP_t_outgoing` → device. (See `tools/gdl39/connext_stack.py`.)

## Transport framing (verified live)

```
[C0 01] [len16-LE] [type] [flags] [seq] [hdrck]  (+ payload + trailing ck for data)
```
* `type`  `0x03` = sync, `0x02` = data/ack (ack = header-only, len `0x08`).
* `flags` = next sequence expected from the peer (cumulative ACK).
* `seq`   = sender's own send counter.
* `hdrck` = two's-complement of the first 7 bytes; trailing ck = two's-complement
  of the whole frame.
The device retransmits unacked frames roughly once per second.

## Bonding message format

Transport delivers to bonding a payload framed as:
```
[01] [len16-LE] [type] [ ... ]
```
`type 0x02` = hello/version, `0x0c` = capability/parameter. The crypto phase
uses `type 0x0c` messages carrying 16-byte values.

### Captured live exchange (real GDL 39)

```
our hello        01 0f 00 02 00 00 00 00 00 00 00 00 00 01 14
dev hello        01 0f 00 02 00 00 00 00 00 00 00 00 00 01 14
dev stage-2      01 14 00 0c 00 00 00 00 00 00 00 00 04 00 00 00 02 00 00 00
our resp         01 10 00 0c 00 00 00 00 00 00 00 00 02 01 00 00
dev ECDH commit  01 18 00 0c 02 00 00 00 | e9 3d 6a f2 21 e9 c3 4f fc d2 38 35 8f ea e0 a3
```
The 16-byte high-entropy value is an ECDH **commitment** (commitment-then-pubkey
exchange, like BLE Secure Connections).

## Bonding state machine (key addresses)

* `CXP_bonding_incoming @0x39328` — entry. Computes an "encryption state" flag
  from `bond[6]`: after the first message `bond[6]` flips `0x20 → 0x22` (bit 1
  set). While set, incoming is routed through the callback at
  `bond[0x184]/[0x188]` (`blx @0x3939e`) instead of the plaintext handler.
* **crypto handler** — local fn `@0x39c9c` (body ~`0x39c9c–0x3a1d8`), called from
  `CXP_bonding_incoming+0xce (0x393f6)`. Reads a 1-byte **subtype** (valid `0..7`,
  `>7` bails at `0x3a1cc`) and dispatches.
* `CXP_bonding_get_stage @0x39b34` returns a hardcoded **9** unless `bond[0x107c] != 0`;
  so "stage 9" means the pairing/stage field isn't populated yet, *not* a failure.
* `CXP_bonding_get_our_uuid @0x39c54` — returns our 16-byte UUID from the crypto
  context; the UUID is derived from our ECDH keypair.
* `CXP_bonding_accept @0x398b0` — compares a supplied 16 bytes against
  `ctx + 0x1a4` (the stored peer commitment / confirmation value).

## ECDH crypto — proven to run under emulation

Calling the handler `0x39c9c` directly as `(bond, msg)` with
`msg = [subtype 0][16 bytes]` executes **~36.7M instructions of real crypto**
with no faults and returns success:

```
cxp_ecdh_new, mbedtls_ecdh_gen_public, mbedtls_ecp_gen_privkey,
mbedtls_ecp_mul_restartable (P-256 scalar multiply),
mbedtls_ctr_drbg_seed / entropy_func / platform_entropy_poll (entropy works),
mbedtls_sha512_*, mbedtls_aes_*
```

Resulting `bond` mutations:
* `bond[4]`   — flags updated.
* **`bond[8]` — the ECDH context pointer** (freshly allocated).
* `bond+0x1a4` and `bond+0x10a1` — the peer's 16-byte commitment stored.

So entropy, P-256 keygen and AES all work in emulation with no extra wiring.
Subtype `0` drives commitment/keygen; other subtypes (`2`, …) are later steps.

## What still needs mapping (open)

1. **Outgoing trigger** — `CXP_bonding_outgoing` still emits the hello, not our
   commitment/pubkey. The client likely has to *initiate* ECDH explicitly; find
   that trigger so outgoing emits our ECDH material.
2. **Subtype decode** — map handlers `0..7` inside `0x39c9c`
   (commitment / 64-byte P-256 pubkey / confirm) and determine how
   `CXP_bonding_incoming` strips `01 len 0c 02 00 00 00` before dispatch, so the
   device's real frames route to the correct handler.
3. Then: feed the device's pubkey → `cxp_ecdh_get_dhkey` /
   `mbedtls_ecdh_compute_shared` → AES session key → bonding complete → decrypt
   the live data stream (GPS / traffic / weather / AHRS).

## Bonding routing model (further mapping)

`CXP_bonding_incoming @0x39328` branches on **`bond[4]` bit 17** (`0x20000`; visible
as `bond[6] == 0x22` vs `0x20`):

* **bit17 clear** → plaintext path: `__memcpy_chk` (16-byte prefix) →
  `cxp_protocol_parse(bond+0x60, msg, …)`:
  * parse returns non-zero → **crypto handler `0x39c9c`** (the subtype dispatch; subtype 0
    = commitment/keygen at `0x39d2c`).
  * parse returns 0 → branch `0x39444` (which *sets* bit17).
* **bit17 set** → pass-through: calls the vtable at `bond[0x184]` with object `bond[0x188]`.
  Observed values: `bond[0x184] = CXP_app_layer_callbacks`, `bond[0x188] = cxp`. So method
  `+8` = `CXP_app_incoming`, `+0x10` = `CXP_app_outgoing`: once bit17 is set the bonding layer
  simply relays to the **app layer**.

`CXP_bonding_outgoing @0x3968a`: while `bond[0x7c] == 0` (bonding not yet complete) it calls
local fn `0x3a2dc` to decide the next outgoing message, then the `bond[0x184]` vtable `+0x10`.
Once `bond[0x7c] != 0` it takes the app-data path.

### The actual blocker

In our emulation the **first** bonding message routes to `0x39444` and sets bit17, so all
later messages (including the device's ECDH commitment) go to app pass-through and never reach
the `0x39c9c` ECDH dispatch — `cxp_ecdh_*`/mbedtls never run during the live flow (they *do*
run when `0x39c9c` is called directly). Two things to resolve next:

1. **Why `cxp_protocol_parse` returns 0** for our messages (routing them to `0x39444`): its
   state lives at `bond+0x60` and is presumably configured by the real client's init sequence
   (a `connext_cxp_auth`/request call with Java-side args) that we haven't replicated. Find and
   replicate that init so crypto messages parse and dispatch to `0x39c9c`.
2. **`0x3a2dc`** (outgoing state selector) — determine what state makes it emit our commitment
   then pubkey rather than repeating the hello.

`cxp_ecdh_new` PLT stub = `0x9f8e0`; the bonding unwrap uses `cxp_protocol_parse` (PLT `0x9f7d0`).

## Safety constraints honored throughout

Only transport frames and bonding payloads produced by the real library code
(under emulation) are transmitted. No app-layer `CXP_ID_*` command is ever sent;
the device is never fuzzed. Firmware/settings command IDs are off-limits.
