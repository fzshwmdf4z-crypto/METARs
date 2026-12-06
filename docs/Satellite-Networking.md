# Satellite (carrier-constrained) networking

Lets AeroPulse pull **lightweight live weather over a carrier-provided satellite link** (iOS 26+'s
"ultra-constrained" networks — e.g. T-Mobile/Starlink, One NZ, KDDI au), while keeping heavy downloads
off the satellite so they don't run up a data bill.

## What's declared / implemented

1. **Entitlements** (`AeroPulse.entitlements`):
   - `com.apple.developer.networking.carrier-constrained.appcategory` = `[weather-8005]` —
     the category carriers read to decide which apps may use satellite data. Only the lightweight
     weather pulls go over satellite, so AeroPulse declares **weather** only. (Full list: Apple's
     `carrier-constrained.appcategory` docs.)
   - **Managed-entitlement gate:** iOS only honors the carrier-constrained entitlements — and lists the
     app under Settings → Cellular → Satellite → Apps — when the *signing profile* authorizes them,
     i.e. a **paid Apple Developer account** with the capability enabled on the `com.synalta.aeropulse`
     App ID. A **free Apple ID / anonymous sideload** signature cannot carry it, so the app won't appear
     in that list and won't be routed over satellite, regardless of this declaration.
   - `com.apple.developer.networking.carrier-constrained.app-optimized` = `true` — certifies the app is
     optimized for ultra-constrained links (it is — see the per-request gating below) and suppresses the
     per-request system permission prompt.
2. **Per-request opt-in** (`URLRequest.allowingSatellite()` in `ConstrainedNetwork.swift`): sets
   `allowsConstrainedNetworkAccess`, `allowsExpensiveNetworkAccess`, and (iOS 26.1+)
   `allowsUltraConstrainedNetworkAccess = true`. `allowsUltraConstrainedNetworkAccess` **defaults to
   false**, so a request only traverses satellite if it explicitly opts in.
3. **Applied to the lightweight live sources only** — currently METAR, winds aloft, D-ATIS, NOTAMs, TFRs
   (`Metar.swift`, `Winds.swift`, `DATIS.swift`, `NOTAM.swift`, `TFR.swift`). Heavy sources (chart tiles,
   approach plates, terrain, DOF, map imagery) do **not** call `allowingSatellite()`, so they stay off the
   satellite link — consistent with `DataSource.Policy`. To make another source satellite-eligible, change
   its `URLSession.shared.data(for: req)` to `…data(for: req.allowingSatellite())`.

## Requirements & caveats

- Built with **Xcode 26** (CI already selects it). Device: iPhone 13+ on **iOS 26.1+** with a carrier
  that offers satellite data; the per-app satellite toggle appears in **Settings** on iOS 26+.
- **Detection** (`NWPath.isUltraConstrained`, already used via `NWPathMonitor`) needs **no** entitlement;
  only *sending* data over satellite does.
- The `appcategory` carrier allow-listing is provisioned through Apple's developer portal / App Store
  distribution. On a **developer-signed / sideloaded** build the entitlements are declared but may not be
  honored by every carrier; the per-request flags + detection still function at the OS level.
- Sources: Apple "Configuring your app for ultra-constrained networks"; `carrier-constrained.appcategory`
  and `URLRequest.allowsUltraConstrainedNetworkAccess` (introduced iOS 26.1) entitlement/API docs.
