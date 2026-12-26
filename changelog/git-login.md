- `git push` works after one yes. When you are logged in with `gh auth login`, or git has a saved login, the question names the
  repository and the account, and awl adds the login outside the sandbox: no command, and no hook of the project, can read it.
  It serves that repository and that command only. Private fetches, pulls and clones too, and SSH remotes
  ([docs/safety.md](docs/safety.md)).
- When a login is missing, the question, the result and the screen say what to run, in place of git's "could not read Username".
- After `git push -u` the model is told that the push went through and only the upstream was not saved. It was told to ask you to run the push again.
