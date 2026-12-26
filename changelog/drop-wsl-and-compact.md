- WSL is no longer supported, WSL2 included: awl refuses the model's commands there and says so, and `awl -p` stops before its first
  request. The code that hid the Windows drives and `/run/WSL` is gone.
- `AWL_CTX_MODE` is gone. A full context always becomes a fresh one that points at the session view, as by default before; a session
  that is not saved has no view and still gets a summary the model writes.
