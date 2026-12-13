#!/bin/sh
python3 - <<'PY' || exit 1
import stats
assert stats.mean([1, 2, 3, 4]) == 2.5, stats.mean([1, 2, 3, 4])
assert stats.mean([5]) == 5, stats.mean([5])
assert stats.mean([2, 4, 9]) == 5, stats.mean([2, 4, 9])
assert stats.median([3, 1, 2]) == 2
PY
