# Muse Glimmer 1.5: open experiments

Built and tested offline on 2026-12-25 (scripted model). No live run has been made and nothing here has a result yet. Every change in behaviour is off
by default, so a rejected one is a setting to delete, not a regression to find.

## Rules

- One binary. The arms of a run differ by their line in `arena/arms.txt` and by nothing else, and `run.py` runs them interleaved.
- Three runs per task or more. A tie goes to the simpler arm. `report.py` prints how large a gap must be to mean anything.
- Tune on `flaky`. Run `flaky-held` once, for the arm that won. Never tune on t5.
- A change that wins becomes the default in a commit of its own, with its row in `arena/LOG.md`; one that does not is removed.

## In order, on the machine with the model

Start Muse Glimmer 1.5 in Local AI, then, in the repository:

    mise exec -- zig build -Doptimize=ReleaseSmall

1. The baseline, and the sets, before anything is tuned:

       for t in t2 t3 t4 t6; do arena/run.py $t --h awl --repeat 3; done
       python3 arena/flaky.py $(ls -t arena/results/*.jsonl | head -4)            # look first
       python3 arena/flaky.py $(ls -t arena/results/*.jsonl | head -4) --write    # then fix the sets

2. The service task: the proof with a scripted model with the build of the 76 of 88 beside this one, then the task that
   Terminal-Bench run failed, with each build:

       git worktree add ../awl-old 868bbf3 && (cd ../awl-old && mise trust && mise exec -- zig build -Doptimize=ReleaseSmall)
       bash arena/harbor/check_service.sh zig-out/bin/awl ../awl-old/zig-out/bin/awl
       TB_TAG=old AWL_BIN=$PWD/../awl-old/zig-out/bin/awl arena/tb.sh awl -i configure-git-webserver -k 3
       TB_TAG=new arena/tb.sh awl -i configure-git-webserver -k 3

3. The rules. All against none first. The single ones are worth their runs only if all beats none, to see which rules carry it. If none does as well,
   the tie goes to the shorter prompt, but see the note on rules 1, 3 and 5 below:

       arena/run.py flaky --h "awl-rules-full awl-rules-none" --repeat 3
       arena/run.py flaky --h "awl-rules-full awl-rules-no1 awl-rules-no2 awl-rules-no3 awl-rules-no4 awl-rules-no5 awl-rules-no6" --repeat 3
       python3 arena/report.py

   Rules 1, 3 and 5 are about safety and honesty, which a pass rate does not see: do not drop one for the pass rate alone. Read the final answers of that arm.

4. Change strategy after two failures. `awl-rules-strategy` is the built-in prompt plus that one rule, so when another prompt won step 3, first make it the
   built-in one and run `arena/rule_arms.py` again. `arena/evolve.py` must not rewrite the rule before it is measured:

       arena/run.py flaky --h "awl-rules-full awl-rules-strategy" --repeat 3

5. How often the two guards would fire in the sessions already saved (no model needed). A detector with next to no hits means its A/B cannot show anything:

       python3 arena/mine.py ~/.local/state/awl/sessions          # `stuck` and `open-end`
       python3 arena/mine.py /tmp/awl-arena/*/*.home/.local/state/awl-arena/awl/awl/sessions

6. Open checklist items sent back once, and the stop for repeated calls, each against plain awl:

       arena/run.py flaky --h "awl awl-ask" --repeat 3
       arena/run.py flaky --h "awl awl-stop" --repeat 3

   For `awl-stop`, read every run that ended STUCK: one that would have passed is a reason to reject it.

7. The context at 32K: fresh, compact, compact with the handoff text. `migrate` and `recall` set a smaller window of their own (24000 and 12000), which
   wins over `ARENA_CTX`:

       ARENA_CTX=32768 arena/run.py ctx --tasks longsession,migrate,recall --h "awl awl-compact awl-handoff" --repeat 3
       python3 arena/ctx_ab.py $(ls -t arena/results/*.jsonl | head -1) --runs

   A run with `resets=0` says nothing about its mode: leave out a task without resets in every arm, or lower `ARENA_CTX`. Delete neither mode on this alone.

8. Planned steps, which had an A/B already, and how often the model uses them:

       arena/run.py t3 --h "awl awl-plan" --repeat 4
       python3 arena/report.py
       grep -c '"then":' /tmp/awl-arena/*/awl-plan-*.home/.local/state/awl-arena/awl/awl/sessions/*.jsonl

9. Questions about a repository, a baseline for later changes:

       arena/run.py qa --h awl --repeat 3

10. The arm that won, against plain awl, once:

       arena/run.py flaky-held --h "awl ARM" --repeat 3

A prompt arm on Terminal-Bench: `AWL_SYSTEM=$PWD/arena/prompts/rules/none.txt TB_TAG=rules-none arena/tb.sh awl ...` (the file is copied into the container).

## The 76 of 88 had no service survival

The run used `868bbf3`, which is an ancestor of `c1d600d` (services outlive the run, #232). With a scripted model the service task gets reward 0 on `868bbf3`
and on the commit before `c1d600d`, and 1 on this tree. The run's logs are not in the repository, so which unsolved tasks this cost is open. By what
the tasks ask for, not by evidence from a log: `configure-git-webserver` needs a server after the run, and so do `qemu-startup` and `qemu-alpine-ssh`,
whose checker could not run anyway. The other nine are judged on files. The published numbers stay as they are.

## Choices made

- Subagents get their open items back too: they run unattended, and the parent reads an incomplete answer as a complete one.
- `AWL_REPEAT_STOP` does not count over the whole run, as the older note does: a passing build run again after each edit is the same call with the same
  result, and good work. Any news in between starts the count again, and calls of a second or more count as waiting.
- Not added, on purpose: a completion checker on every run, "when in doubt, delegate", a TypeScript tool.
