# Open Health's own activity detection

`crates/oura-activity` finds activities in what the ring records during the day: when they
started, when they ended and what they were. It is our own network, trained on public recordings
from wrist sensors. It contains no Oura code or weights, needs no Python, libtorch or private model
files, and runs the same way for the web dashboard and the iOS app.

It learns from the wearer. Every answer ("this was padel", "this was nothing") is an example it
compares new activities with.

## How it is used

- `crates/oura-summary/src/activity.rs` puts three ring streams on one 30 s clock: movement
  (`motion_event`, 0x47), effort (`activity_information`, 0x50) and pulse (0x80 and 0x60). It reads
  each day with two hours to either side.
- The result is `activity[]` in the summary JSON, each with a start, end, name, confidence, pulse,
  effort and calories. Nothing is detected inside a night's sleep window.
- Without corrections it knows six kinds: walking, running, cycling, strength training, sport and
  cardio machine.
- Answers are kept in `activity_labels.json` next to the database and shown exactly as given.
- Days already read are cached in `open_activity_cache.json`.
- When the web dashboard also has Oura's activity model, its name for the same time is shown as a
  comparison and changes nothing.

## The model

**Input.** 16 numbers per 30 s, from the ring's own summaries: seconds of movement, how steady the
hand's direction is over half a minute to five minutes, effort and how much it varies, and the
pulse above rest where there is one (`src/features.rs`).

**Network.** Twelve dilated residual blocks look two hours to each side of every moment and give it
one of nine labels: still, in a vehicle, busy, or one of the six kinds. About 670,000 weights,
1.3 MB as half floats (`src/net.rs`).

**Segments.** A best-path search turns the labels into activities. Changing label costs evidence, so
a flicker does not start one. A three-minute pause or a four-minute walk break stays inside the
activity around it. The shortest activity reported is 7 to 10 minutes (`src/segment.rs`).

**Learning from the wearer.** The network's last layer describes how a stretch *looks*, in finer
detail than the six kinds. Each answer stores nothing but its time span and name; the look is
computed from the ring data. A new stretch compares its look with those of all answers, and close
ones add weight to their name (`src/personal.rs`). A rejected detection is an answer too, with the
name "none". The network's weights never change, so removing an answer undoes it completely, and
nothing leaves the device. On iOS, runs and swims recorded on the phone count as answers.

`tests/parity.rs` pins the Rust code to the Python code that trained and measured it.

## Making ring data out of wrist recordings

No public dataset pairs a ring with known activities, so training turns raw wrist acceleration into
what the ring would have stored (`tools/activity_training/sim.py`): mean acceleration in the ring's
8 mg steps, seconds in motion, effort per minute from a published formula. The ring's real thresholds
are unknown. Every training example therefore draws its own thresholds, gains and mounting angle, and
loses random parts of its data, so that the network cannot depend on any one guess.

Most of these recordings have no pulse either. It is made up from the effort, then given drift,
stress and bad readings until its spread matched 100 days of real wrist pulse at the same effort
(`compare_pulse.py`). The cycling and stress recordings and the unlabelled days keep their real one.

Workouts from the lab datasets are placed inside ordinary days, next to everyday tasks placed the
same way, so that being placed there gives nothing away.

## Accuracy

Everything below is measured by five-fold cross-validation split by person (`evaluate.py` and
`personal.py` on `final_0..4`): each person is scored by a model that never saw them.

### Whole days and placed workouts

| Test | Kappa | False / 24 h (walk / workout) |
| --- | --- | --- |
| Whole CAPTURE-24 days, unseen people | 0.571 | 1.02 / 0.23 |
| Whole days, random ring thresholds & gains ("odd rings") | 0.567 | 0.95 / 0.16 |
| Whole days, pulse withheld ("no pulse") | 0.555 | 1.11 / 0.28 |
| Lab workouts placed in unseen CAPTURE-24 days | 0.732 | 1.34 / 0.52 |

Segment detection on whole CAPTURE-24 days (`n` bouts) and placed lab workouts:

| Kind | Whole days: found / right type (start / end err) | Placed workouts: found / right type (start / end err) |
| --- | --- | --- |
| Walk | 65% / 62% (3.0 / 2.0 min, `n=362`) | 67% / 59% (1.0 / 1.5 min, `n=797`) |
| Run | 100% / 83% (1.0 / 1.8 min, `n=6`) | 98% / 83% (0.0 / 0.5 min, `n=192`) |
| Cycle | 84% / 59% (1.5 / 1.5 min, `n=76`) | 90% / 69% (0.5 / 0.5 min, `n=318`) |
| Strength | — | 97% / 96% (0.5 / 0.5 min, `n=200`) |
| Sport | — | 99% / 84% (0.0 / 0.5 min, `n=200`) |
| Machine | — | 97% / 69% (0.5 / 0.5 min, `n=166`) |
| Generic `gym?` | 65% / 45% (5.0 / 6.0 min, `n=20`) | 76% / 56% (4.8 / 1.8 min, `n=55`) |

Errors are medians in minutes. Without pulse on whole days, `run` start error widens from 1.0 to 7.8 min.

### Held-out and real-pulse datasets

`walkdrive`, `scientisst` and `wristppg` never enter training; `e4bike` is cross-validated by
person; BIG IDEAs contributes unlabelled real-pulse days (calm windows masked during training).

- **Walking, stairs and driving (`walkdrive`, standalone):** epoch recall 91% on driving as `none`
  (625 min) and 99% on walking/stairs as `walk` (370 min).
- **Stationary cycling & stress (`e4bike`, real pulse):** epoch recall 100% on seated stress as
  `none` (1,516 min) and 43% on `cycle` (1,341 min).
