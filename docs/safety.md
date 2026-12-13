# Safety

- **Sandbox** (bubblewrap, required by default): the model's commands (bash and background jobs)
  run in one sandbox per session. They see the filesystem read-only and can write only to the project
  (git root or cwd), `/tmp`, build caches and `AWL_SANDBOX_WRITE` dirs. Hidden from them: `~/.ssh`,
  `~/.gnupg`, cloud/gh credentials (`~/.aws`, `~/.config/gcloud`, `~/.gemini`, `~/.config/gh`), keyrings, the Local AI key, awl's session files (all but this run's
  view, read-only), `/run/user` (D-Bus, Hyprland, keyring
  sockets), sockets under `/tmp` (two levels deep), the host's service sockets under `/run` (every one you could connect to when the sandbox starts, three folders deep, and any folder there you can enter but not list: docker, the system bus, and systemd-resolved, which would otherwise answer DNS for a command with no network; `AWL_SANDBOX_SOCKETS=path:path` keeps named ones), other processes, and any environment variable not on
  a short allowlist (names with TOKEN, KEY, SECRET, PASS, AUTH, ... never pass). They cannot create user
  namespaces. The project's `.git/config`, `.git/hooks`, `AGENTS.md`, `GEMINI.md` and `.agents/` are read-only to them,
  since git runs hooks and fsmonitor outside the sandbox and the next session reads those instructions.
  `.git` itself cannot be moved or replaced with another repository (one that is a symbolic link can: nothing can be mounted on a link), and a `.git` file (a linked worktree, a submodule) is read-only.
  One of these that does not exist yet cannot be made read-only, so if a command creates it awl moves it
  to `<name>.awl-refused` after that tool call and says so (`.git/commondir` too, which would point git at another config). Limits: only the project's own `.git/config` and `.git/hooks` are guarded. A submodule's (under `.git/modules`), and those of a repository a command creates inside the project and adds, are writable, and `git status` or `git diff` at the top then runs that config's programs outside the sandbox, so look for one before you run git there (`git status --ignore-submodules=all` is safe; awl's own `/diff` runs git that way); the files `.git` keeps for other linked worktrees (`.git/worktrees/NAME/commondir`) are writable too, so git run in such a worktree can be pointed at another config; a command can still break `.git` (remove `.git/HEAD`) and lay out a bare repository in the project folder itself, whose config git then reads there (`git status` fails with "must be run in a work tree": do not run an alias or a paged command before you have looked); an `AGENTS.md` in a subfolder is guarded
  for write/edit only (a command can still create or change one); a guarded file you approve mid-session is
  not read-only to commands until the next session; and in a folder with no `.git`, a repository the model
  creates with `git init` is its own, hooks and config included: look at them before you use git there.
- **No network unless you say yes.** Commands share a private localhost (a dev server started in the
  background is reachable from the next command) but nothing beyond it. When the model needs the
  internet it sets `network: true` on one bash call; awl shows the command and asks `allow? y/n` in every
  mode, for that call only. With no terminal (`awl -p`) the answer is no. `AWL_SANDBOX_NET=on` gives
  every command the network without asking. `AWL_NETWORK=off` refuses every such call without asking
  and overrides `AWL_SANDBOX_NET=on` (for sandboxes and CI where nobody should be asked).
- **Credentials in tool output are withheld.** Before a tool result reaches the model, the screen or the
  session file, awl replaces private key blocks, AWS key ids, GitHub tokens, `sk-` API keys, Slack tokens
  and JWTs with `[REDACTED]` and tells the model and you how many it withheld; files keep the real values.
  This holds for every `AWL_URL` (a localhost URL can be a proxy to a cloud model) and for a resumed
  session written before. `AWL_REDACT=off` sends tool output as it is (work on credential-handling code).
- write/edit follow the same write rule after resolving symlinks, and ask before every change to `.git`,
  `AGENTS.md`, `GEMINI.md` or `.agents/`; read refuses the hidden paths. Without `/usr/bin/bwrap` the model's commands
  are refused (install bubblewrap); `AWL_SANDBOX=off` turns all of it off. Your own `!cmd` is never
  sandboxed.
- `/undo` puts back the files the last turn wrote or edited (and removes files it created);
  repeat it to go further back. The model is told what was undone. Changes made by shell
  commands are not tracked.
