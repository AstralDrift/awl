- The log of a sandboxed background job takes 64 MB at most, like every other log: its first and last 32 MB. The job wrote
  the file itself, so a chatty server could fill `/tmp`. What a full disk did not take is now marked there too. The same
  holds for a background job in the terminal without the sandbox.
