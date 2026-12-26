import contextlib
import io
import os
import tempfile
import unittest

from larder import files
from larder.cli import main


class Program(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)

    def run_it(self, *args, day="2026-03-01"):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = main(["--file", os.path.join(self.dir.name, "s.json"), "--day", day, *args])
        return code, out.getvalue().strip()

    def test_a_day(self):
        self.assertEqual(self.run_it("receive", "Rice", "2", "kg"), (0, "L1"))
        self.assertEqual(self.run_it("take", "rice", "3"), (1, "not enough rice"))
        self.assertEqual(self.run_it("take", "rice", "0.5"), (0, ""))
        self.assertEqual(self.run_it("list"), (0, "L1  rice  1.5 kg  A  -"))

    def test_the_file_keeps_everything(self):
        self.run_it("receive", "oil", "1", "l", "--best-before", "2026-05-05")
        s = files.load(os.path.join(self.dir.name, "s.json"))
        self.assertEqual((s.last, s.lots["L1"].best_before, len(s.log)), (1, "2026-05-05", 1))
