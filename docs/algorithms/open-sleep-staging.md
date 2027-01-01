# Open Health's own sleep staging and score

`crates/oura-sleep` stages a night (deep / light / REM / awake, one label per 30 s) from what
the ring records: heartbeat intervals and motion. It is our own network, trained on public
sleep-lab recordings. It contains no Oura code or weights, needs no Python, libtorch or private
model files, and runs the same way for the web dashboard and the iOS app.

## How it is used

- `crates/oura-summary/src/open_staging.rs` collects each night's beats (0x60 or 0x80,
  whichever covers more of the night) and motion (0x72) inside the night's window and calls
  `oura_sleep::stage`. The stager never changes the window.
- When the ring pauses nocturnal sleep recording during an extended awakening (leaving gaps in
  beats and `0x72` motion), the neural network sees zeroed inputs and otherwise falls back to
  light sleep. `open_staging.rs` marks two cases as awake (4): gaps strictly between merged
  `bedtime_period`s (`0x76`), and sustained (≥ 5 min) no-pulse stretches corroborated by
  paused nocturnal streams (`0x75` skin temp, `0x5d` HRV, `0x72` ACM), active 24/7 motion
  (`0x47`), or ring `sleep_period_information_2` (`0x6a`, `sleep_state = 0`). Brief PPG-only
  dropouts while nocturnal temp and sleep motion keep ticking stay untouched.
- When it succeeds, its stages are the night's stages (`staging_source: "open_sleep"`) and are
  shown as they are, with no smoothing afterwards. A stage from Oura's model or the ring is kept
  only as a comparison (`staging_reference.agreement_pct`).
- A night with fewer than 40 epochs, or with pulse in under 40% of them, falls back to the
  staging the app used before.
- Results are cached in `open_sleep_cache.json` next to the database.

## The model

