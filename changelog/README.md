# One file per change

What a user notices about a change goes in a new file here, `changelog/NAME.md`, not in
[CHANGELOG.md](../CHANGELOG.md): two branches that add a line at the same place there conflict.
NAME is a few words of your own, like `effort-command`.

The file holds one or more entries as they will stand in the changelog: `- ` and the text, further lines indented
by two spaces, no heading. Write links as from the top folder (`docs/using.md`).

`python3 scripts/changelog.py vX.Y.Z` moves the entries into CHANGELOG.md for a release
([docs/releasing.md](../docs/releasing.md)). `zig build lint` checks the files.
