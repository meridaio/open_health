# Two clients, one core — keep them in sync

open_health has **two user-facing clients that render the same health data**. When you
add or change a feature, you almost always have to touch **both**. This is the map.
(There is no Android client; don't mirror changes for one.)

| | Web dashboard | Native iOS app |
| --- | --- | --- |
| Where | `dashboard/web/` (vanilla HTML/CSS/JS) served by `crates/oura-cli/src/dashboard.rs` | `apps/ios/OuraApp/` (SwiftUI) on `crates/oura-core` (UniFFI) |
| Entry | `oura dashboard` → `http://127.0.0.1:8090` | `apps/ios/OuraApp/build_run.sh` |
| Render code | `app.js`, `styles.css`, `index.html` | `OuraApp.swift` (tabs, routes, ring), `HomeView.swift`, `Readiness.swift`, `Reports.swift`, `Components.swift`, `Theme.swift`, `Sky.swift`, `RingKey.swift`, `ChartScrub.swift` |
| Models run via | Python torch runners (`tools/run_*_model.py`) | none, by design (see "Web-only" below) |

## The one shared brain: `crates/oura-summary`

`oura_summary::build_summary()` computes **the summary JSON both clients render** —
vitals, per-night stats, the digest, the MET activity profile, steps/kcal, device health. The
web calls it in `dashboard.rs`; iOS calls it through `oura-core`'s `summary_json()`
FFI. The models are injected via the `ModelRunner` trait (web: `PythonRunner`; iOS:
`NoModelRunner`, which leaves the model fields null).

The non-model math is the **ported ecore ground truth** from open_oura's `oura-analysis`
crate (`ported::{spo2, temperature, metabolic, baseline}`): SpO₂ calibration, nightly skin
temperature, Schofield BMR (→ `total_kcal`), Jackson VO₂max, steps→distance, and the
annealing-EMA personal baseline behind each vital's `delta_pct`. Add a new derived
metric there once and both clients receive it in the JSON.

**So the rule of thumb:**

- **A new computed metric / field** → add it once in `oura-summary` (`build_summary`). Both
  clients receive it in the JSON. Then render it in **`app.js` and `OuraApp.swift`**.
- **A new visualization / UI** (no new data) → do it in **both**.
- **A new model** → web only: add a `tools/run_*_model.py` and call it from `PythonRunner`.

## Feature ↔ feature correspondence

| Feature | Web (`app.js`) | iOS (`OuraApp.swift`) | Data (JSON key) | Model |
| --- | --- | --- | --- | --- |
| **Readiness and its five graded stats**, with the last seven mornings | `renderReadiness` | `GradeHero`, `StatStrip` (HomeView.swift), `ReadinessView` (Readiness.swift) | `readiness` | — |
| **Daytime stress** (awake sedentary HRV timeline + 4-zone breakdown) | `dayCard` strip, `openDayPage`→`stressSection` | `DaytimeStressHomeCard`, `DaytimeStressDetailView`, `DaytimeStressSection` (`StressView.swift`) | `stress` | — (open Rust, `stress.rs`) |
| **Resilience** (14-day daytime strain vs. overnight recovery, tiers + grade + trend) | `renderResilience` | `ResilienceHomeCard`, `ResilienceCard`, `ResilienceDetailView` (`StressView.swift`) | `resilience` | — (open Rust, `stress.rs`) |
| Digest headline | `load()` digest | `HomeView` digest | `digest` | — |
| Vitals (HRV/RHR/temp/SpO₂) | `renderTiles` / `VitalCell`-like | `VitalCell` (HomeView.swift) | `vitals`, `nights[]` | — |
| **Unified day (night + activity)** | `renderDay`, `dayCard` | `HomeView` night and activity cards | `nights[]`, `activity*` | — |
| **Full-page sleep report** (polysomnograph + clinical metrics + interpretation) | `openDayPage`→`sleepReport`, `polysomnograph`, `hypnoSvg` | `DayReportView`→`SleepReport`, `Polysomnograph` (Reports.swift) | `nights[].{stages_full,series,metrics}` | our own (`crates/oura-sleep`) |
| **Sleep debt** (14-day total + cumulative debt / total sleep detail) | `renderSleepDebt`→`openSleepDebt` | the Rest stat in `ReadinessView`→`SleepDebtDetail` | `sleep_debt`, grouped by wake date including naps | same as the sleep report |
| **Full-page activity report** (24h MET profile + intensity metrics) | `openDayPage`→`activityReport`, `metProfileSvg` | `DayReportView`→`ActivityReport`, `MetProfile` (Reports.swift) | `activity_profile`, `activity_daily` (web also `activity`) | — (detected sessions are web-only) |
| **Sleep stages**: one chart in 5-minute blocks, with the night's average confidence in the closing summary | `sleepSection` stage lane, `sleepInterpretation` | `Polysomnograph` stage lane, `SleepReport.findings` | `nights[].{stages_5min,staging_confidence_pct}` | `crates/oura-sleep` (shared Rust, no runner) |
| **Sleep score** with its parts, each graded | `sleepScoreCard`, `dayCard` | `GradeHero` and `SleepScoreCard` in `SleepReport` | `nights[].sleep_score` | — |
| Stage breakdown | `stageBar` | `StageBreakdown` | `nights[].{deep,light,rem,wake}_pct` | same as the sleep report |
| **Autonomic recovery by stage** (mean HR/HRV in deep/light/REM) | `sleepReport` autonomic grid | `SleepReport` `autonomicGrid` | `nights[].autonomic` | — (needs a hypnogram) |
| **Cardiovascular age** | `renderCardio` | not on iOS | `cardio` | CVA |
| **VO₂max estimate** | `renderCardio` | `ReadinessView` | `fitness.vo2max` | — (Jackson, model-free) |
| Movement ridge | `ridgeSvg` | `MovementRidge` | `activity_profile` | — (MET, model-free) |
| **Detected activity sessions** | `openActDetail` (session) | not on iOS (it records its own workouts, below) | `activity` | AAD |
| **Symptom radar** | `renderIllness` | `IllnessCard` in `ReadinessView`, and on the home when there are signs | `symptoms`; web prefers `illness` when present | Web: illness model · iOS: model-free |
| Steps / active calories / **distance** | activity report stats | activity day stats | `activity_daily` (incl. `distance_m`) | — |
| Previous days browser | `openDaysBrowser` → `openDayPage` | `AllDaysView` → `DayDetailView` | day keys | — |
| Device & data health | `renderDevice` | `SyncView` device section and history line (the Ring tab, not the home) | `device`, `streams` | — |

## Readiness: five graded stats

`oura-summary/src/readiness.rs` scores every morning once and both clients show its `score`, `grade`
and `note` as they are. Readiness is the plain average of the stats that are known, and needs the
night itself plus at least three of them.

| Stat | Reads |
| --- | --- |
| Sleep | the night's sleep score |
| Rest | sleep debt over 14 days |
| Recovery | HRV, lowest heart rate and skin temperature against up to 60 earlier nights |
| Activity | steps and active energy on the last finished day, so mornings don't start at zero |
| Fitness | lowest overnight heart rate and active minutes over 28 days |

Grades: S from 95, A from 85, B from 75, C below. This is not Oura's Readiness; the module's header
says which cut-offs are published and which are our own. `tools/score_readiness.py` is a separate
experiment that no client uses.

## The day is one unit — pair night + activity by *wake date*

Both clients render **one "day" = last night's sleep + that day's activity**, drillable
into either half and browsable back through previous days. The hero on each home screen is
the most recent day; "show all N days" (web: `openDaysBrowser`; iOS: `AllDaysView`) opens
the rest, each as a combined night+activity detail.

The **pairing rule matters and must stay identical across clients**: nights are labelled by
their **onset** date (the evening you went to bed), so an overnight sleep that crosses
midnight belongs to the *next* day's morning. A day `D` pairs with the sleep you *woke from*
on the morning of `D` — the night whose **wake date** is `D`, not whose onset date is `D`.
This lives in `wakeYmd()` (web `app.js`) and `Summary.wakeYmd` (iOS `Models.swift`); keep the
two in lockstep. `nightForDay`/`night(forDay:)` pick the longest in-bed night for a morning so
a nap doesn't shadow the real sleep.

## Where the clients diverge

- **Home layout**: same day-unit model everywhere, but iOS has its own look (a day or night sky,
  translucent panels, native Liquid Glass controls) while the web uses its teal/card theme. The letter
  grades and their colors are the same in both. Match
  *data/features*, not pixel-for-pixel layout. iOS has Today, Sleep, Workouts and Ring tabs, and pushes detail views on each
  tab's `NavigationStack`, the web uses stacked `<dialog>`s.
- **Ring battery**: both mark it low under 20%. iOS shows it on the Ring tab and as a ring
  around the home's top-right sync button, turning red under 10%; the web shows a percentage in the toolbar.
- **Day and night**: iOS switches between its day and night looks at local sunrise and sunset
  (`Sky.swift`), whatever the phone's dark mode says. It uses the last known location once location
  is allowed for runs, and 7:00 to 19:00 without one. The web follows the browser's light/dark setting.
- **Chart scrubbers**: web has a hover crosshair; iOS uses touch scrubbers on both the sleep
  (`Polysomnograph`) and activity (`MetProfile`) charts — same idea, adapted to the input. On iOS a sideways drag or a short hold
  scrubs and a vertical swipe scrolls the page (`ChartScrub`).
- **BLE sync**: iOS syncs **natively** — `RingSync.swift` (CoreBluetooth `BLETransport`)
  drives the Rust `RingSession` FFI (`oura-core`) to authenticate + drain into a writable DB.
  The web dashboard has **no** BLE; it reads a DB produced by the desktop `oura sync`. Both
  ultimately run the SAME `oura-link` `OuraClient<T: Transport>` over a different transport
  (btleplug on desktop, CoreBluetooth-over-FFI on iOS).
  Ring 5 history payloads are coalesced into 32 KB chunks before crossing UniFFI;
  control/summary frames stay immediate, and diagnostics log only the aggregate frame/byte
  count rather than raw sensor payloads. That coalescing lives in the *client*
  (`isHistoryPayload` in Swift), not in Rust.
- **Background sync**: iOS has no unrestricted background CPU and no scheduled sync — it only
  syncs on `.onAppear` / `scenePhase == .active`, with `IdleTimerLock` keeping the foreground
  app awake mid-drain.

## Sleep stages: one shared stager

`oura-summary` stages every night that has enough pulse with our own model
(`crates/oura-sleep`, see [open-sleep-staging.md](algorithms/open-sleep-staging.md)), so the web and
iOS get the same `stages_full` with `staging_source: "open_sleep"`. Both show it verbatim: neither
client smooths or refines it. Oura's stages, where present, only feed `staging_reference`,
which neither client shows.

## Sleep metrics: two code paths, one algorithm — keep them in sync

The clinical sleep metrics (onset/REM latency, WASO, awakenings, cycles, fragmentation) are
computed **twice** and must stay identical: in Rust (`oura-summary` `sleep_metrics` /
`smooth_stages` / `count_bouts` / `count_periods`), which fills `nights[].metrics` for the
web, and in Swift (`Reports.swift` `Sleep.metrics` / `Sleep.smooth`), which iOS runs over the
hypnogram in the same JSON. If you change the smoothing window or a metric definition, change
**both** implementations.

**The hypnogram itself** comes from `build_summary`: our own model first. A night with too little
pulse for it uses NSSA on the web when the Python runner is set up, then the ring's own staging,
then an estimate from the signals. iOS has only the ring's own staging to fall back on.

**Sleep debt** is computed once, in Rust (`sleep_debt_summary`), and both clients read it from
`sleep_debt`. It groups every sleep session by wake date, including naps in that day's total,
then evaluates 14 calendar days with at least five valid days; this matches the decompiled
Android input and UI. The nightly **sleep need** is personalized like Oura's
(`SleepDebtInput.longTermSleepTimeAvgSeconds` ← the long-term `sleepTimeAvg` baseline): each
day's need is the mean of that user's daily totals over the previous 90 days,
IQR-outlier-filtered, clamped to 7–9 h, rounded to 15 min, causal (a night never sets its own
need), with an 8 h fallback below 14 valid history days. See `sleep_need_s`.

**Autonomic-by-stage** (mean HR/HRV per sleep stage) also has two implementations: Rust
`autonomic_by_stage` fills `nights[].autonomic` for the web, and `Sleep.autonomic` in Swift
does the same from the timestamped samples in the JSON (`series_t`), falling back to the
precomputed field. We expose per-stage means (esp. deep-sleep HRV) rather than an overnight
HRV "slope": nocturnal HRV is stage-driven (deep ↑, REM ↓), so a slope tracks stage order, not
recovery — which is why Oura's own app has no per-night HRV trend either.

## Known gaps

### Web-only, not on iOS

- **Everything that needs one of Oura's ML models**: cardiovascular age, detected activity
  sessions, the NSSA hypnogram and Oura's illness model. **Deliberately web-only**: the iOS app
  has no model runtime. It shows the shared hypnogram and the model-free symptom radar instead.
- **Signal-estimated hypnogram**: the web estimates stages for a night that nothing else staged.
- **Advanced & debugging**: on-ring feature toggles (`/api/feature`) and the per-type
  event stream. Profile editing is native on iOS, including optional health
  import for height, weight, date of birth and biological sex, plus optional
  export of sleep stages, heart rate, HRV, resting HR, steps, calories,
  and distance.
- **DNA explorer** (`/dna`): reads genome `*.vcf.gz` files and scores single-SNP **traits**
  against the editable `dna/catalog.json`, plus **polygenic scores** — the illustrative
  built-ins in the catalog *and* real [PGS Catalog](https://www.pgscatalog.org/) scoring
  files (`dna/scores/*.txt.gz`). Parsing/scoring is the `crates/oura-dna` crate
  (`vcf`/`catalog`/`pgs`/`score` modules); the server glue is `crates/oura-cli/src/dna.rs`
  → `dashboard/web/dna.{html,js,css}`. A genome + which scores to apply are chosen with
  selectors; a PGS ID can be fetched on demand (`POST /api/dna/fetch` → EBI) into
  `dna/scores/`. Genomes are read from a **configurable directory** — keep your large,
  private files anywhere via `oura dashboard --dna-files <dir>` (or `$OURA_DNA_FILES`);
  it defaults to the repo's `dna/files/`, while the catalog + fetched PGS scores always
  live in the repo `dna/`. PGS scoring is strict: effect+other-allele matching, strand-flip
  resolution, palindromic-ambiguous exclusion, `weight_type` (OR/HR → `ln`), and coverage
  stats — a raw sum is reported honestly (no population reference is shipped, so no
  percentile). Trait interpretation is **strand-aware** too (reverse-complement fallback for
  non-palindromic SNPs), since a GRCh38 VCF stores e.g. `rs4988235` as A/G while catalogs
  write the classic C/T. **Deliberately web-only** — it has nothing to do with ring data, so
  it does not go through `oura-summary` and is not mirrored on iOS. If it's ever wanted on
  iOS, the `oura-dna` crate is the reusable brain.

  *Whole-genome (gVCF) support:* the reader handles 30x WGS **genomic VCFs** — most of the
  genome is stored as `END=` **reference blocks**, so a single streaming pass resolves any
  trait/PGS locus inside a hom-ref block as homozygous-reference (a per-chromosome merge-join
  cursor). Without this, coverage would collapse to only the sites where the sample carries a
  variant. One 298 MB / 30x gVCF parses in ~6 s (then cached); a `pos_set` gate lets the
  ~tens-of-millions of non-target records skip all lookups. A `.snp-indel` file is the one to
  use — `list_files` classifies each `*.vcf.gz` (`snp-indel` vs `cnv`/`sv`) so the UI prefers
  the scoreable one and explains the copy-number / structural-variant files instead of
  scoring them to noise.

  *Network note:* this is the **only** outbound request in the whole app. It fetches
  **public** PGS score *definitions* on explicit user action; the genome never leaves the
  machine.

- **Blood panel** (`/blood`): tracks lab-test markers over time, reads each against its
  reference range, and surfaces the ones worth attention with plain-language advice. The
  compute — PDF import, status (in/out of range), trend across draws, which side is "concerning" per
  marker, and the attention list — is real and lives in `crates/oura-cli/src/blood.rs`;
  the front-end is `dashboard/web/blood.{html,js,css}` (each marker card is a
  reference-band sparkline in the main dashboard's graph idiom, with a full time-series +
  advice in the detail dialog). Imports are local:
  `pdftotext -layout` extracts the text, parsers normalize known SYNLAB/CUF rows, and results
  are cached by content hash in a small **SQLite `blood.db`, separate from the ring's
  `oura.db`**. **Deliberately web-only** — like the DNA explorer it has nothing to do
  with ring data, does not go through `oura-summary`, and is not mirrored on iOS.

### iOS-only, not yet on web

- **Personal runs and swims** (`RunRecorder`, `WorkoutStore`, `WorkoutsView`): GPS runs,
  indoor runs (timed without GPS, with a typed treadmill distance) and logged swims.
- **Metric / imperial units setting**: the iOS profile sheet has a global Units picker
  (`UnitSystem` in `Theme.swift`, stored under the `unitSystem` user default, defaulting to the device
  region). It converts distance, pace, run splits, elevation, open-water swims, skin
  temperature (and the illness temperature deviation, as a scaled difference), height and
  weight for display only; everything stays stored in SI. The web dashboard
  still shows metric only.
- **Recorded workouts**: GPS runs and manually logged swims (`RunRecorder.swift`,
  `WorkoutStore.swift`, `WorkoutsView.swift`), with ring metrics overlaid. They are not
  exported to Apple Health.
- **Home server backup**: encrypted backup to `crates/oura-backup-server`
  (`BackupManager.swift`, `BackupSettingsView.swift`).
- **Home & Lock Screen widgets** (`TracenWidgets` extension, `Shared/WidgetSnapshot.swift`,
  `WidgetBridge.swift`): WidgetKit Readiness & Vitals (`.systemSmall`, `.systemMedium`,
  `.accessoryRectangular`, `.accessoryInline`), Last Night Sleep with a compact stepped
  hypnogram (`.systemMedium`), and Lock Screen circular gauges for Readiness and Ring Battery
  (`.accessoryCircular`), backed by the App Group container (`group.$(APP_BUNDLE_ID)`) with
  `UserDefaults.standard` fallback when unprovisioned.
- **Run Live Activity & Dynamic Island** (`Shared/RunActivityAttributes.swift`,
  `RunLiveActivityController.swift`, `Widgets/RunLiveActivityWidget.swift`): ActivityKit
  Lock Screen banner and Dynamic Island layouts for active outdoor and indoor runs, with
  throttled updates (~3 s) and immediate pause/resume/split transitions.
- **Smart local notifications** (`NotificationManager.swift`, `ProfileSettings.swift`):
  opt-in on-device alerts (off by default) for pre-bedtime low ring battery (15%/20%/25%,
  90 min before typical bedtime or 21:00, auto-cancelled once charged above threshold),
  bedtime wind-down reminders (30/60 min before bedtime or custom time), and once-daily
  Symptom Radar alerts.

When you close one of these gaps, update this section.

## Ring clock resets → epoch-aware time mapping (two code paths)

`ring_timestamp` (ds) is a **per-boot relative deciseconds counter**: it resets to ~0
every time the ring reboots (battery drain, firmware reset). Naively anchoring every ds
to one global `max_ds`/`captured_unix` scatters older boots to wildly wrong dates (a boot
can land months in the past). The fix segments events into boot **epochs** — walk in real
sync order `(captured_unix, then insertion id)`, split on any large backward jump in ds, then use
the epoch's on-ring `time_sync` (`ring_timestamp` ↔ UTC) records as authoritative anchors.
`captured_unix` is only an epoch-selection hint and a fallback for legacy data. This
lives in **two places that must stay in sync**:

- `crates/oura-summary/src/ring_time.rs` — the shared `RingClock`; fixes night/activity/
  movement **dates for both clients** at once.
- `tools/epoch_time.py` (helper) used by `tools/run_activity_model.py` and
  `tools/run_sleep_model.py` — the **web** on-model session/hypnogram times.

## Sleep windows follow the ring

A night starts and ends where the ring's own `bedtime_period` says it does.
`oura-summary::normalize_bed_periods` only joins periods at most an hour apart, since a
brief awakening can split one night into two records. Sensor packets after the ring's end
never extend it: the ring keeps sampling pulse, SpO₂ and temperature on someone who is up,
and an earlier heuristic that treated them as sleep ran nights up to three hours past the
real wake-up. The trade-off is that a night the ring closes too early stays short until
the user corrects it with the bedtime editor.

`beds_from_sleep_signal` still recovers a night the ring staged itself, or one it never
declared or only marked with a period under an hour. A signal-only recovery never
competes with a declared period of an hour or more.

The resulting `start_ds/end_ds` is passed unchanged to the web's Python runners. Manual edits
(`bedtime_overrides.json`) apply on top, and both clients offer "reset" only on an edited
night, since an unedited one already shows the ring's window.

The polysomnograph's skin-temperature lane uses only `sleep_temp_event`. Generic
`temp_event` contains multiple device/ambient channels and must never be flattened into
the nocturnal skin-temperature series. `nights[].series.temp_span` records the actual
coverage inside the sleep window, so iOS and web leave a visible gap after the
last trustworthy sample instead of stretching or inventing a temperature collapse.

## Ring 5 extended history sync

Ring 5's `ExtGetEvent` batches are self-completing. Do not send the legacy `GetEvent`
ACK (`0x10`) afterward: the ring answers that ACK with another history burst, whose late
notifications race with the next data flush and are discarded. Extended summary result
code `0xff` is a rejected cursor, not a successful empty batch. `oura-link` now rejects
that result explicitly, and `oura-core` checkpoints zero and performs one deduplicated
recovery drain when an existing iOS database contains such a stale cursor.

A from-zero recovery may replay an older boot after the newer boot is already stored.
If that makes the selected epoch project an event more than six hours beyond its phone
capture time, both implementations fall back to the newest globally plausible
`time_sync` projection. This prevents replay fragments from fabricating future days.

Incremental pulls key off `sync_state.next_cursor` (deciseconds). After a reboot the
ring's ds restarts low, so an empty incremental fetch verifies that the event immediately
before the saved cursor still exists. If that marker is absent, the native iOS core
checkpoints cursor 0 and drains the new boot epoch automatically. This also recovers
cursors poisoned by the pre-`d409f9e` extended-envelope timestamp decoder.
The link layer also rejects any single-batch cursor jump beyond 180 days. A physical
Ring 5 validation exposed malformed tail envelopes with near-`u32::MAX` timestamps;
discarding those impossible records prevents a new poisoned cursor while preserving
the surrounding valid events and terminal summary.

## Notes from the decompiled official Android client

These are observations about **Oura's own** Android app, kept because they explain why the
shared code behaves the way it does.

The official client uses SweetBlue's reference-counted `PARTIAL_WAKE_LOCK` during BLE work.
iOS has no equivalent unrestricted CPU wake lock, so `IdleTimerLock` keeps the foreground app
awake with the same reference-count ownership semantics and reasserts the idle-timer flag
after lifecycle transitions.

Its legacy NSSA path passes the ring's `BedtimePeriodValue` directly to the
sleep-stage handler. Its newer feature-gated stateless bedtime detector instead skips
ring bedtime events and derives periods from feature-session, state-change, motion,
temperature, time-sync, and alert events at one-minute resolution. That detector's
dynamically delivered model is not embedded in their APK. The shared summary therefore
keeps the raw ring bounds alongside manually edited bounds, and otherwise only joins
adjacent bedtime segments.
