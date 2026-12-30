"""Download helper for the open S3 buckets. Run it once to set up the work folder."""

import os
import subprocess

WORK = os.environ.get("OPEN_SLEEP_WORK", "sleep_work")


def get(url, out, tries=4):
    for _ in range(tries):
        if subprocess.run(["curl", "-sSf", "--retry", "3", "-o", out, url]).returncode == 0:
            return
    raise IOError(url)


if __name__ == "__main__":
    for d in ("tmp", "meta", "npz/cinc", "npz/hmc", "npz/cap", "npz/boas", "npz/accel", "npz/bid"):
        os.makedirs(f"{WORK}/data/{d}", exist_ok=True)
    for d in ("ckpt", "oof"):
        os.makedirs(f"{WORK}/{d}", exist_ok=True)
    get("https://physionet-open.s3.amazonaws.com/challenge-2018/1.0.0/age-sex.csv", f"{WORK}/data/meta/age-sex.csv")
    get("https://s3.amazonaws.com/openneuro.org/ds005555/participants.tsv", f"{WORK}/data/meta/boas_participants.tsv")
