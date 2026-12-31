- **Commands, diffs, code and tables keep their words whole after a resize.** Only the paragraphs of a reply did: a narrower window
  cut everything else in the middle of a word, and a wider one left commands cut with `…` where there was room. Now awl lays out
  all of it again for the new width, inline and in full screen ([docs/using.md](docs/using.md#the-screen)).
- **A narrow window shows more of a command.** Under 80 columns a command, a path, a line of a diff and a line of output go on in
  further rows, broken between words, up to 3 (4 under 50 columns), instead of ending after a few letters.
- The row that ends a turn leaves out what does not fit, whole, and no longer stops in the middle of a word.
