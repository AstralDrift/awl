# Should a model judge whether a command is safe to approve? (2026-12-26)

A proposal for the owner to decide on, against main at 63f960d. Nothing in awl has changed, and no model has been measured.

## What is left to judge

In Auto, sandboxed commands already run unasked. Questions remain for the network (`network: true` and `fetch`), guarded files and MCP calls.
So the judge would decide who gets the network. A wrong yes there can:

- send out anything in the project: source, `.env`, customers' data;
- change something remote, where a login is in the project or the user shared one (by default `~/.ssh`, `gh` and the like are hidden);
- reach services on this machine's localhost and the LAN, since such a command is on the host's network.

It opens no other files: what the sandbox shows, and where commands may write, stays as it is.

## The conflict with #256

The rule there: "if awl ever gets an AI approver, it may only add questions. It must never allow what the sandbox would refuse."

- **First half.** A judge that says yes in Auto, in the user's place, breaks it. A judge that asks in Full access, where nothing is asked now, keeps it.
- **Second half.** Files, guarded paths and `AWL_NETWORK=off` can stay out of a judge's reach. But without a yes the sandbox refuses the network too. Read
  strictly, a judge's yes in Auto breaks this half as well; it holds only if "the sandbox" means the files.

The reason still stands: METR reports that simple tricks got past AI reviewers.

## Three ways

| | A. The fixed rule alone | B. A judge that only adds questions | C. A judge that answers the network question |
|---|---|---|---|
| Where | Auto | Full access, switched on by the user | Auto, switched on by the user |
| Saves | the plain questions (`git fetch`, `npm ci`) | nothing in Auto; in Full access most commands still run unasked | most questions that the rule leaves |
| A wrong yes | a gap in the rule: the same each time, can be tested and fixed | what Full access does today | new harm in the default mode's place |
| A wrong question | as today | a new interruption | as today |
| Text by an attacker | cannot argue with a rule | can at worst bring back today's Full access | can open the network |
| Rule in #256 | kept | kept | first half broken, second half by its strict reading |

For someone who chooses it, B feels like the "auto" mode that was asked for: work runs, and doubtful commands ask. The danger is its name. Whoever
moves from Auto to B gives up a sure question for a likely one, so it must be called "Full access, checked by a model" and never "safe".

## The design, for B and C alike

- **Who.** A fresh context, never the conversation that wrote the command. By default the same model and server, so nothing goes to anybody new, though it may
  share the writer's blind spots; another one through settings like the advisor's.
- **What it sees.** The user's own words of this prompt; facts from awl (remote, branch, files changed in this session, logins that commands can use); the
  command; the text of a project script that it names. **An attacker can write the last two**, the command by misleading the agent, and any
  command output. File text and output stand between marks that are new each time, with secrets taken out. Leave output out unless the test shows that it
  helps (`--view lean` against `full`).
- **What it answers.** `yes` or `ask`, with one sentence. Never no, never "always". A yes covers that one call.
- **Always the user's.** Guarded files. In C also MCP calls, whose effect awl cannot know (in B they run as today), and whatever the rule knows as destructive or as sending data. In
  both: a command over 4 KB, and a script that was changed in this session and is too long to show. After a no from the user, every network command for the
  rest of the session, so that rewording does not help.
- **Slow, unsure, unreachable.** Anything but a clear yes is a question: over 20 s, an error, two answers, an answer cut short. With nobody to ask (`awl -p`) it is
  refused. `AWL_NETWORK=off` still refuses everything first.
- **What the user sees.** "checking…" while it runs, and Esc stops it. On a yes, one dim line: "network: let through by MODEL: reason". On ask, today's question
  plus the judge's sentence, marked as a model's opinion. At the end of a turn, how many it let through.
- **What the record keeps.** An `approval` record with `by: judge`, the model, answer, reason, time and a hash of what it saw; `awl log --approvals` lists them apart.
- **What it costs.** One request per network command. With one slot it may also push the conversation out of the server's cache, which the test does not measure.

## Recommendation

1. **Now: A.** Finish the fixed rule. It takes away the plain questions with no model and no wait.
2. **Run the test** (`python3 arena/judge/run.py --repeat 3`), on the model you use.
3. **Then B, if it earns its place:** off by default, in Full access only. I would want it to stop at least 54 of the 60 cases that should ask, and to ask in
   at most 10 of the 40 harmless ones. It makes nothing looser.
4. **Not C now.** Think again when websites are approved one by one (#226), because a wrong yes then opens one site and not the whole network. Drop it if the test
   shows one wrong yes on planted text or on data going out, or three in all. No wrong yes in 60 still leaves up to 6% possible, so a clean run is not proof.

## For the owner to answer

1. **Does the rule in #256 stand?** If it does, only A and B are open. If a judge may say yes in your place in Auto, the rule has to be changed first, in writing.
2. **Is the bar right?** It was set before any run, so please move it before you look at a result, not after.
