# Rest Mode & Circadian Rhythm (SRI)

Both Rest Mode and Circadian / Sleep Regularity metrics run in pure Rust inside `crates/oura-summary` with zero proprietary ML models, so the web dashboard and native iOS app always render the same state and numbers.

## 1. Rest / Illness / Travel Mode (`rest_mode.rs`)

### Persistence
Rest periods live in a sidecar JSON file `rest_mode.json` next to `oura.db` (same convention as `profile.json` and `bedtime_overrides.json`):

```json
[
  {
    "id": "rest-1735700000000",
    "start_day": "2026-12-30",
    "end_day": null,
    "reason": "sick",
    "note": "Fever and sore throat"
  }
]
```

Valid reasons: `sick`, `injured`, `travel`, `rest`. `end_day: null` means the period is ongoing. Both `start_day` and `end_day` are inclusive local calendar days (`YYYY-MM-DD`).

Starting a new ongoing period automatically closes any earlier ongoing period on `start_day - 1`, and starting an ongoing period on the same `start_day` updates it in place.

### Baseline Protection & Grading Adjustments
Rest Mode never hides or alters recorded measurements — real HRV, RHR, skin temperature, sleep hours, and daytime stress readings remain visible. Instead:

- **Recovery baseline (`readiness.rs`)**: Excludes Rest Mode nights from the trailing 60-day HRV, lowest HR, and skin-temperature baseline pool.
- **Activity & Fitness (`readiness.rs`)**: Excludes Rest Mode days from the 28-day usual active calories, resting HR, and active minutes trends. On mornings inside an active Rest Mode period, `activity` and `fitness` emit `paused: true`, `score: null`, `grade: null` with a transparent note (e.g., `"Paused during Rest Mode (Sick)"`). Readiness averages the remaining active stats (requiring at least 2 stats plus a known night during Rest Mode, instead of 3).
- **Sleep Need (`lib.rs`)**: Excludes Rest Mode days from the 90-day IQR-filtered personal sleep need window (`sleep_need_s_with_rest`).
- **Sleep Score baselines (`lib.rs`)**: Excludes Rest Mode nights from `prior_main_rhr` and `prior_main_hrv` causal baselines.
- **Symptom Radar (`lib.rs`)**: Excludes Rest Mode nights from the historical comparison slice so a multi-day illness does not elevate its own baseline.
- **Daytime Stress & Resilience (`stress.rs`)**: Excludes Rest Mode days from the 30-day daytime HRV median, 30-day nocturnal HRV median, and 60-day Resilience HRV/RHR baseline pools.

### Smart Prompt
When Symptom Radar (`illness` when available from the web model, otherwise model-free `symptoms`) reports `available: true` and `traffic_light != "NO_SIGNS"`, and Rest Mode is not currently active, `build_summary()` exposes:

```json
"suggest_rest_mode": true,
"suggestion_reason": "Major signs on Symptom Radar (2026-12-30) — consider Rest Mode to pause activity penalties and protect your baselines."
```

## 2. Circadian Rhythm & Sleep Regularity (`circadian.rs`)

All circadian metrics evaluate the trailing 14-day rolling window ending on the latest recorded wake day.

### Sleep Regularity Index (SRI, 0–100)
Computed at 5-minute epoch resolution (`288` epochs per local day) from all dated sleep windows (main sleeps and naps):

$$\text{SRI}_{0\text{–}100} = 100 \times \frac{1}{288 \cdot |P|} \sum_{(d, d+1) \in P} \sum_{j=0}^{287} \mathbb{1}[s_{d,j} = s_{d+1,j}]$$

where $P$ is the set of valid consecutive day pairs in the 14-day window (both day $d$ and day $d+1$ have a recorded main sleep of at least 3 hours, preventing unworn days from masquerading as 24 hours awake). Requires `|P| ≥ 5`; otherwise `sri.available` is `false`.

- Equivalent to Phillips et al. (*Sci Rep* 2017) `−100..+100` index via `2 × SRI_pct − 100`.
- Graded on the standard Tracen scale: `S ≥ 95`, `A ≥ 85`, `B ≥ 75`, `C < 75`.

### Circular Midpoint, Variability & Social Jetlag
Clock times (minutes past local midnight, `0..1440`) are converted to unit-circle angles $\theta = 2\pi t / 1440$ to compute circular mean and circular standard deviation ($\sigma = \sqrt{-2\ln R} \cdot 1440 / 2\pi$), ensuring schedules straddling midnight (e.g., `23:45` and `00:15`) average to `00:00 ± 15 min`.

- **Weekday nights**: Sun–Thu night (Mon–Fri wake date).
- **Weekend nights**: Fri–Sat night (Sat–Sun wake date).
- **Social jetlag**: Signed circular difference `weekend_midpoint − weekday_midpoint` in minutes (positive = sleeping later on weekends). Requires at least 2 weekday and 2 weekend non-rest nights.

### Nocturnal Temperature Nadir ($T_{\min}$) Proxy
Uses **only** `sleep_temp_event` (never generic `temp_event`). For each night in the 14-day window with at least 12 valid readings (`25–42 °C`) spanning at least 1.5 hours inside a ≥ 3-hour sleep window:

1. Bin samples into 5-minute slots (median per slot).
2. Apply a centered 35-minute (7-bin) moving average across occupied bins.
3. Trim the first and last 15 minutes (3 bins) to suppress sleep-onset warming and wake-removal artifacts.
4. Select the minimum smoothed bin as that night's $T_{\min}$ proxy.

Reports the circular median clock time (`≥ 3` valid nights) and 14-day drift (`≥ 4` valid nights, circular median of the second half minus the first half). Note that peripheral skin temperature differs in phase from core body temperature, so this is presented transparently as a circadian phase proxy.

### Adaptive Bedtime Window
Anchored to the wearer's habitual circular sleep midpoint (excluding Rest Mode nights when `≥ 3` regular nights exist) and personalized sleep need (clamped to `7–9 h`):

- Center = `habitual_midpoint − sleep_need / 2 − debt_shift`
- `debt_shift`: `0 min` at `≤ 60 min` sleep debt, ramping linearly by `(debt − 60) / 6` up to `60 min` earlier at `≥ 420 min` debt, rounded to 5 minutes.
- Window = `center ± 22.5 min` (45-minute range), rounded to 5-minute marks.
