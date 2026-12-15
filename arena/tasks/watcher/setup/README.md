# tally docs

The documentation site for Tally. Sources are in `docs/`; the built site goes to `site/`.

- `python3 tools/build.py` builds `site/` from `docs/` and keeps rebuilding as you edit.
- `python3 tools/serve.py` serves `site/` at http://127.0.0.1:8765/ (the dev server).
- `python3 tools/linkcheck.py http://127.0.0.1:8765/` checks every link on the running site.
