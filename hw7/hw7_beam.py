"""CS528 HW7: Apache Beam pipeline over the HW2 web pages.

It reads every HTML page in a folder (local or gs://) and finds:
  1. the top 5 pages with the most INCOMING links
  2. the top 5 pages with the most OUTGOING links
  3. the top 5 most frequent word trigrams (3 words in a row)

The same code runs on your laptop (DirectRunner) and on Google Cloud
Dataflow (DataflowRunner). Only the --runner option changes.

Example (laptop):
  python hw7_beam.py --input 'gs://cs528hww2/FOLDER/*.html' --output out/local

Example (Dataflow):
  python hw7_beam.py --input 'gs://cs528hww2/FOLDER/*.html' \
      --output gs://cs528hww2/hw7/out/dataflow \
      --runner DataflowRunner --project solar-attic-508721-n0 \
      --region us-central1 --temp_location gs://cs528hww2/hw7/tmp
"""

import argparse
import logging
import os
import re
from collections import Counter

import apache_beam as beam
from apache_beam.io import fileio
from apache_beam.options.pipeline_options import PipelineOptions, SetupOptions

# <a HREF="123.html"> ... finds the link target, any case, quotes optional.
LINK_RE = re.compile(r"""<a\s[^>]*?href\s*=\s*["']?([^"'\s>]+)""", re.IGNORECASE)
TAG_RE = re.compile(r"<[^>]+>")
WORD_RE = re.compile(r"[a-z0-9]+(?:'[a-z]+)?")


# ---------- small pure functions (easy to test) ----------

def page_name(path):
    """'gs://bucket/folder/12.html' -> '12.html'."""
    return os.path.basename(path)


def read_page(readable_file):
    """fileio ReadableFile -> (page name, html text). Closes the file."""
    with readable_file.open() as fh:
        html = fh.read().decode("utf-8", errors="replace")
    return page_name(readable_file.metadata.path), html


def extract_links(html):
    """List of link targets (just the file name) found in one page."""
    return [page_name(href) for href in LINK_RE.findall(html)]


def extract_words(html):
    """Lower-case words of the page text, with the HTML tags removed."""
    text = TAG_RE.sub(" ", html).lower()
    return WORD_RE.findall(text)


def trigram_counts(html):
    """(trigram, count) pairs for one page. Counting per page first means
    far less data is shuffled between workers later."""
    words = extract_words(html)
    grams = zip(words, words[1:], words[2:])
    return Counter(" ".join(g) for g in grams).items()


def by_count_then_name(kv):
    """Sort key for Top (Top keeps the LARGEST keys): highest count wins;
    on a tie the name that comes first A->Z wins, so every run gives the
    same answer. Negating the letter codes flips the name order; the final
    1 makes a shorter name ("ab") beat a longer one that starts with it ("abc")."""
    name, count = kv
    return (count, tuple(-ord(c) for c in name) + (1,))


def format_top(title, rows):
    lines = [title]
    for rank, (name, count) in enumerate(rows, start=1):
        lines.append(f"  {rank}. {name}  ({count})")
    return "\n".join(lines)


# ---------- the pipeline ----------

def build_pipeline(p, input_pattern, top_n):
    """Adds every step to pipeline p. Returns the 3 result PCollections."""
    # (page name, full html) for every file that matches the pattern.
    pages = (
        p
        | "MatchFiles" >> fileio.MatchFiles(input_pattern)
        # Without this, the runner fuses the file list and the reads into one
        # step, and all 10,000 files are read one after another by a single
        # worker. Reshuffle spreads the file names out so many workers (or
        # threads, locally) read pages at the same time.
        | "SpreadFiles" >> beam.Reshuffle()
        | "ReadMatches" >> fileio.ReadMatches()
        | "ToNameAndText" >> beam.Map(read_page)
    )

    # (page, [link targets]) - parse each page once, used twice below.
    links = pages | "ExtractLinks" >> beam.MapTuple(
        lambda name, html: (name, extract_links(html)))

    # Outgoing: the easy one - the page itself tells us its link count.
    top_out = (
        links
        | "OutCount" >> beam.MapTuple(lambda name, targets: (name, len(targets)))
        | "TopOut" >> beam.combiners.Top.Of(top_n, key=by_count_then_name)
    )

    # Incoming: every link A->B is one vote for B. We must group by the
    # TARGET page across all files, so this needs a shuffle.
    top_in = (
        links
        | "EmitTargets" >> beam.FlatMapTuple(
            lambda name, targets: ((t, 1) for t in targets))
        | "SumIncoming" >> beam.CombinePerKey(sum)
        | "TopIn" >> beam.combiners.Top.Of(top_n, key=by_count_then_name)
    )

    # Trigrams: count per page, then add the counts up across pages.
    tri_totals = (
        pages
        | "PageTrigrams" >> beam.FlatMapTuple(lambda name, html: trigram_counts(html))
        | "SumTrigrams" >> beam.CombinePerKey(sum)
    )
    top_tri = tri_totals | "TopTrigrams" >> beam.combiners.Top.Of(
        top_n, key=by_count_then_name)

    # The pages repeat the same paragraph, so many trigrams share the top
    # count. Count how many are tied with #1 so the output is honest about it.
    best = top_tri | "BestCount" >> beam.Map(lambda rows: rows[0][1] if rows else 0)
    tied_at_top = (
        tri_totals
        | "KeepTied" >> beam.Filter(
            lambda kv, best_count: kv[1] == best_count,
            best_count=beam.pvalue.AsSingleton(best))
        | "CountTied" >> beam.combiners.Count.Globally()
    )

    return top_in, top_out, top_tri, tied_at_top


def run(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--input", required=True,
                        help="file pattern of the pages, e.g. gs://bucket/folder/*.html")
    parser.add_argument("--output", required=True,
                        help="output prefix (local path or gs://...); results go to <output>-results.txt")
    parser.add_argument("--top", type=int, default=5, help="how many results to keep (default 5)")
    args, beam_args = parser.parse_known_args(argv)

    options = PipelineOptions(beam_args)
    # Workers need the module-level helpers (regexes, functions) too.
    options.view_as(SetupOptions).save_main_session = True

    with beam.Pipeline(options=options) as p:
        top_in, top_out, top_tri, tied = build_pipeline(p, args.input, args.top)

        sections = [
            top_in | "FmtIn" >> beam.Map(
                lambda rows: (0, format_top(f"Top {args.top} pages by INCOMING links:", rows))),
            top_out | "FmtOut" >> beam.Map(
                lambda rows: (1, format_top(f"Top {args.top} pages by OUTGOING links:", rows))),
            top_tri | "FmtTri" >> beam.Map(
                lambda rows: (2, format_top(f"Top {args.top} word trigrams:", rows))),
            tied | "FmtTied" >> beam.Map(
                lambda n: (3, f"({n} different trigrams share the top count; "
                              "ties are listed A->Z.)")),
        ]

        report = (
            sections
            | "AllSections" >> beam.Flatten()
            | "OneGroup" >> beam.combiners.ToList()
            | "Join" >> beam.Map(lambda items: "\n\n".join(t for _, t in sorted(items))
                                 .replace("\n\n(", "\n("))
        )
        report | "Print" >> beam.Map(print)
        report | "Write" >> beam.io.WriteToText(
            args.output, file_name_suffix="-results.txt", shard_name_template="")


if __name__ == "__main__":
    logging.getLogger().setLevel(logging.WARNING)
    run()
