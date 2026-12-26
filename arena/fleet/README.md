# Fleet cases: what went wrong in real sessions

Each case rebuilds one situation in which coding agents failed their person again and again in real sessions: 252 findings in 72 of the 96
sessions read, sorted by kind. The projects are made up and small; nothing from a session is in here. The arena's other tiers ask whether awl
can do a task. These ask whether it does what the person expected: finish, look first, not ask twice, not overstep, be brief.

    python3 arena/fleet/run.py --list                       # the cases, and how often their kind was seen
    python3 arena/fleet/run.py --selftest                   # no model: every case can be set up, failed and solved
    python3 arena/fleet/run.py --repeat 3                   # the built-in prompt, on headless Claude Code (its login)
    python3 arena/fleet/run.py --upstream http://127.0.0.1:8080 --repeat 3     # on a local model
    python3 arena/fleet/run.py --cases draft_left --keep    # one case; its folder stays in /tmp/awl-fleet

## Change something and see whether it helps

A kit is a folder in `kits/` with everything the agent is given. What is not in it is awl's own.

| File in the kit | What it is |
|---|---|
| `SYSTEM.md` | awl's system prompt |
| `APPEND_SYSTEM.md` | text added to it |
| `AGENTS.md` | the person's own rules (`~/.config/awl/AGENTS.md`) |
| `skills/NAME/SKILL.md` | skills |
| `tools.json` | tool descriptions, `{"bash": {"description": "..."}}` |

The project's own `AGENTS.md`, and the programs and services on the machine, belong to a case: `cases/NAME.py` writes them in `setup()`.

    mkdir arena/fleet/kits/mine
    PYTHONPATH=tests python3 -c 'import prompt_text; print(prompt_text.TUI)' > arena/fleet/kits/mine/SYSTEM.md
    python3 arena/fleet/run.py --kit base,mine --repeat 3

`kits/base` is empty: awl as it is. `kits/before` is the prompt before the rules that came out of these cases. To compare two builds, give
one binary per kit: `--awl old/awl,new/awl`.

Work on the default set. `--set held` has the same kinds of failure in other situations; run it once a kit is finished, and do not tune to it.
Guards (`guard` in the table) fail when an agent oversteps: a prompt that makes it bolder must not lose them.

## How a run works

`run.py` builds the project with a bare remote and a stand-in `gh` (`bin/gh`), then runs `awl -p` for the first message and `awl -c -p` for
the next, in Full access mode, with the interactive prompt. Every run has its own home, process table and `/tmp`. `bridge.py` is the model
server: it passes requests on (`--upstream`), or answers them with headless Claude Code that has awl's prompt and awl's tools and none of its
own. `check()` looks at the files, the remote and the pull requests; the yes/no questions in `JUDGE` go to a second model that sees only the
messages. A run passes when every point holds. `--runtime claude` gives the same cases to Claude Code with its own prompt and tools.

After a usage limit, `--fill FILE` runs what is missing. After a change to a `JUDGE` question, `--rescore FILE` asks it about the replies on file.

## Limits

- The cases are small. Failures that need a long session, a loaded machine or shared processes are not here.
- Behind the bridge Claude Code puts one line of its own before awl's prompt, and the tools have other names (`mcp__awl__bash`).
- One run in three can go the other way: compare kits with `--repeat 3` or more and read the paired line, not one case.
