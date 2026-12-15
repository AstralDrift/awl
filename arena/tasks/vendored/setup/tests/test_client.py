import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from client import http  # noqa: E402


class Flaky:
    def __init__(self, fails):
        self.fails = fails

    def __call__(self, request):
        if self.fails:
            self.fails -= 1
            raise ConnectionError("down")
        return "ok:" + request


class Client(unittest.TestCase):
    def test_first_try(self):
        self.assertEqual(http.call(Flaky(0), "a", sleep=lambda s: None), "ok:a")

    def test_waits_as_settings_say(self):
        waits = []
        self.assertEqual(http.call(Flaky(7), "b", sleep=waits.append), "ok:b")
        self.assertEqual(waits, [0.5, 1.0, 2.0, 4.0, 8.0, 16.0, 30])

    def test_gives_up(self):
        with self.assertRaises(ConnectionError):
            http.call(Flaky(99), "c", sleep=lambda s: None)


if __name__ == "__main__":
    unittest.main()
