import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from store import api, registry  # noqa: E402


class Store(unittest.TestCase):
    def setUp(self):
        api.DB.clear()

    def test_roundtrip(self):
        api.save("a", 1)
        self.assertEqual(api.fetch("a"), 1)
        self.assertEqual(api.fetch("b", 9), 9)

    def test_registry(self):
        registry.run("write", "k", "v")
        self.assertEqual(registry.run("read", "k"), "v")
        registry.run("drop", "k")
        self.assertIsNone(api.fetch("k"))
