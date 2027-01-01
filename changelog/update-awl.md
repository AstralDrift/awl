- **awl says when a newer release is out, and updates itself when you say so.** `/update` installs it and starts it again in the same
  conversation; `awl update` does it from a shell. A download that does not match the release's SHA-256 changes nothing, and
  awl never runs sudo ([docs/using.md](docs/using.md#updating-awl)). For the line at the start, awl asks GitHub once a day which
  release is the latest; `AWL_UPDATES=off` stops that.
