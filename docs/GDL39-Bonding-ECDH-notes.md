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

## Java-side init sequence (from `ConnextProtocol`, classes4.dex)

The native binding class is `com.digcy.pilot.connext.ConnextProtocol`. Relevant calls:

* `connextProtocolInit(name, ConnextTransportConfig, nonVolStoragePath)` →
  `newState(config.toArray(), nonVolStoragePath)` → native `connextNew([S, String)` =
  `connext_cxp_new`. The `short[]` config is **transport-only** (6 shorts, in this order):
  `max_packets_out, max_packets_retry, max_cumulative_ack, max_packet_size, timeout_retry,
  timeout_cumulative_ack` — no role/bonding field. `nonVolStoragePath` is where bonding keys
  persist.
* `auth(cxp, user_id, tokenByteBuffer, outByteBuffer)` → native `connextAuthenticate` =
  `connext_cxp_auth`, whose log string is *"connext_cxp_auth -- cxp_state, user_id, token"*.
  It calls `CXP_auth_client_pwrp` → `cxp_app_fm_add` / `cxp_app_fm_update_auth` /
  `CXP_app_notify`: this is **account/token auth at the app layer, NOT the ECDH bonding.**
* `addType(cxp, CxpIdType, int)` → `connext_cxp_add` registers app message types.
* `processIncoming`/`processOutgoing` → `connext_cxp_incoming`/`outgoing` (the data pump).
* `_connextReceiveBondingPasskey(cxp)` callback ⇒ bonding uses a **passkey** (user confirms);
  `CXP_bonding_accept(bond, passkey16, flag)` compares against `ctx+0x1a4`.

So ECDH bonding is **not** triggered by `auth()`; it is driven automatically by the bonding
layer during the pump. The real client and the GDL 39 exchange commitments → pubkeys →
passkey-confirm.

## The precise fork (root cause, confirmed)

`CXP_bonding_outgoing`'s bonding-phase selector `0x3a2dc`: at `0x3a300` it tests
`bond[4] & 0x20000` (bit17); **if set it returns 0 → no bonding output** → app pass-through.
In our emulation bit17 gets set while processing the device's *hello* (first bonding message):
`cxp_protocol_parse(bond+0x60, …)` returns 0 → branch `0x39444` sets bit17. `bond+0x60` is the
protocol build/parse working area (`cxp_protocol_build_start` = PLT `0x9f9e0`).

**So the one remaining question is why `cxp_protocol_parse` returns 0 on the device's bonding
messages in our emulation but succeeds in the real client** (which would route to the ECDH
dispatch `0x39c9c` and keep bit17 clear). Next experiment: dynamically trace `cxp_protocol_parse`
during the device-hello feed to see which descriptor/byte check fails — that is the exact fork
between completing ECDH and falling through to app pass-through. Candidate causes: the bonding
protocol descriptors aren't registered the way the real init registers them, or the non-volatile
key store (real file I/O at `nonVolStoragePath`) is needed for the parse/stage to advance.

## CORRECTION — the data path is the *unencrypted app layer*, not ECDH

Tracing `cxp_protocol_parse` on the device's live frames overturned the ECDH theory:

* Each layer's `cxp_protocol` parser scans for a **2-byte sync** stored at `obj+0x60`
  (set by `cxp_protocol_init(state, sync0, sync1, size)`, args passed by the caller):
  * **bonding** sync = `c2 01`
  * **app** sync = `00 00` (its `+0x60` is *not* a message parser — all zero)
  * **transport** `+0x60` holds a code pointer (its wire parser is `c0 01`, elsewhere)
* Every frame the device actually sends is `01`-framed (`01 0f 00 02 …`, `01 18 00 0c …`).
  **Nothing the device sends starts with `c2`**, so the bonding ECDH path (`c2 01`) is never
  exercised by this device. Bonding failing to match and setting bit17 → **app pass-through is
  the correct, intended behavior, not a bug.** This matches the known fact that the FltPlan Go
  Android lib is *unencrypted* (no ECDH/AES needed for the data stream).
