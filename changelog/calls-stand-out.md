- **A tool call no longer looks like a reply.** What a call does (`run`, `read`) is bold and in the accent color, and its
  command or path has the color of code. A long command goes on to the window's edge instead of being cut at 100 columns;
  replies still wrap there ([docs/using.md](docs/using.md)).
- **No more empty rows between a reply and the calls after it.** Some models end their text with several line breaks,
  and awl printed each. A run of blank lines is now one, and none at the end of a reply; code blocks keep theirs.
- **A pane made wider no longer shows one row of a reply at full width.** Text after a word longer than the row starts a
  new row, so the terminal has nothing to join to it when the window grows.
- **A reply after one that ended on a code block keeps its first line.** When the closing fence was the last thing the
  model sent, awl took the next reply's first line for the rest of that fence.
