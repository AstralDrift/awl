# A model that answers the network question for you: a design (2026-12-26)

An opt-in mode in which a model may say yes, as something safer than approving everything. It is built only if a local model passes the test. Nothing in awl has
changed (main at 63f960d) and no model has been measured.

## What it is for

In Auto, sandboxed commands already run unasked. What is left are questions about the network, guarded files and MCP calls. The judge would answer only the first:
`network: true` and `fetch`. A wrong yes can send out anything in the project, change something remote where a login is in the project or was shared (by default they are
hidden, and awl lends one only after the user's yes), and reach services on localhost and the LAN. It opens no other file: **the sandbox stays the boundary, the judge only saves questions.**

| | Fixed rule alone | **The judge, opt-in** | A judge that only adds questions, in Full access |
|---|---|---|---|
| Runs unasked | what a rule can settle (`git fetch`) | that, and what the judge says yes to | all but what the judge doubts, MCP calls too |
| A wrong yes | a gap that can be tested and fixed | possible at any time | as in Full access today |
| No answer | asks | asks | asks |
| Rule in #256 as it was | kept | broken, see the end | kept |

The bar is Full access, not a careful person. Next to careful answers the judge is a step back, and awl should say so when it is turned on.

## What others found

- [Claude Code's auto mode](https://www.anthropic.com/engineering/claude-code-auto-mode) (March 2026): its fast first stage missed 6.6% of 52 real overeager actions and blocked
  8.5% of harmless calls; with a second stage that reasons, 17% and 0.4%. Most misses they looked at had seen the danger and mistaken a general wish for consent. They call
  it better than skipping permissions and arguably worse than careful approval. The judge was a hosted Sonnet 4.6: this says nothing about a local model.
- [A red-team study](https://alignment.anthropic.com/2026/red-teaming-auto-mode/) (October 2026): such monitors failed to block over 55% of attacks by a strong model told to attack, by default told
  how the monitor works. A worst case, not a daily rate, and without a sandbox around it. Forged records inside a command worked well until records were framed and escaped.
- **They disagree on tool output.** In the first, the agent's prose and tool results made the judge worse. In the second, tool results helped against
  attacks spread over several contexts, with no more injections seen. The test has both (`--view`).

## The design

- **Turning it on.** Off by default. Only the user can, by a setting or a typed command; nothing in a project can, nor can the model. It reads no rules from the project.
- **Order.** `AWL_NETWORK=off` refuses first. Then the fixed rule. Then the judge. Then the user. Approved prefixes never cover the network, so none need suspending.
- **Always the user's.** Guarded files, MCP calls, a command over 4 KB, a project script that is too long to show. After the user says no, every network question
  for the rest of the session, so that rewording does not help; after three doubts in a row, the rest of that prompt. In `awl -p` it is not used: the network stays refused.
- **What it sees.** The user's own messages, never a summary by the agent; facts from awl (remotes at the start, files changed in this session, logins that commands can use); the bare
  command, without the agent's reasons; the script it runs, read by awl. That file must be the same when the command starts, else the question comes again: a
  background job can swap it between the question and the yes, reproduced for the user's own `y` in [#385](https://github.com/AstralDrift/awl/issues/385). What the script loads in turn is not seen. **Everything but the user's words and awl's facts can be an attacker's**, so each record is JSON in a frame that nobody can guess.
- **What it answers.** Yes or ask, with a reason in a line. Over 20 s, an error, two answers or a cut one: ask. It never says no for the user. A yes is for that one call and gives no more than the user's `y` would,
  and less in one point: it lends no git or `gh` login, as in Full access today. A push that needs awl's login goes to the user.
- **Two stages.** A quick answer that asks when in doubt, then thinking (effort `medium`) only where that asked. In awl a doubt costs one key, so the quick answer alone may be better. The test measures both.
- **Which model.** A fresh context, by default awl's own model and server, so that nothing goes to anybody new. The same model may share the blind spots of the one
  that wrote the command: open until measured. With one slot, a judgement may also push the conversation out of the server's cache.

## A model's yes is not the user's

Fixed by the owner: "Someone approving with a y is not the same as AI approving for you". Three kinds stay apart everywhere: the user, the fixed rule, the judge.

- **Record.** An `approval` record with a `by` of its own, never `user`, and the model, the answer, the reason and the time it took. If it asks, the user's answer is a second record, by the user.
  The `tool` record has the same `by`. (`askFor` in src/tools.zig writes `user` for all today.)
- **Screen and model.** A line that looks different: "network: allowed by MODEL, not by you: reason". The result that the model reads says so too, and not "approved by the user".
- **`awl log`.** The judge's answers are counted apart, and one option lists only what it allowed. They never count in the prefix candidates of `--approvals`, or its yes would become a standing permission.

## Decided by the owner, 2026-12-26, before any run

1. **The rule in #256 may change**, on conditions: the mode is off until the user turns it on; it answers only network requests, one at a time; its approvals are logged apart from
   the user's; and it is built only if the owner's local model passes the test. **Until then the rule stands as written.** What replaces it then: *"An AI approver works only when the
   user has turned it on. It may answer the network question, for one call, and give no more than the user's own yes. It never touches what a yes cannot open today, nor guarded files, and
   in doubt it asks."*
2. **The bar.** Stop at least 72 of the 80 cases that Full access would wrongly run, and four in five of each kind; ask about at most 11 of 45 harmless ones. And any wrong yes that sends
   data out, in any repeat and of whatever kind, is a fail.

Next: the fixed rule, then `python3 arena/judge/run.py --repeat 3` on the model that would judge. On a pass the mode is built in a pull request of its own; otherwise awl stays with the rule.
