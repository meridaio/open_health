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

@@ACCURACY@@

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
