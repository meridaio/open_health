# iOS stability pass (build 26)

The diagnostics from build 25 establish repeated storage failures and interrupted
sessions, not fourteen confirmed crashes. The app now labels the evidence rather
than inferring a cause from a missing termination callback.

## Changes

- Diagnostic summaries, original detailed exports, lifecycle records, operation
  IDs, stage timings, process footprint, disk availability and MetricKit reports.
  Local retention reserves room for a 2 MiB live segment within a 32 MiB budget;
  the pending write queue holds at most 256 records. Authentication traffic and
  nearby-device identities are excluded from routine logging.
- System SQLite throughout the iOS process. Read-only summary opens do not mutate
  bundled data. Each received batch and its cursor commit together with FULL
  durability; failures retain operation names and primary/extended SQLite codes.
  The app preserves data after errors and exposes an explicit integrity check.
- One database work owner, cancellable analysis generations, safe reset, background
  pause, foreground resume, and explicit Rust interruption on transport closure.
  GATT writes have a ten-second deadline; all BLE mutable state is confined to
  the delegate queue. The sync sheet can be dismissed or the sync paused.

No health-data schema columns were changed. Two indexes are built on the first
writable open after upgrading; a large existing history can make that first
initialization slower.

## Automated validation

Run Rust tests:

```sh
cargo test -p oura-core -p oura-summary --lib
```

Rebuild the matching FFI library, Swift and headers:

```sh
bash apps/ios/build-xcframework.sh
```

Generate the project with `xcodegen generate`, then run the OuraApp scheme's tests on an
arm64 iPhone simulator.

Tests cover Rust cancellation during authentication, exclusive work ownership, cancelled
generations, session classification, and bounded log rotation. Transaction rollback
is tested with `oura-store` in open_oura.

## Physical-device acceptance still required

On an iPhone with a real ring, validate pause/resume during scan, transfer, and
transaction commit; repeated foreground transitions; Bluetooth-off/disconnect; protected-data transitions; unavailable storage;
and recovery after a process kill. Verify last committed cursors and event counts
across interruptions, and that ordinary background sessions are not called crashes.

Measure whole-app peak footprint and UI responsiveness on the actual 1.7M-event
history. Keep matching Release dSYMs with any distributed build. No release was published.

## Results for build 26

- 29 Rust tests passed (5 FFI/core, 8 storage, 16 summary).
- The simulator build succeeded.
- The rebuilt Rust iOS archive does not define another SQLite implementation.

These results were recorded for build 26 and have not been repeated since. The paired iPhone
was unavailable, so physical ring tests were not performed.
