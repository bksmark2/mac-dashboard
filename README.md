<p align="center">
  <img src="Native/Assets/MacDashboard.png" width="104" alt="Mac Dashboard icon">
</p>
<h1 align="center">Mac Dashboard</h1>
<p align="center">See what’s taking up space and what’s using your Mac.</p>
<p align="center"><a href="https://github.com/bksmark2/mac-dashboard/releases/latest"><strong>Download for Mac</strong></a></p>
<p align="center"><code>Apple silicon</code> · <code>macOS 14+</code> · <code>AI-assisted development</code></p>

## Why I built it

I kept downloading local AI models, then forgetting where they’d landed or which ones were taking up all that space. I wanted to see the drive as a map, not hunt through folders one by one. Mac Dashboard started with that frustration: open Storage, see what’s taking up room, and click through to find where it actually lives. The other tools grew around that first idea.

<p align="center">
  <img src="docs/screenshots/storage.png" alt="Storage view showing six categories of demo AI models in a 217 GB storage chart">
</p>
<p align="center"><sub>Storage · Demo model library</sub></p>

## What it does

- **Storage:** See what takes up space, open folders from the chart, and review items before removing them.
- **Performance and Processes:** See CPU activity by core, memory, disk, network, and GPU readings, or inspect a running process.
- **Cleanup and Speed Test:** Review cleanup suggestions and run an internet speed test on demand.

## Why Rust and native Swift

- **Rust engine:** I wanted the app to stay light, so a separate local engine handles disk scans, filesystem change tracking, and system metrics. Storage reuses saved measurements and refreshes changed folders instead of rescanning the whole drive for each update.
- **Native macOS interface:** The UI is written in Swift with SwiftUI, AppKit, and Swift Charts. It uses native controls and reusable table cells instead of embedding a browser for the interface.
- **Cloudflare speed test:** The app measures download and upload against Cloudflare’s speed-test endpoints only when you start a test. No Cloudflare account or API key is needed. Speeds reflect the route to that service and can differ from other tests.

Mac Dashboard is open source under the [MIT License](LICENSE). Cloudflare’s service is external and is not bundled with the app.

<details>
<summary>See the Performance view</summary>

<p>
  <img src="docs/screenshots/performance.png" alt="Performance view showing ten per-core CPU charts with synthetic readings">
</p>

</details>

## Build

Requires an Apple silicon Mac running macOS 14 or later, Apple command-line developer tools with a macOS 26+ SDK, and a current stable Rust toolchain.

```sh
MACDASH_BUILD_MODE=release ./Native/build-app.command
open 'build/Mac Dashboard.app'
```

The build does not install the app. It defaults to ad hoc signing for local development. Set `MACDASH_OUTPUT_DIR` to build into a different folder.

## Privacy and permissions

The UI and engine communicate over loopback. Native requests use a randomly generated session token; no API key is required. Storage and process visibility depend on the permissions granted by macOS. A speed test contacts Cloudflare only when started and uses roughly 96 MB of data. Review selections before moving files to Trash or deleting them permanently.

## Tests

```sh
cargo test --locked
./Native/test-engine.sh "$PWD/build/Mac Dashboard.app/Contents/MacOS/macbook-dashboard-engine"
```
