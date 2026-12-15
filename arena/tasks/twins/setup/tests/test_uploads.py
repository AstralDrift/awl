import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from uploads import REGISTRY  # noqa: E402


def always(region, checksum, timeout):
    return True


def never(region, checksum, timeout):
    return False


class Uploads(unittest.TestCase):
    def test_stores(self):
        r = REGISTRY["eu-west-4"]({"size": 10, "body": b"ab"}, always)
        self.assertEqual(r["status"], 201)
        self.assertEqual(r["checksum"], (97 * 31 + 98) % 65521)

    def test_empty(self):
        self.assertEqual(REGISTRY["us-east-1"]({"size": 1, "body": b""}, always)["status"], 400)

    def test_legacy_frozen(self):
        h = REGISTRY["ap-south-3@v1"]
        self.assertEqual(h({"size": 101, "body": b"x"}, always), {"status": 413, "region": "ap-south-3", "max": 100})
        self.assertEqual(h({"size": 5, "body": b"x"}, never)["tries"], 3)

    def test_every_region_answers(self):
        for name, h in REGISTRY.items():
            self.assertIn(h({"size": 1, "body": b"z"}, always)["status"], (201,), name)


if __name__ == "__main__":
    unittest.main()
