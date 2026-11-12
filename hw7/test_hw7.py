"""Tests for hw7_beam.py on 3 tiny hand-made pages (no bucket needed).

Run:  python -m pytest -q test_hw7.py
"""

import os
import tempfile
import unittest

import apache_beam as beam
from apache_beam.testing.test_pipeline import TestPipeline
from apache_beam.testing.util import assert_that, equal_to

import hw7_beam as hw

# a.html -> b, c        (2 out)
# b.html -> c           (1 out)
# c.html -> a, b, c     (3 out)
# Incoming: c=3, b=2, a=1
PAGES = {
    "a.html": '<html><body>the red fox jumps\n<a HREF="b.html">x</a> <a href="c.html">y</a></body></html>',
    "b.html": '<html><body>the red fox sleeps <a HREF="c.html">z</a></body></html>',
    "c.html": ('<html><body>The Red Fox jumps <a HREF="a.html">p</a>'
               '<a HREF="b.html">q</a><a HREF="c.html">r</a></body></html>'),
}


class HelperTests(unittest.TestCase):
    def test_extract_links(self):
        self.assertEqual(hw.extract_links(PAGES["a.html"]), ["b.html", "c.html"])
        self.assertEqual(hw.extract_links('<A HREF="gs://bkt/dir/7.html">'), ["7.html"])

    def test_words_strip_tags_and_lowercase(self):
        self.assertEqual(hw.extract_words("<p>Hello, World!</p>"), ["hello", "world"])

    def test_ties_go_a_to_z(self):
        rows = [("b", 5), ("ab", 5), ("abc", 5), ("z", 9)]
        ranked = sorted(rows, key=hw.by_count_then_name, reverse=True)
        self.assertEqual(ranked, [("z", 9), ("ab", 5), ("abc", 5), ("b", 5)])

    def test_trigram_counts(self):
        counts = dict(hw.trigram_counts("a b c a b c"))
        self.assertEqual(counts, {"a b c": 2, "b c a": 1, "c a b": 1})


class PipelineTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        for name, html in PAGES.items():
            with open(os.path.join(self.dir, name), "w") as f:
                f.write(html)
        self.pattern = os.path.join(self.dir, "*.html")

    def test_top_links_and_trigrams(self):
        with TestPipeline() as p:
            top_in, top_out, top_tri, tied = hw.build_pipeline(p, self.pattern, top_n=2)
            assert_that(tied, equal_to([1]), label="tied")
            assert_that(top_in, equal_to([[("c.html", 3), ("b.html", 2)]]), label="in")
            assert_that(top_out, equal_to([[("c.html", 3), ("a.html", 2)]]), label="out")
            # "the red fox" is in all 3 pages; "red fox jumps" in 2 (a, c).
            # Link text (x, y, z, p, q, r) is page text too, so it can form trigrams.
            assert_that(top_tri, equal_to([[("the red fox", 3), ("red fox jumps", 2)]]),
                        label="tri")


if __name__ == "__main__":
    unittest.main()
