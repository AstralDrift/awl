# ferry

Bookings of a small car ferry. The office uses it from Python and from three scripts that are not in here.

- `harbour.py`: sailings and bookings
- `fares.py`: prices, in cents
- `manifest.py`: who is aboard, for the crew
- `report.py`: income per sailing, for the office wall
- `export.py`: the same for the accountant, as CSV
- `weather.py`: wind readings from the pier

Tests: `python3 -m unittest -q`
