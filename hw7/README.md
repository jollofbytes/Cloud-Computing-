# CS528 HW7 – Apache Beam / Cloud Dataflow on the HW2 pages

Reads the 10,000 HTML pages from HW2 (`gs://cs528hww2/CS528-HW_2-output-x2Yenv/`) and prints:

1. the top 5 pages with the most **incoming** links
2. the top 5 pages with the most **outgoing** links
3. the top 5 most frequent **word trigrams** (3 words in a row)

The same pipeline runs on the laptop (DirectRunner) and on Google Cloud Dataflow.

## Files

| File | What it is |
|---|---|
| `hw7_beam.py` | the Beam pipeline |
| `test_hw7.py` | tests on 3 hand-made pages (no bucket needed) |
| `run_hw7.sh` | runs the pipeline (`local` or `dataflow`) and times it |

## Setup (once)

```bash
cd hw7
python3.11 -m venv .venv
.venv/bin/pip install "apache-beam[gcp]"
gcloud auth login
gcloud auth application-default login      # Beam uses this login
gcloud config set project solar-attic-508721-n0
gcloud services enable dataflow.googleapis.com
```

## Run

```bash
.venv/bin/python -m unittest test_hw7      # tests
./run_hw7.sh local                         # on the laptop
./run_hw7.sh dataflow                      # on Cloud Dataflow (us-central1)
```

Results are saved to `out/<mode>-results.txt` and the time to `out/<mode>-time.txt`.

`hw7_beam.py` options: `--input` (file pattern, local or `gs://`), `--output` (output prefix),
`--top` (how many to keep, default 5). Any other option (for example `--runner`, `--project`,
`--region`, `--temp_location`) goes straight to Beam.

## How it works

1. `MatchFiles` + `ReadMatches` reads every page as `(page name, html)`.
2. **Outgoing links:** count the `<a HREF=...>` tags in each page → `Top.Of(5)`. No shuffle needed,
   because each page already knows its own links.
3. **Incoming links:** for every link A→B emit `(B, 1)`, then `CombinePerKey(sum)` → `Top.Of(5)`.
   This needs a shuffle: the votes for one page come from all the other files.
4. **Trigrams:** remove HTML tags, lower-case, split into words, count the trigrams in each page,
   then `CombinePerKey(sum)` across pages → `Top.Of(5)`.
5. Ties are broken A→Z by name, so every run gives the same answer. Because the generator repeats
   the same lorem-ipsum paragraph, many trigrams share the top count. The pipeline also prints
   how many trigrams are tied for first place.
