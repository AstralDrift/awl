- With `AWL_SANDBOX=docker` where awl cannot see the container's processes (awl in a dev container with the host's Docker
  socket, Docker Desktop): when a settings file of awl's, like `mcp.json`, is replaced while the container starts, awl starts another
  one before any command runs. Commands could write to the new file for the rest of the session. The container for
  `/undo` no longer makes awl forget such a change either.
- On a file system that does not report file types, awl finds a second name (hard link) in a subfolder for a settings
  file that it protects, and does not start. A command could write the settings through that name.
