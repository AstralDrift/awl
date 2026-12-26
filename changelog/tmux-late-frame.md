- In tmux, a window that changes width while awl draws no longer costs printed text when tmux reads half of a frame at
  the old width and half at the new one, and an extra copy of a reply's first rows no longer stays in the window
  ([#272](https://github.com/AstralDrift/awl/issues/272)). A copy that tmux has already moved into its history can stay there.
