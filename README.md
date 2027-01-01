# Open Health

Your health data, on your own devices.

A native iOS app, Tracen, and local web dashboard for Oura: sleep, activity, heart rate,
HRV and long-term trends. Built with SwiftUI and Rust, with direct Bluetooth sync
and local analysis.

<p align="center">
  <img src="docs/screenshots/overview.png" width="32%" alt="Daily overview with sleep, activity and vital trends" />
  <img src="docs/screenshots/sleep.png" width="32%" alt="Sleep report with sleep stages and overnight signals" />
  <img src="docs/screenshots/activity.png" width="32%" alt="Activity report with movement, steps and workouts" />
</p>

<p align="center"><sub>iOS · Overview, sleep and activity · Real data from a Ring 5, July 2026</sub></p>

Ring communication and portable algorithms are powered by
[open_oura](https://github.com/Th0rgal/open_oura).

Forked from Th0rgal's wonderful [open_health](https://github.com/Th0rgal/open_health) repo so I could slop up my own additions. Main additions so far are:
- workout tracking
- graph readability tweaks
- letter grades for sleep, rest, recovery, activity and fitness

## Get started

**iOS** — [Build with Xcode](apps/ios/TESTFLIGHT.md) or [Xcode Cloud](apps/ios/XCODE_CLOUD.md).

**Web** — Run locally, then open [localhost:8090](http://127.0.0.1:8090):

```sh
cargo run --release -p oura-cli -- dashboard
```

With [`just`](https://github.com/casey/just), run `just --list` for shortcuts (including `just ios-personal`, `just dashboard`, and `just test`).

[Dashboard guide](dashboard/README.md) · [Algorithms](docs/algorithms/README.md) · [Architecture](docs/clients.md) · [macOS setup](docs/macos-setup.md)

MIT licensed. See [LICENSE](LICENSE).
