- Plan mode refuses a change to a guarded file (`AGENTS.md`, git config) at once; it asked first and then refused after a yes (#358).
- The agents view says when an answer or a new name could not be saved; it said "allowed" while the agent went on waiting (#358).
- `awl log --approvals` takes `--json`, one object per line, and `-g TEXT` (#358).
- A saved prompt with Windows line endings no longer sends its front matter to the model, and a description over several lines
  (`description: >`) shows its text in `/help` and the picker (#358).
- A line piped into `awl` that starts with `/` is what it is at the prompt: a command, a saved prompt or skill, or, like
  `/etc/hosts has a bug`, text for the model. A name that nothing has is said to be unknown. It did nothing before (#358).
- A named pipe at `.git/HEAD` no longer keeps the prompt from showing (#358).
