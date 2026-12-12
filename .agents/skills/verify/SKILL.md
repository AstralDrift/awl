---
name: verify
description: Prove a change to awl works before calling it done. Which script is the proof, how to see the real TUI, how to prove a bug fix.
---

# Verify a change to awl

The scripts say how to run themselves (`sed -n 2,7p tests/verify.sh`, `sed -n 2,12p tests/screen.sh`). This file holds only what
they cannot decide for you.

1. **The proof is `tests/verify.sh`.** It runs the suites the files you changed call for and ends
   `VERIFY PASS`. Run it on the final tree, after the last edit, and put its output in your report.
   A `skip` line is not a pass: name what was skipped.
2. **Anything a person sees, look at it.** `tests/screen.sh TURNS.json 'some text' Enter` runs the
   real TUI against the fake model server and prints the screen and the requests awl sent. A check
   worth keeping goes into `tests/tui.py` (the screen) or `tests/e2e.sh` (`awl -p`).
3. **A bug fix starts with the bug.** Show it on the unfixed code first: a test or a command that
   fails, output kept. Then fix it and show the same check passing. A test written after the fix
   proves nothing until you have seen it fail: break the code on purpose, watch it fail, put it back.
4. **A new rule is tested like code.** A lint rule gets a case in `tests/lint_test.sh`; a sandbox
   promise gets a probe in `tests/sandbox.sh` and a line in `tests/claims.txt`.
5. **What the scripts do not cover:** other distributions and aarch64 (CI runs them: say "not run
   here"), and a real model. Nothing here needs one; an arena run costs money or the GPU and waits
   for the user's go.

Done means: `VERIFY PASS` on the tree you are handing over, the bug seen failing before the fix,
every skipped or unrun check named, and no claim the output above does not show.