Two inputs: the pulse as a 2 Hz series (heart period and its fast variation), and 35 numbers per
30 s epoch (heart rate and variability at several time scales, breathing-band power, motion
relative to the night's own floor, time of night, age). Three strided convolutions summarise the
pulse, and twelve dilated residual blocks then look at the whole night at once. About 700,000
weights, 1.4 MB as half floats. `src/features.rs` and `src/net.rs` are plain Rust;
`tests/parity.rs` pins them to the Python training code.

Labs score deep sleep differently, so training learns a small per-dataset offset. The shipped
weights use the HMC lab's convention.

## Accuracy

Everything below is measured against lab (polysomnography) scoring on **people the scored model
was not trained on**. Kappa is agreement beyond chance over four stages.

| Test | Nights | Accuracy | Kappa | Wake / light / deep / REM found |
| --- | --- | --- | --- | --- |
| BOAS: pulse sensor and head motion | 92 | 81.1% | 0.67 | 79 / 83 / 62 / 81% |
| sleep-accel: Apple Watch heart rate and wrist motion | 31 | 72.7% | 0.57 | 52 / 72 / 81 / 77% |
| BIDSleep: Apple Watch at home, scored from an EEG headband | 97 | 70.9% | 0.57 | 56 / 78 / 70 / 66% |
| HMC clinic patients, pulse only | 20 | 72.8% | 0.59 | 70 / 83 / 49 / 75% |
| CinC 2018 clinic patients, pulse only | 60 | 72.7% | 0.55 | 56 / 81 / 55 / 76% |

BOAS, sleep-accel and BIDSleep are five-fold cross-validation, split by person: each night is scored by a
model that never saw that person. HMC and CinC nights were held out of all training. The shipped
weights are the average of the five fold models, so those three cannot test that exact
file; HMC and CinC do.

Night totals and the sleep score, ours against the same score computed from the lab's stages:

| Test | Asleep | Awake after onset | Deep | REM | Score |
| --- | --- | --- | --- | --- | --- |
| BOAS | 15 min | 13 min | 29 min (21 too many) | 18 min | 7 points |
| sleep-accel | 18 min | 12 min | 39 min (31 too many) | 27 min | 6 points |
| BIDSleep | 18 min | 13 min | 27 min | 29 min (14 too few) | 7 points |
| HMC, pulse only | 26 min | 20 min | 45 min (37 too few) | 18 min | 9 points |
| CinC, pulse only | 35 min | 27 min | 33 min | 21 min | 13 points |

Values are the mean size of the error per night.

For context, a study of the Oura Gen3 against the lab reports kappa 0.65 for four stages in 35
healthy adults ([Robbins 2024](https://pmc.ncbi.nlm.nih.gov/articles/PMC11511193/)), and Oura's
own 2021 paper reports 79% four-stage accuracy
([Altini & Kinnunen 2021](https://pmc.ncbi.nlm.nih.gov/articles/PMC8271886/)). Those used
different people and labs, so they are a yardstick, **not a head-to-head result**.

### Limits

- **Not tested on a ring worn in a sleep lab.** No public dataset has that. Ring data was only
  simulated, by writing public nights into the app's database format.
- **Not compared with Oura's model on the same nights.** The app shows the agreement for nights
  where Oura's stages are present, but agreement is not accuracy.
- **New people on a new setup score lower.** The cleanest test we have: the version trained
  before BIDSleep was added met those 97 nights cold and scored **kappa 0.51, 67.7%**. Training
  on other people's BIDSleep nights raised that to 0.57. A ring is a new setup too, so expect
  something like the first number until there is ring data to train on. (Before any watch data
  at all, an early version scored 0.40 on sleep-accel.)
- **Deep sleep is the weakest total.** Labs disagree: BOAS scorers mark 4% of the night as deep,
  HMC scorers 20%. Trust a wearer's trend more than one night's minutes.
- **Clinic nights have no worn motion sensor.** Training used chin-muscle bursts as a stand-in,
  so the clinic rows above leave motion out.
- **Model choices were compared on the HMC and CinC nights**, so those rows are slightly
  optimistic. The same is true of the cross-validated rows.
- Skin temperature is not used, because no public dataset has it. Without a profile, age is 30.
- This is a wellness estimate, not a medical test.

## The score

`crates/oura-summary/src/sleep_score.rs` scores duration, efficiency, time to fall asleep, time
awake, awakenings, stage balance and heart/HRV against published norms, and reports each part
with its source. Following [Ohayon 2017](https://escholarship.org/uc/item/9xc5x5h2), taking up to
30 minutes to fall asleep is fine and only awakenings longer than 5 minutes count.

## Training data

| Dataset | Used | Licence |
| --- | --- | --- |
| [PhysioNet/CinC Challenge 2018](https://doi.org/10.13026/6phb-r450), Ghassemi et al. | 993 clinic nights, 60 held out | ODC-By 1.0 |
| [HMC Sleep Staging Database](https://physionet.org/content/hmc-sleep-staging/), Alvarez-Estevez & Rijsman | 148 clinic nights, 20 held out | CC BY 4.0 |
| [CAP Sleep Database](https://doi.org/10.13026/C2VC79), Terzano et al. | 107 clinic nights | ODC-By 1.0 |
| [BOAS, OpenNeuro ds005555](https://openneuro.org/datasets/ds005555) | 113 scored nights | CC0 |
| [Motion and heart rate from a wrist-worn wearable](https://physionet.org/content/sleep-accel/), Walch et al. | 31 nights | ODC-By 1.0 |
| [BIDSleep 1.0.1](https://doi.org/10.13026/rees-1092), University of Massachusetts Lowell | 97 nights from 47 people, of 253 | ODC-By 1.0 |

The recordings are not in this repository; the shipped weights are derived from them. PhysioNet:
Goldberger et al., *Circulation* 101(23), 2000. No Open Health user's data was used.

## Retraining

Needs `torch numpy scipy pandas`, `curl`, and a few hours on a CPU. Files go to `$OPEN_SLEEP_WORK`
(default `sleep_work/`, gitignored).

```bash
cd tools/sleep_training
python fetch.py                       # folders and metadata
python prepare_cinc.py                # heartbeats and labels; raw files are deleted as it goes
python prepare_edf.py hmc 4; python prepare_edf.py cap 4; python prepare_edf.py boas 4
python prepare_accel.py
python prepare_bid.py 4 2             # two nights per person; the server is slow, about an hour
python pretrain.py pre                # clinic nights
python finetune.py watch --init $OPEN_SLEEP_WORK/ckpt/pre.pt --ep 10 --lr 6e-4 \
    --nc 260 --rep 2 --watch 'accel bid' --bs 12 -j 5
python merge.py watch 01234 hmcval cincval
python nightly.py watch                 # the two tables above
python export.py $OPEN_SLEEP_WORK/ckpt/watch_soup_hmc.pt \
    ../../crates/oura-sleep/data/open_sleep.bin ../../crates/oura-sleep/tests/fixtures/parity.json
cargo test -p oura-sleep
```

Change `MODEL` in `crates/oura-sleep/src/lib.rs` whenever the weights change, so cached nights are
staged again.
