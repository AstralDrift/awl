"""Loads settings.toml (see the comments in that file for every key)."""
import os
import tomllib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load(path=None):
    with open(path or os.path.join(ROOT, "settings.toml"), "rb") as f:
        return tomllib.load(f)
