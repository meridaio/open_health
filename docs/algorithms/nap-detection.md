# Daytime Nap Auto-Detection & Sleep Score Credit (open, on-device)

`crates/oura-summary/src/naps.rs` detects **daytime naps** (`15 min .. 3 h`) purely in Rust from the ring's synced event database — with zero proprietary Oura model files and zero cloud dependencies. Both clients (the Tracen iOS app and the local web dashboard) render the exact same `naps` array and nap-credited `sleep_score` emitted by `oura_summary::build_summary()`.

---

## Design Principles

1. **Bedtime detection is untouched:** `bedtime_period` (`0x76`), `beds_from_sleep_signal`, `normalize_bed_periods`, and `nights[]` remain completely unchanged. Short overnight sleeps (e.g., a 2.5-hour night) are never reclassified as naps.
2. **Strictly additive & confirmation-gated:** Nap detection scans only periods **outside** existing `nights[]`. Every detected nap starts as **`pending`** and never alters Sleep Score, Sleep Debt, Readiness, or Daytime Stress until the user confirms it.
3. **Monotonic Sleep Score credit:** Confirming a nap adds its asleep minutes to that day's `duration` component in `sleep_score::score_night`, clamped via `max(base_duration_score, combined_duration_score)` so a nap can recover deficit without ever penalizing a night already at peak duration.
4. **Nocturnal baselines stay pure:** Confirmed naps never enter `prior_main_rhr`, `prior_main_hrv`, `nightly_biomarkers` (Symptom Radar), or Readiness Recovery baselines.

---

## Two-Tier Detection Pipeline

All timestamps are resolved onto wall-clock UTC through `RingClock`.

### Tier 1 — Unclaimed Ring Sleep-Mode Runs (`source: "ring_sleep_signal"`)

Recovers short `15 min .. 3 h` runs strictly outside existing `nights[]` where the ring firmware entered nocturnal sleep mode:
- `sleep_phase_data` (`0x5a`) runs shorter than `MIN_DERIVED_BED_DS` (1 hour) skipped by `beds_from_sleep_signal`.
- Contiguous `sleep_period_information_2` (`0x6a`, `sleep_state == 1`) runs (3-sample majority smoothed, bridging gaps up to 5 min) corroborated by at least 3 nocturnal-mode packets (`sleep_acm_period`, `sleep_temp_event`, `spo2_r_pi_event`, `sleep_period_information_2`).

### Tier 2 — Continuous 24/7 Daytime Detector (`source: "daytime_auto"`)

Evaluated on a 1-minute UTC grid strictly outside `nights[]` and Tier 1 windows:

1. **Off-finger non-wear rejection (hard gates):**
   - Minutes with `MET < 0.50` (`activity_information` `0x50`) or max skin temperature `< 29.0 °C` (`temp_event` `0x46` / `sleep_temp_event` `0x75`) are rejected as off-finger.
   - The candidate window must contain trustworthy wearable pulse measurements (`green_ibi_quality_event` `0x80` `quality == 1` or `hrv_event` `0x5d`) covering at least **25% of minutes** (or `>= 2` distinct 5-minute slots). Zero-pulse stillness is always rejected.
2. **Stillness segmentation:**
   - Minute is still when `motion_seconds <= 4 s/min` (`motion_event` `0x47`) and `MET <= 1.05` (or `MET <= 1.02` when `0x47` is absent).
   - Brief postural shifts up to **2 consecutive minutes** (`MET <= 1.40`, `motion <= 15 s/min`) are bridged; runs of **15–180 minutes** are kept.
   - **Night adjacency exclusion:** Stillness within **30 minutes** of any existing `nights[]` boundary is excluded unless active waking movement (`MET >= 1.5` or `motion >= 10 s/min`) occurred in between.
3. **Physiological sleep confirmation (separating naps from quiet awake sitting/TV):**
   - Compared against causal personal baselines: trailing 30-day median main-sleep lowest RHR (`nocturnal_rhr`), trailing 14-day awake sedentary HR (`daytime_sedentary_hr`, excluding the candidate window itself), and trailing 30-day daytime sedentary HRV (`daytime_hrv`).
   - Hard rejections: `nap_hr_med > daytime_sedentary_hr + 2 bpm` or `nap_hr_med > nocturnal_rhr + 18 bpm`.
   - At least one physiological sleep signature must fire: HR drop `>= 3 bpm` (or `>= 5%`) below daytime sedentary baseline, OR lowest 5-min HR within `<= 10 bpm` of personal nocturnal RHR.
   - Transparent `0..=100` confidence score combining HR drop (up to 40 pts), proximity to nocturnal RHR (up to 25 pts), ultra-stillness fraction (up to 20 pts), and parasympathetic HRV shift (up to 15 pts; penalized if sharply suppressed). Emits as `pending` at `>= 60` (`high` tier `>= 78`, `medium` `60..78`).

### Optional Neural Staging & Asleep-Time Estimation

- If a non-dismissed nap is `>= 20 min` (`>= 40` 30-s epochs) and has `>= 40%` beat coverage (`0x60` or `0x80`), it is staged via `open_staging::Cache` (`crates/oura-sleep`), setting `staged: true`, `stages_5min`, stage percentages, and measured `asleep_min`.
- Shorter or sparser naps set `staged: false` and estimate `asleep_min` from `sleep_period_information_2` (`sleep_state == 1`) when present, or conservatively deduct ~3 min onset/wake transition (`max(dur - 3, dur * 0.80)`).

---

## Persistence (`nap_decisions.json`)

User decisions live in `nap_decisions.json` next to `oura.db` (shared by both web via `POST /api/nap` and iOS via `NapDecisionStore`):

```json
{
  "naps": {
    "auto:2026-02-17:1771336800": {
      "status": "confirmed",
      "start_unix": 1771336800,
      "end_unix": 1771339500,
      "updated_unix": 1771340100
    }
  }
}
```

Decisions match detected candidates by exact `id` first, then by `>= 50%` temporal overlap so minor boundary jitter after a later BLE sync never re-prompts a confirmed or dismissed nap.

---

## Downstream Effects of Confirmed Naps

| Metric | Pending / Dismissed | Confirmed |
| --- | --- | --- |
| **Sleep Score (`sleep_score.rs`)** | Unchanged (`estimated_sleep_score_delta` previews `+N pts`) | Adds `asleep_min` to same-day primary night's `duration` component monotonically (`max(base, with_nap)`); emits `nap_min` and `nap_bonus_pts` |
| **Sleep Debt & Readiness Rest** | Unchanged | Adds `asleep_min` to `asleep_by_day[wake_day]` |
| **Readiness Sleep** | Unchanged | Uses nap-credited `sleep_score` |
| **Daytime Stress (`stress.rs`)** | Treated as normal awake samples | Excluded via `sleep_windows` |
| **Nocturnal RHR/HRV Baselines & Symptom Radar** | Excluded | Excluded |

---

## Limits & Honesty Notes

- **Requires daytime pulse for Tier 2:** If `daytime_hr` is off and the ring did not enter nocturnal sleep mode (Tier 1), Tier 2 will not guess a nap from stillness alone to avoid false positives when the ring is off-finger.
- **Deep relaxation / meditation:** Prolonged motionless meditation that lowers HR near nocturnal RHR can trigger a `pending` suggestion; confirmation gating prevents it from skewing scores unless you confirm it.
