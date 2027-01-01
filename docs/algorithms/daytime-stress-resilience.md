# Daytime Stress & Resilience (open, on-device)

`crates/oura-summary/src/stress.rs` computes **Daytime Stress** (per-day timeline and zone totals) and **Resilience** (14-day rolling capacity) purely in Rust from the ring's synced event database — with zero proprietary Oura model files (`.pt`) and zero cloud dependencies. Both clients (the Tracen iOS app and the local web dashboard) render the exact same `stress` and `resilience` JSON blocks emitted by `oura_summary::build_summary()`.

---

## 1. Daytime Stress

Daytime Stress measures **physiological arousal** during awake, sedentary periods by tracking 5-minute HRV (RMSSD) deviations from the wearer's own rolling baseline.

### Input streams & precedence

1. **Primary (`hrv_event`, tag `0x5d`):** The firmware's own 5-minute RMSSD averages (`rmssd_ms`), placed at their unpacked ring timestamps and resolved onto wall-clock UTC through `RingClock`. Values outside `5..=300 ms` are discarded.
2. **Secondary fallback (`green_ibi_quality_event`, tag `0x80`):** When `0x5d` does not cover an awake 5-minute UTC slot, firmware-accepted green-LED beats (`quality == 1`, `300..=2000 ms`) are reconstructed backwards from the packet timestamp, deduplicated (`< 1 ms`), and converted into a 5-minute RMSSD estimate if and only if:
   - at least **15** quality-accepted beats fall in the 5-minute slot,
   - successive pairs are truly consecutive (`Δt <= 2.2 s`) so rejected beats or burst gaps never create artificial interval jumps,
   - ectopic/motion spikes (`|ΔIBI| > 250 ms`) are excluded,
   - at least **12** clean successive beat pairs remain, and the resulting RMSSD is within `5..=300 ms`.
3. **Sleep-window exclusion:** Any sample falling inside `[start_unix, end_unix]` of any recorded sleep session (main sleeps and naps) is excluded from daytime stress.
4. **Sedentary MET gate (`<= 1.8 MET`):** Physical movement suppresses HRV mechanically (sympathetic withdrawal for exercise) rather than indicating psychological or autonomic stress. Each 5-minute UTC slot checks the mean raw MET from `activity_information` (`0x50`) across the 5 minutes of that slot. Slots with mean MET `> 1.8` are rejected and counted in `rejected_active_samples`. If no MET stream is recorded for a slot, the reading is treated as sedentary so partial captures still score cleanly.

> **Collecting daytime HRV on iOS:** During BLE sync (`crates/oura-core/src/lib.rs`), `sync_inner` checks `feature_status(DAYTIME_HR)` non-fatally and enables `feature_mode::AUTOMATIC` if it is currently `OFF`. Rings already in `AUTOMATIC` incur no write, and unsupported firmware responses never fail a sync.

### Rolling baseline & fallback

For each local calendar day `D`:

- **Nocturnal HRV baseline:** Trailing 30-day median of main-sleep nightly HRV (`mornings` in `[D - 29 ..= D]`, falling back to nocturnal `hrv_event` samples if needed).
- **Daytime HRV baseline:** Trailing 30-day median of sedentary awake HRV samples (`[D - 29 ..= D]`), once at least **6** valid daytime samples (`30 min`) have accrued (`baseline_source: "daytime_median"`). Below 6 daytime samples, the daytime baseline falls back to the nocturnal HRV baseline (`baseline_source: "nocturnal_fallback"`).

### Intensity curve & physiological zones

Natural HRV variance scales with a person's baseline HRV. Letting `ref_hrv = clamp(night_baseline ?? day_baseline, 15, 150)`:

- **Dead-zone half-width:** `dead_zone = clamp(0.06 × ref_hrv, 2.0, 5.0) ms`
- **Zone threshold:** `zone_thresh = max(clamp(0.18 × ref_hrv, 4.0, 14.0), dead_zone + 1.5) ms`
- **Saturation deviation:** `sat_ms = max(clamp(0.45 × ref_hrv, 12.0, 45.0), zone_thresh + 4.0) ms`

Given `raw_stress = daytime_baseline - hrv_ms` (positive when HRV is suppressed below baseline), a symmetric piecewise-linear curve maps `raw_stress` into `intensity ∈ [0, 100]`:

| `raw_stress` | `intensity` | Zone (`code`) | Meaning |
| --- | --- | --- | --- |
| `<= -sat_ms` | `0` | **Restored** (`0`) | Strong parasympathetic dominance |
| `-zone_thresh` | `25` | Restored / Relaxed boundary | HRV clearly elevated above baseline |
| `-dead_zone` | `42` | **Relaxed** (`1`) | Mildly above baseline |
| `0` | `50` | **Relaxed** (`1`) | At personal daytime baseline |
| `+dead_zone` | `58` | **Engaged** (`2`) | Mildly below baseline (alert / focused) |
| `+zone_thresh` | `75` | Engaged / Stressed boundary | HRV clearly suppressed below baseline |
| `>= +sat_ms` | `100` | **Stressed** (`3`) | Peak physiological arousal |

Each accepted 5-minute window contributes 5 minutes to its zone (`stressed_min`, `engaged_min`, `relaxed_min`, `restored_min`) and emits `[unix_s, intensity, zone_code]` in `stress.daily[YYYY-MM-DD].samples` (retaining the most recent 30 days).

---

## 2. Resilience (14-day rolling window)

Resilience estimates capacity to absorb and recover from daily strain across a trailing **14-day window** (`[D - 13 ..= D]`), weighting recent days more heavily (`w(d) = 0.5 + 0.5 × (age / 13)`, so today carries twice the weight of 14 days ago).

### Two physiological axes

1. **Daytime stress load & restoration (`45%` weight when available):**
   - Requires at least **3** valid daytime stress days (`>= 6` sedentary windows / 30 min each) in the trailing 14 days.
   - Computes the recency-weighted daily net restoration balance:
     $$\text{balance} = \frac{(\text{restored} + 0.35\,\text{relaxed}) - (\text{stressed} + 0.15\,\text{engaged})}{\text{total\_min}}$$
   - Maps `balance` onto `0..=100` via a piecewise-linear curve (`-0.65 → 15`, `0.0 → 78`, `+0.38 → 96`, `+0.60 → 100`).

2. **Nighttime recovery (`55%` weight, or `100%` in provisional mode):**
   - Requires at least **5** valid nights in the trailing 14 days (otherwise Resilience reports `available: false`, `status: "building"`).
   - Combines three recency-weighted overnight recovery signals (renormalizing if any stream is absent):
     - **Overnight HRV vs. 60-day personal baseline** (`40%`),
     - **Lowest overnight resting HR vs. 60-day personal baseline** (`35%`),
     - **Sleep quality & 14-day sleep debt** (`25%`, blending `sleep_score` and the `readiness::rest` debt curve).

### Provisional mode, grades & tiers

- **Building (`< 5` nights in 14 days):** `available: false`, `status: "building"`, reporting `days_with_data` out of `min_days` (`5`).
- **Provisional (`>= 5` nights, `< 3` daytime stress days):** `available: true`, `provisional: true`, `status: "provisional"`, scored from Nighttime Recovery alone until daytime HRV accrues.
- **Ready (`>= 5` nights and `>= 3` daytime stress days):** `score = round(0.45 × daytime + 0.55 × nighttime)`.

The score carries both Tracen's letter grade (`S >= 95`, `A >= 85`, `B >= 75`, `C < 75`) and a five-tier Resilience level:

| Score | Level |
| --- | --- |
| `90–100` | **Exceptional** |
| `80–89` | **Strong** |
| `68–79` | **Solid** |
| `52–67` | **Adequate** |
| `< 52` | **Limited** |

---

## Limits & honesty notes

- **Physiological arousal ≠ emotional stress:** Excitement, caffeine, heat, late meals, or post-exercise sympathetic tone all lower HRV and register as Engaged or Stressed. The metric reflects autonomic load, not mood or clinical anxiety.
- **Sparse daytime wear:** If `daytime_hr` was off or the wearer was continuously active (`MET > 1.8`), daytime windows will be sparse (`status: "insufficient"`), and Resilience stays in provisional nocturnal-only mode until at least 3 valid daytime days accumulate.
- **Not Oura's proprietary model:** This algorithm does not load `stress_daytime_sensing_*.pt` or `stress_resilience_*.pt` and is not calibrated to match Oura's cloud scores bit-for-bit; every curve and threshold is open and documented here.