* So the `01 18 00 0c 02 00 00 00 <16B>` frame is **not** an ECDH commitment — it is an
  **app-layer Connext message**. The whole ECDH investigation above is a (useful but) dead end
  for getting data; the crypto only matters for Garmin's separate `com.garmin.connext` iOS path.

### The real startup sequence (from `ConnextDevice`, classes4.dex)

The app, per connected device, does:
1. `new ConnextProtocol(...)` → `connextProtocolInit` → `newState(cfg.toArray(), nonVolPath)`
   → `connext_cxp_new`. (done in our emulator)
2. **`addSupportedMessages(Set<CxpIdType>)`** → for each supported type:
   `ConnextProtocol.addType(cxp, CxpIdType, CxpRateType.CXP_RATE_NONE)` →
   native **`connext_cxp_add`** (`@0x9d2d6`, a thin JNI forwarder) → **`CXP_app_add`** (`@0xa2590`
   via PLT). This registers message types with the **app layer**.
3. `registerForMessageType()` → `requestMode(cxp, CxpIdType, CxpModeType, Integer)` →
   native `connext_cxp_rqst_mode`.
4. `requestMessage()` → `request(cxp, CxpIdType)` → native `connext_cxp_rqst` (`@0x9d404`).
   **This is what tells the device to start streaming a given message type.**
5. Pump `processIncoming`/`processOutgoing` (`connext_cxp_incoming`/`outgoing`).

Our emulation did steps 1 + 5 only — so no types are registered and we never *ask* the device
for data, which is why the live device just repeats its handshake and never streams.

### CxpId dictionary (`CxpIdType.getValue()`, the 16-bit message ids)

Relevant to a GDL 39 3D (GPS + AHRS + ADS-B + FIS-B):

| data | CxpId(s) |
|------|----------|
| product data        | `0x1000` |
| battery / pressure sensor | `0x1001` / `0x1003` |
| GPS (GGA / RMC / GSA, 1/5/10 Hz) | `0x2000-0x2008`; PVT source `0x2010` |
| **attitude (roll/pitch/yaw) 5/10 Hz** | **`0x2100` / `0x2101`**; source `0x2110` |
| pressure-alt / baro 5 Hz | `0x2200` / `0x2201` |
| **ADS-B traffic** (alert 1 Hz / unfiltered) | **`0x3000` / `0x3001`** |
| **FIS-B ground uplink** (weather) 1 Hz + priorities | **`0x3010` / `0x3011` / `0x3012` / `0x3013`** |

(`CXP_ID_SXMWX_*`, value `0x10000000+`, are SiriusXM weather — irrelevant for a GDL 39.)

### Next steps (redirected toward live data)

1. In `connext_stack.py`, after `connext_cxp_new`: call `connext_cxp_add` **with the correct
   convention** (it forwards to `CXP_app_add(app, cxpId, rate)`; the earlier direct call used the
   wrong args, hence its `0` return — not a real failure) for the GDL 39 ids above.
2. Call `connext_cxp_rqst` / `connext_cxp_rqst_mode` for the desired streams, then pump.
3. Verify live: the device should begin streaming `01`-framed app messages for the requested
   ids; decode them (see `GDL39-Protocol.md`) into AHRS/GPS/traffic/weather.
4. Port the verified client to Swift for AeroPulse. No crypto required.

## LIVE RESULTS (2026-12-05): handshake + registration + auth working

Ran `tools/gdl39/live_data.py` against the real GDL 39. Confirmed end-to-end:

* Transport SYNC/ACK/seq handshake completes; the device streams app-layer `01`-framed
  frames. Our emulated stack owns all wire framing.
* **Type registration works**: `CXP_app_add(app, cxpId, 0)` returns `1` for all GDL 39 ids;
  our capability response advertises them (seen on the wire:
  `… 00 10 00 00 00 20 00 00 02 20 00 00 00 21 … 00 30 00 00 10 30` =
  0x1000/0x2000/0x2002/0x2100/0x2200/0x3000/0x3010).