- **ScientISST MOVE (standalone clips):** epoch recall 57% on `none` (43 min), 47% on `walk`
  (104 min) and 83% on `run` (416 min).
- **Wrist PPG (short standalone clips, no pulse):** epoch recall 12% on `walk` (36 min), 19% on
  `run` (24 min, mostly scored as `walk`) and 0% on `cycle` (49 min, scored as `none`).
- **BIG IDEAs daily life (130 days, 15 people, real pulse):** 3.07 `walk`, 0.27 `cycle`, 0.04 `run`,
  0.04 `strength`, 0.02 `sport` and 0.02 `machine` detections per day (3.46 total, 0.39 non-walk).

### Learning from the wearer

Measured across 14 fine activities (`walk`, `nordicwalk`, `stairs`, `run`, `cycle`, `gym`, `jump`,
`soccer`, `basketball`, `catch`, `row`, `elliptical`, `stepper`, `household`) on an average of
19 unseen people per fold (`personal.py`):

| Lessons per activity | Exact activity | Right coarse kind |
| --- | --- | --- |
| 0 (base network) | 19.7% | 47.3% |
| 1 | 58.7% | 70.0% |
| 2 | 67.9% | 76.3% |
| 3 | 71.0% | 78.5% |

When a wearer gives a new name to one activity (2 lessons), 83.2% of later repeats get that name,
while 15.1% of their other previously correct activities break. On ordinary CAPTURE-24 days where
none of the taught activities occur, detections per 24 h rise from 6.08 (1.06 non-walk) before
lessons to 6.82 (1.21 non-walk) after lessons.

### Limits

- **No paired ring recordings.** All labelled sets come from wrist accelerometers with simulated
  ring summaries and (except PAMAP2 and `e4bike`) simulated pulse. Finger placement and real ring
  firmware thresholds may behave differently.
- **Stationary cycling and short standalone clips.** With little wrist motion, indoor cycling relies
  on pulse and effort: `e4bike` (real pulse) reaches 43% epoch recall, while `wristppg` cycling
  clips (no pulse and no surrounding day) drop to 0%. Short standalone clips without daily context
  (`scientisst`, `wristppg`) score much lower than full days.
- **Walk recall and cycling/walk confusion.** Roughly a third of free-living walks are missed (65%
  found) with ~1 false walk per 24 h, and daily-life cycling is sometimes labelled as `walk` (84%
  found, 59% right type).
- **Personalisation trade-off.** Teaching a new label helps fine distinctions quickly but breaks
  15.1% of unrelated previously correct activities and nudges ordinary-day detections up slightly.
- **Shipped weights are fold `-1`.** Cross-validation metrics come from `final_0..4`; the bundled
  `open_activity.bin` (`final_-1`) trains on all subjects with the same recipe.

## Data

All are open downloads that need no account. The recordings are not in this repository; the shipped
weights are derived from the training sets. No Open Health user's data was used.

| Dataset | Used for | Licence |
| --- | --- | --- |
| [CAPTURE-24](https://doi.org/10.5287/bodleian:NGx0JOMP5), Chan et al., University of Oxford | training: a day from each of 151 people, labelled from a body camera | CC BY 4.0 |
| [WISDM Smartphone and Smartwatch](https://doi.org/10.24432/C5HK59), Weiss | training: 51 people, 18 activities | CC BY 4.0 |
| [PAMAP2](https://doi.org/10.24432/C5NW2H), Reiss | training: 9 people, 18 activities, real pulse | CC BY 4.0 |
| [mHealth](https://doi.org/10.24432/C5TW22), Banos, Garcia & Saez | training: 10 people, 12 activities | CC BY 4.0 |
| [REALDISP](https://doi.org/10.24432/C5GP6D), Banos, Toth & Amft | training: 17 people, 33 exercises | CC BY 4.0 |
| [Daily and Sports Activities](https://doi.org/10.24432/C5C59F), Barshan & Altun | training: 8 people, 19 activities | CC BY 4.0 |
| [Wearable device dataset, stress and exercise](https://physionet.org/content/wearable-device-dataset/1.0.1/) | training: stationary cycling and seated stress tests, real pulse | ODC-By 1.0 |
| [BIG IDEAs Lab glycemic variability](https://physionet.org/content/big-ideas-glycemic-wearable/1.0.0/) | training and testing: a week of daily life from 16 people, real pulse, no labels | ODC-By 1.0 |
| [ScientISST MOVE](https://physionet.org/content/scientisst-move-biosignals/1.0.1/) | testing only | CC BY 4.0 |
| [Walking, stair climbing and driving](https://physionet.org/content/accelerometry-walk-climb-drive/1.0.0/), Karas et al. | testing only | ODbL 1.0 |

PhysioNet: Goldberger et al., *Circulation* 101(23), 2000.

## Retraining

Needs `torch numpy pandas` and a few hours on a CPU. Files go to `$OPEN_ACTIVITY_WORK` (default
`activity_work/`, gitignored).

```bash
cd tools/activity_training
python fetch.py                                   # about 10 GB
python prepare_capture.py; python prepare_uci.py; python prepare_physionet.py; python prepare_bigideas.py
for f in 0 1 2 3 4 -1; do python train.py $f --steps 5000 --name final --threads 4 --procs 1; done
python evaluate.py final 01234                    # five models, each on people it never saw
python personal.py final 01234                    # learning from the wearer
python export.py $OPEN_ACTIVITY_WORK/ckpt/final_-1.pt \
    ../../crates/oura-activity/data/open_activity.bin ../../crates/oura-activity/tests/parity.json -1
cargo test -p oura-activity
```

Fold `-1` trains on everyone. Change `MODEL` in `crates/oura-activity/src/lib.rs` whenever the weights
change, so cached days are read again.
