# METARs (iOS)

See [docs/DATA_SOURCES.md](docs/DATA_SOURCES.md) for every external data source, how and how often it is pulled, sizes, and what is cached on the phone.

A simple SwiftUI app that shows current METARs from aviationweather.gov.
You can add or remove stations, pull to refresh, and see a VFR/MVFR/IFR/LIFR badge.

## Build (no Mac needed)
Every push builds the app on GitHub's macOS runners.
- Success: a new **Release** appears with `METARs.ipa` attached.
- Failure: an **Issue** is opened with the compiler errors.

## Install on your iPhone (Windows PC)
1. Install **iTunes** (the apple.com version, not the Microsoft Store one) and **Sideloadly**.
2. Download `METARs.ipa` from the latest Release.
3. Plug in the iPhone, drag `METARs.ipa` into Sideloadly, enter your Apple ID, and click Start.
4. On the iPhone, go to Settings > General > VPN & Device Management, trust your Apple ID, then turn on Settings > Privacy & Security > Developer Mode.
5. With a free Apple ID the app stops working after 7 days. Re-run Sideloadly to refresh it.