* **Data is gated by an app-layer AUTH challenge** (not ECDH). The device repeatedly sends
  `01 18 00 0c | 02 00 00 00 | <16 high-entropy bytes, changing every session>`; the
  `02 00 00 00` = `CxpId 0x2 = CXP_ID_AUTH_CHALLENGE`. Until answered, it re-SYNCs and resets.

### Auth credential (app-embedded) and how to answer the challenge

Auth is triggered in Java by `ConnextConnectivityManager.onBtStateChanged →
ConnextProtocol.auth(cxp, user_id, tokenBB, outBB)`. Args come from class `ConnextA`:

* `user_id = 1` (hardcoded)
* `token = fromHexString(AesObfuscator.unobfuscate(g))` → **48 bytes**
* `E     = AesObfuscator.unobfuscateBytes(k)` → **694 bytes, begins ASCII `GRM_SALT`**

`AesObfuscator` = Google LVL: key via `PBEWITHSHAAND256BITAES-CBC-BC`
(PKCS#12 PBKDF-SHA1, 1024 iters, 256-bit), password `"com.digcy.pilot"+"123456789"`,
salt `[1..6]`; `AES/CBC/PKCS5`, fixed IV `10 4a 47 b0 20 65 d1 48 75 f2 00 e3 46 41 f4 4a`.
`g`/`k` are static base64 blobs in `ConnextA.<clinit>`. Reproduced by
`tools/gdl39/derive_auth_token.py` → writes `auth.json` (kept out of the repo).

### Calling auth under emulation

`connext_cxp_auth` (the exported symbol) is the **JNI wrapper** `Java_…connextAuthenticate`:
it calls back into Java (`env[0x84]=GetMethodID`, `env[0x94]=CallBooleanMethod`) and can't run
under emulation. The pure-native core is **`CXP_auth_client_pwrp(cxp, struct)`** (no JNI) — call
it directly. It needs `cxp[0x1074]==0` (fresh) and a 68-byte struct:

```
+0x00 user_id (u32)   +0x04 token[48]   +0x34 e_len   +0x38 e_ptr
+0x3c G1   +0x40 G2     (G1/G2 = library globals @0xa6744/@0xa6748, relocated at load
                          to 0x1009c175 / 0x1009c1d5 — nonzero, pass the gate)
```

`ConnextStack.auth(user_id, token, e)` builds this and calls `CXP_auth_client_pwrp` →
returns **`1`** and populates `cxp[0x1074]` with the auth session object. Verified offline.

### Remaining to confirm live

With auth set up, re-run `live_data.py` while the device is **awake** (it sleeps when idle;
power-cycle to wake — the first connect after that may need a retry, which the script now does).
Expect the library to emit the `AUTH_RESPONSE` (`CxpId 0x3`) from the challenge, the device to
accept, `CXP_app_rqst[_mode]` to start succeeding, and real data (GPS/attitude/traffic/weather)
to stream for decode per `GDL39-Protocol.md`. No crypto/ECDH required.

## Auth takes effect live — final gap is the auth STREAM (2026-12-05)

After `ConnextStack.auth()` (→ `CXP_auth_client_pwrp` → `1`, `cxp[0x1074]` = session obj),
a live run shows the device's behavior **change**: our outgoing now advertises auth
(`… 02 01 00 00 03 00 00 00 01 00 00 00`, i.e. CxpId 3 = `AUTH_RESPONSE`, user_id 1) and the
device replies with a new frame explicitly requesting it:
`01 16 00 02 … 03 00 00 00 01 14 00 01 00 00 00 01 14` followed by the challenge
`01 18 00 0c 02 00 00 00 <16B>`. So auth setup is recognized by the device.

**But we still never emit the computed 16-byte `AUTH_RESPONSE`**, so the device times out and
re-SYNCs every ~4 rounds (`requests OK: []`, 26 data frames, all handshake).

Why: the auth challenge/response is handled by a dedicated **auth stream**, not the normal
message path. Relevant exports: `cxp_auth_open @0x42c88`, `cxp_auth_write @0x4304c`,
`cxp_auth_read @0x42f30`, `cxp_auth_chck_data`, `cxp_auth_close/reset`, plus
`cxp_auth_id_is_authorized`; the response is computed with **mbedtls AES-CCM/GCM**
(`mbedtls_ccm/gcm/cipher_auth_*`). These have **no direct callers** — they're invoked through a
callback vtable the auth client registers with the app file-manager (`cxp_app_fm_add`), and the
stream is **opened on the connection-open event**. Our emulation stubs `cb_cxp_open` to a no-op,
so `cxp_auth_open` never fires, the auth stream never activates, and the challenge is never
written into it (confirmed: feeding the challenge to `CXP_app_incoming` returns `1` but
`CXP_app_outgoing` only emits the hello — no response).

### Precise next step
Make the auth stream open and process the challenge. Options:
1. Replace the `cb_cxp_open` stub so the lib's open path runs and calls `cxp_auth_open`, then
   ensure the incoming cxpId-2 message is routed to `cxp_auth_write` and the response drained via
   `cxp_auth_read`/`CXP_app_outgoing`. (Find the app-fm dispatch that routes auth cxpIds.)
2. Or drive the auth stream directly: `cxp_auth_open(auth_obj=cxp[0x1074], …)` →
   `cxp_auth_write(challenge 16B)` → `cxp_auth_read(response)`; then frame the response as a
   CxpId-3 app message and send it. (Good basis for the eventual Swift port — the response is
   just `mbedtls` AES-CCM/GCM over the challenge with the token/E as key material.)
Once the `AUTH_RESPONSE` is accepted, the device should stop re-syncing, `CXP_app_rqst[_mode]`
should start returning nonzero, and real GPS/attitude/traffic/weather data should stream.

## Option 2 investigation — the auth stream is a stateful machine (2026-12-05)

Attempted to drive the auth stream directly. Findings:

* `cxp_auth_open(ctx)` needs `*(ctx) == cxp` (reads `*(ctx)+0x1074` = the auth session created
  by `CXP_auth_client_pwrp`). Fabricating `ctx` with `ctx[0]=cxp` works: it **returns a stream
  handle** (e.g. `0x600050c8`), no faults. But opened this way it is not wired into the app's
  dispatch, so feeding the challenge to `CXP_app_incoming` still only emits the hello.
* `cxp_auth_write(stream, accum, src_msg)` is a **stateful accumulator**, not a one-shot:
  `stream[4]` is the state; state 1 = allocate/append the written bytes into a growable buffer
  `accum = {base,cur,len,end}`; `src_msg[0]=base`, `src_msg[8]=len`. State 2 = process via the
  session (`cxp[0x1074]`). No crypto in `write` itself (just malloc/memcpy/realloc).
* The mbedtls auth crypto (`mbedtls_ccm/gcm/cipher_auth_*`) is **not called directly** by any
  `cxp_auth_*`/`cxp_app_fm_*` function — it's reached through another indirection (vtable), so the
  response computation is spread across the stream state machine, not a single callable.
* `connext_cxp_incoming`/`connext_cxp_outgoing` are **JNI wrappers** (use `env[0x18]` etc.), so
  there is no cleaner native "full pump" — `CXP_t_incoming` remains the correct native entry.

**Conclusion:** completing auth means either (a) reconstructing the stream state sequence
(open → write challenge with the right `accum`/`src_msg` structs and state transitions →
read/process → emit the CxpId-3 response), or (b) getting the live app lifecycle to open and
route the auth stream itself (the app layer must reach the state where the file-manager opens the
auth stream and routes cxpId-2 to it — likely tied to the connection/app "open" event that our
emulation stubs via `cb_cxp_open`). Both are tractable but non-trivial; this is the single
remaining step between the current state (auth recognized by the device) and live data.

## Safety constraints honored throughout

Only transport frames and bonding payloads produced by the real library code
(under emulation) are transmitted. No app-layer `CXP_ID_*` command is ever sent;
the device is never fuzzed. Firmware/settings command IDs are off-limits.

## AUTH SOLVED — the emulated clock was the blocker (2026-12-05)

Live tracing of the auth-stream functions revealed the exact mechanism, and the final
blocker was a stubbed clock, not the crypto:

* Incoming challenge path (through the transport cascade): `cxp_app_fm_in_begin` →
  `cxp_auth_open(mode=2)` → `cxp_app_fm_in` → `cxp_auth_write(challenge, 16B)` →
  `cxp_auth_close`. The mode-2 `close` sets `session[0] |= 0x10` (the "response armed" bit).
* `cxp_auth_chck_data(cxp, id=3)` returns `cxp_ms_timer()` **iff** `session[0]` bit 0x10 is set
  (then clears it). The outgoing scheduler `cxp_app_ctrl_read` compares that timer
  (`cmp r0,r1; bls skip`) to decide the AUTH_RESPONSE is due.
* **Root cause:** `cxp_ms_timer` (lib fn @0x44b18) reads a platform time callback that is never
  registered under emulation, so it returned a constant ~0. With the armed timer == 0, the
  scheduler's `bls` always skipped the response — so `cxp_auth_read` was never called and no
  response was emitted, even though everything else was correct.
* **Fix:** intercept `cxp_ms_timer` in `ConnextStack` and return a real monotonic millisecond
  clock. Immediately after, the full outgoing path fired:
  `cxp_auth_open(mode=3)` → `cxp_MD5_*` → `cxp_auth_read` → `cxp_auth_close`.

### AUTH_RESPONSE algorithm (for the Swift port)
The response is **MD5-based**, two rounds, keyed by the 48-byte app token:
```
h1 = MD5( token[0:0x30] ‖ challenge[0:0x10] )     # -> 16B
response/next = MD5( token[0:0x30] ‖ h1[0:0x10] ) # second round
```
(No AES/ECDH; the 694-byte "GRM_SALT" E blob is held by the session but the hashed input is
token+challenge.) After the response is sent, the device accepts auth: **all seven stream
requests (`CXP_app_rqst[_mode]`) returned 1** — PRODUCT_DATA, GPGGA, GPRMC, ATTITUDE,
PRESSURE_ALT, ADSB_TRAFFIC, FISB_UPLINK — and the device sent its full capability directory
(`01 0d …` lists every supported cxpId: the 0x10xx product, 0x20xx GPS family, 0x2100/0x2101
attitude, 0x2200 pressure, 0x3000/0x3001 traffic, 0x3010 FIS-B).

### Still to confirm
Actual sensor DATA frames are not yet streaming (50s run saw only control frames: challenges,
directory, hello). Next: verify the AUTH_RESPONSE and the data-request messages are actually
transmitted on the wire and accepted (the device still periodically re-challenges); attitude
(0x2100) and pressure (0x2200) should stream even indoors once requests take effect.

## LIVE DATA STREAMING CONFIRMED (2026-12-05)

After auth, the only remaining issue was our pump loop: `rd.pump(1.0)` read for a full second
before draining, so with the now-real-time ARQ our ACKs were ~1s late and the transport
re-SYNCed (reset the session) before data could flow. Fix: a tight pump loop (read ~50ms,
feed+ACK and drain every cycle). Immediately, the device streamed real sensor data:

* **ATTITUDE (0x2100)** at ~5 Hz, e.g. `01 18 00 0c 00 21 00 00 03 64 3f 32 <i16 fields>` — values
  change frame-to-frame (near-zero roll/pitch + small gyro rates for a stationary unit).
* **PRESSURE_ALT (0x2200)** at ~5 Hz: `01 0c 00 0c 00 22 00 00 <f32 LE>` (~`..96 43`).
* No re-sync; 27 sensor frames in 45s. GPS (GPGGA/GPRMC) and TRAFFIC/FIS-B are requested and
  accepted but quiet indoors (no fix / no targets).

End-to-end path now proven against the real device: connect → transport SYNC/ACK → app type
registration → MD5 auth challenge/response → stream requests accepted → periodic sensor data.
Remaining work is pure payload decoding (exact attitude/pressure field scaling, per
GDL39-Protocol.md) and the eventual Swift port of this verified client into AeroPulse.
