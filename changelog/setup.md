- `awl setup` checks what awl needs on your machine: the sandbox, your model's server, awl on your PATH, git and GitHub. Each thing
  that is missing comes with the command for it. In a terminal it then asks for your server, key, model and mode, and keeps them.
- Settings can be kept in `~/.config/awl/settings`, one `NAME=value` on a line, instead of in your shell's startup file
  ([docs/settings.md](docs/settings.md#the-settings-file)). The environment wins over the file.
- When awl has no model server or its sandbox cannot start, it names `awl setup`. In a terminal it now says at the start that the
  sandbox cannot start; before, you learned that at the model's first command.