- `/mode auto` (default) runs everything; `/mode ask` shows each edit's diff and each command
  and waits for y/n (p = always allow this command's prefix, e.g. `zig build`, for the session;
  a command that chains, substitutes or redirects still asks; a = allow the rest: switches to auto); `/mode plan` keeps files read-only and asks before
  commands, so the model investigates and proposes; its commands run with the project mounted read-only.
  `AWL_MODE` sets the starting mode. With no terminal (`awl -p`) nobody can approve, so `ask` refuses
  every command and file change.
- **A question shows all of what it asks about.** Above `allow? y/n` stands the whole command (or the
  file's path), unless the tool line already shows exactly that: `│` starts each of its lines, `┊` goes on
  with a long one. What you could not see is written out: control and invisible characters and direction
  overrides as `\u{202e}`, more than 40 spaces in a row as `[3000 spaces]`, more than two blank lines as
  `[199 blank lines]`. A command taller than the screen says how many rows it has, and `p` is offered only
  for a prefix the question can show in full. The agents view shows a background agent's question the same
  way; when it does not fit, `y` opens it instead of allowing it, and PgUp/PgDn move through it. What a
  file change writes is not shown whole: an edit shows 12 changed lines and says how many more there are,
  a write only its number of lines, and a guarded edit or a background agent's question only the path
  (`awl log 1 --full` in another terminal shows the newest session's calls). Right-to-left letters are shown as they are; a
  terminal that reorders them can show a command's words out of order.
- **Background agents** each run in a sandbox of their own. One gets the settings and the current mode
  (`auto` after `a`) of the awl that starts or continues it, but no allowed prefix and no network yes; no
  prompt or message changes its mode. Its questions wait until you answer. Commands of one agent cannot
  read another's session or answer its questions. What agents do share is the project and `/tmp`: a command
  in one can read and change another's `/tmp/awl-<pid>-*.log`, the full output of its long commands and jobs.
- **Earlier output in a later context.** Tool output cannot forge a message header in the session view, add a
  message to a resumed session, or put a checklist into the note after a context reset; a line close to a header
  (a space before it, say) can still be printed, and text planted in an output stays readable there. A
  resumed session is trusted as it is in the file, and so are the skills, prompts and `AGENTS.md` in your
  home folder: commands can change them only where you made those places writable (awl started in your home
  folder, `AWL_SANDBOX_WRITE` or `XDG_STATE_HOME` pointing there or at `/tmp`, `-r` with a file in the project,
  a skill that is a link into the project, `AWL_SANDBOX=off`).

## Where the sandbox is tested

Each row is a CI job or step (`.github/workflows/ci.yml`) that runs on every change, with no check
allowed to skip.

| Where | What is checked |
|---|---|
| Ubuntu 24.04, x86_64 and aarch64 | every suite, for the host build and for the release binary |
| Ubuntu 22.04 (bubblewrap 0.6) | every suite |
| Fedora, Debian 12, Arch Linux | the sandbox suite |
| root in a container | the sandbox suite: no capability survives into a command |
| Stock Ubuntu 24.04 | commands are refused with the reason; see below |
| A container without privileges, a host without bubblewrap | commands are refused with the reason; read/write keep their rules |
| `AWL_SANDBOX=off` | commands run; the environment allowlist still applies |
| WSL2 (Ubuntu 24.04 on a Windows runner; `wsl.yml`, on sandbox changes) | every suite on the release binary, and the WSL-only ways out: Windows programs through `/run/WSL`, the Windows drives, WSLg ([docs/wsl.md](wsl.md)) |
| WSL1 (`wsl.yml`) | not supported: commands are refused, and the reason names WSL1 and how to convert the distro to WSL2 |

Ubuntu 24.04 and later block unprivileged user namespaces through AppArmor, which stops bubblewrap.
awl then refuses the model's commands rather than run them unsandboxed. To let bubblewrap work:

    echo 'kernel.apparmor_restrict_unprivileged_userns=0' | sudo tee /etc/sysctl.d/60-awl-userns.conf
    sudo sysctl --system

That setting applies to every program on the machine, not only awl. WSL2 needs none of this:
bubblewrap works there as installed. Inside the sandbox on WSL the Windows drives (`/mnt/c`),
`/run/WSL` and `/mnt/wslg` are empty and Windows folders are gone from `PATH`, so the model's
commands cannot read Windows files or start Windows programs; a project on a Windows drive still
works. WSL1 is not supported (convert the distro: `wsl.exe --set-version <distro> 2`). awl runs
on Linux only.
