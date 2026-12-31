- **agy asks you.** When Antigravity's agy needs a permission its settings do not give (a file outside the project, a
  command), the question now shows in awl, with the command or the change, and a yes lets agy go on. Before, agy
  declined the step by itself. Auto asks too; Plan mode refuses, and so does `awl -p` in every mode but Full access
  ([docs/agy.md](docs/agy.md#what-agy-asks-for)). In Supervised, agy now asks before each of its edits. This needs an agy
  with `agy acp`; an older one runs as before.
- An agy call in which agy was refused a step is a failed call, also when agy ends with an answer, and the model is told
  what agy was missing and not to change agy's settings.
