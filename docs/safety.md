# Safety

- **Sandbox** (bubblewrap, required by default): the model's commands (bash and background jobs)
  run in one sandbox per session. They see the filesystem read-only and can write only to the project
  (git root or cwd), `/tmp`, build caches and `AWL_SANDBOX_WRITE` dirs. Hidden from them: your home folder, but for the project and the few
  things a build needs ([below](#your-home-folder)), awl's session files (all but this run's
  view, read-only, which no other awl uses, also when both have the same pid in containers that share the state folder), `/run/user` (D-Bus, Hyprland, keyring
  sockets), sockets under `/tmp` (two levels deep; one that no process holds any more, over ten seconds old, is left as it is: nothing can answer on it), the host's service sockets under `/run` (every one you could connect to when the sandbox starts, three folders deep, and any folder there you can enter but not list: docker, the system bus, and systemd-resolved, which would otherwise answer DNS for a command with no network; `AWL_SANDBOX_SOCKETS=path:path` keeps named ones), every other socket outside `/tmp`, `/run` and the project that the kernel lists with a path (`/proc/net/unix`) and that you could connect to, at any depth (lxd's and incus's under `/var`, which give root to their group; not SSSD's name lookups in `/var/lib/sss/pipes`; the project's own sockets too where the project holds `~/.config`), other processes, and any environment variable not on
  a short allowlist (names with TOKEN, KEY, SECRET, PASS, AUTH, ... never pass). They get none of the
  descriptors that whoever started awl left open. They cannot create user namespaces, and cannot use the kernel keyring: `add_key`, `keyctl` and `request_key` fail with EPERM, for
  32-bit and x32 programs too (other 32-bit calls work), in every mode, in the sandbox's own long-lived processes
  as well, and `/proc/keys` and `/proc/key-users` are unreadable. The keyring is not namespaced, so a command could otherwise
  list the keys of your other login sessions, read and add keys in your session's keyring that outlive awl, and
  make the kernel run the host's `request-key` helpers as root outside the sandbox (a DNS lookup from a command
  with no network). `io_uring` fails with EPERM the same way, as in Docker's default profile: a second way into
  most of the kernel that commands do not need (libuv, node's, falls back to plain calls). So does
  `socket(AF_VSOCK)`, in every mode: the network namespace does not cover vsock, so with `vsock_loopback`
  or a VM's vsock transport loaded a command with no network could still reach listeners on the host. A
  32-bit program whose C library makes sockets through `socketcall` (glibc built for kernels before 4.3)
  can make no socket; one that calls `socket` directly can. The project's `.git/config`, `.git/hooks`, `AGENTS.md`, `GEMINI.md`, `.agents/` and mise's configs
  (`mise.toml`, `.mise.toml`, their `.local` twins, `.mise/`, `.config/mise/`, `.config/mise.toml`) are read-only to them,
  since git runs hooks and fsmonitor outside the sandbox, the next session reads those instructions, and mise
  runs a trusted config's hooks and `[env]` in your shell at every prompt.
  So are the files in which other tools name programs to start: Claude Code's `.claude/settings.json` and `.claude/settings.local.json`
  (hooks), `.mcp.json`, VS Code's `.vscode/tasks.json`, Zed's `.zed/settings.json` (MCP servers, agents) and `.zed/tasks.json`, direnv's `.envrc`, Cursor's `.cursor/mcp.json` and `.cursor/hooks.json`,
  Gemini CLI's `.gemini/settings.json`, Codex's `.codex/config.toml` and `.codex/hooks.json`, and Dev Containers'
  `.devcontainer/devcontainer.json` and `.devcontainer.json` (`initializeCommand` runs on your machine, not in the container); what
  lies beside them, and the scripts they name, is not guarded. Nor is `.vscode/settings.json`, a file people
  often change: in a folder VS Code trusts it can name the program that a terminal or an extension starts, so look at it
  before you open the project there.
  `AGENTS.md` or `.git/hooks` may be a symbolic link: then the file it names is read-only.
- **Your home folder** is empty to the model, commands and `read` alike, except for the project and what
  is listed under [Your home folder](#your-home-folder). `AWL_SANDBOX_HOME=path:path` shows more.
- **Files you hide** with `AWL_SANDBOX_HIDE=path:path` (a `.env`, a `keys/` folder) are unreadable to
  commands and refused by `read`, `write` and `edit`, also with `AWL_SANDBOX=off`, where commands can still
  read them and awl says so at the start. What it does and does not cover: [Hiding files from the model](#hiding-files-from-the-model).
- **Git on your side of the sandbox.** git runs programs its config names, so a command may not decide
  which config your git reads. One rule: in the project's `.git`, every file that names a config, hooks
  or another git folder is read-only to commands, and neither it nor a folder above it can be moved. That covers
  `config`, `hooks`, a `.git` file (linked worktree, submodule), and the `commondir` and
  `config.worktree` of linked worktrees that lie outside the folders commands can write, however many there are
  (with `AWL_SANDBOX=docker` or a Linux before 5.12, several hundred can be too many, and commands are refused).
  When the project is itself a linked worktree, commands can also write the main repository's `.git`,
  under the same rule, because git keeps the index, branches and objects there.
  A guarded path that does not exist yet cannot be made read-only, so if one that was not there appears while a command
  or background job runs, awl moves it to `<name>.awl-refused` after that tool call and says so; if you made it just then, move it
  back. One you make while nothing of the model's runs is yours, and stays (`.git/commondir`, which normally does not exist;
  and `HEAD` at the top of a project that has a `.git`, when the files beside it make the folder a repository of its own).
  Where a command puts a link in the place of the folder (`ln -s ~/.claude .claude`), awl moves the link, not the file it leads to. No command can replace or
  remove a guarded symbolic link. With `AWL_SANDBOX=docker`, or a kernel that cannot mount on a link, one can: awl cannot tell then
  whether you or a command did, keeps what is there, says so, and the next command has it read-only. A git command that stops on one of these (a reset, checkout or
  pull that changes `AGENTS.md` or adds a skill) tells the model to ask you to run it yourself, as
  `!command` at awl's prompt or as plain `command` in a terminal, and to check `git status`; awl shows you
  the command too, and quotes it only when it is one plain git invocation. awl's own `/diff` runs git inside a sandbox, with the project read-only
  (`.git/lfs` is an empty throwaway folder there, for Git LFS's filter).
  An unfinished rebase or cherry-pick acts on your own `git rebase --continue` or
  `git cherry-pick --continue`: `exec` lines, a merge strategy, which git runs as the program
  `git-merge-<name>`, and strategy options (`--index-output` writes a file anywhere). When awl ends, a
  `.git/rebase-merge` or `.git/sequencer` (the project's, or another worktree's) that holds any of these
  that was not in it when awl started is moved to `<name>.awl-refused`, and awl says so. Until then it
  belongs to the model: a rebase of its own that stops on a conflict goes on in its next tool call.
  A rebase with none of them, and one you started, stay; one the model leaves stopped with `-X` options
  is moved too.
- **What git can still be made to run.** These stay open, because closing them would stop commands from
  using git in the project at all:
  - *A repository inside the project.* A command can create one in any subfolder, or change the config of a
    submodule (`.git/modules/NAME/config`) or of a linked worktree kept inside the project. git you run in
    that folder uses that config. If the repository is also in the index (`git add`, a submodule), `git status`, `git diff`
    and `git commit` at the top of the project run it too. `git status --ignore-submodules=all` and
    `git diff --ignore-submodules=all` do not.
  - *While a command or background job is running*, what awl moves aside only after a tool call is in
    place: new hooks where there was no `.git/hooks`, a `.git/commondir` that names another config, or a repository laid out in the project folder after `.git/HEAD` was removed. The same holds
    if awl is killed or its terminal closed in the middle of a command. `git config --global safe.bareRepository explicit` makes your git refuse the last.
  - *While awl is running*, an unfinished rebase or cherry-pick that a command left, `exec` lines and all,
    is in place for your git in another terminal, and stays if awl is killed. If `git status` reports a
    rebase you did not start, read `.git/rebase-merge/git-rebase-todo` or use `git rebase --abort`.
  - *Files your own config points at inside the project* (`core.hooksPath = .husky`, an `include`) are
    ordinary project files, like a Makefile. So are the files of the git hook managers, which are often edited on purpose:
    `.pre-commit-config.yaml`, lefthook's (`lefthook.yml` and its other names) and the scripts in `.husky`. A command can
    change them without a question, and if you installed that tool's hook, your next `git commit` runs what they say. Look
    at them in `git diff` before you commit.
  - A linked worktree you add while awl is running is guarded from the next start of awl. In a folder with no `.git`, a repository the model
    creates with `git init` is its own, hooks and config included.
- **The host's abstract Unix sockets** (names that start with a zero byte: an X server's `@/tmp/.X11-unix/X0`, a
  D-Bus on an abstract address) are not files, so hiding files does not hide them. A command with no network has a
  network namespace of its own, without them. A command with the network (`network: true`, `/network on`,
  `AWL_SANDBOX_NET=on`) is in the host's: there a Landlock scope, on the commands' processes only, refuses to connect
  or send to one made outside them (EPERM). Commands and background jobs of the same sandbox reach each other's. So
  such a command cannot use the host's X display or another program that way, one you started with `!` included, and no
  setting lets one through (`AWL_SANDBOX_SOCKETS` names paths). awl, MCP servers, the clipboard's tool and your
  `!commands` are not limited. The scope takes Linux 6.12 or later with Landlock. Without it commands run as before,
  **these sockets stay reachable** to a command with the network, and awl says so once, after the first such command.
  Where the kernel has it and awl cannot take it just then (a process limit, no memory), that command is refused, as when
  a fork fails, and the next one tries again.
  With `AWL_SANDBOX=docker` the container's network has none of the host's.
- **tmux's and Herdr's control sockets.** Whoever connects to one runs programs in your terminals, outside the
  sandbox. awl makes tmux's folder (`/tmp/tmux-UID`, or the one in `TMUX_TMPDIR`) if it is not there and puts an
  empty one over it for commands, so a tmux you start later is out of reach too. Herdr's sockets are among
  your own files (`~/.config/herdr`): where commands see that folder (the project is your home folder,
  `~/.config` or a dotfiles repository), each socket is hidden and the files stay as they are, for git too. The
  sockets that `HERDR_SOCKET_PATH`, `HERDR_CLIENT_SOCKET_PATH` and `TMUX` name are hidden wherever they are. When
  Herdr starts, starts again or opens a new session there, or tmux's folder is removed, awl ends the sandbox: the
  running command and background jobs end, the model and you are told, and the next command has the new socket
  hidden. `AWL_SANDBOX_SOCKETS` keeps one you name.
  - *What stays open:* a process already running that connects in a tight loop can get through in the
    milliseconds before awl stops it (50 where awl cannot watch: no inotify instance left, or
    `~/.config/herdr` a link to nothing). So can one on a socket deeper than two folders in `/tmp`, or in the
    project, that no variable of awl's names; on screen's or zellij's when they start after awl; and on
    another program's socket made in the project while awl runs. Working in a project folder, not
    in your home folder or `~/.config`, keeps Herdr's sockets out of sight altogether.
  - *What awl itself sends:* in a pane of Herdr awl, not a command, reports to the socket in `HERDR_SOCKET_PATH` the pane's
    id, the name `awl`, a number that grows and one word, `idle`, `working` or `blocked`, and on exit that it left. No prompt, command, path or
    title is sent, and the answer is not read. awl closes each connection at once and waits for nothing, so a Herdr that hangs or is gone does not hold it up; a report that
    could not be sent is tried again once a second, 30 times at most, in a turn and at the prompt. `awl -p` and the question whether to trust
    the folder send theirs once; `awl -p` does not send it again after Ctrl-Z and `fg` either.
- **A guarded file that is replaced while awl runs.** git saves `.git/config` (`git config`, `git push -u`) and many
  editors `AGENTS.md` by renaming a new file over the old one. The read-only mount goes with the old file, and
  nothing unprivileged can stop that. awl ends the sandbox when it happens, and also when you move or remove such a file or approve
  a write to one: the running command and background jobs end, the model's tool result says
  `[sandbox stopped: a file that is read-only to commands ...]`, and the next command
  starts a new sandbox with the new file read-only.
  - *What stays open:* a process already running that waits for this can write to the file before awl ends it, once or, in a
    tight loop, many times. One write is enough: it stays in the file, and git runs the programs that
    `.git/config` and hooks name. If a command, a background job or something one left was running, awl shows a note that names the
    file: look at it before you use git there again.
  - *A file that is there again.* One that was there in this session, went away (another branch, a stash,
    a rebase, an editor's save, your `rm`) and comes back is never moved, whoever made it. If a command or
    background job was running then, awl cannot tell whether you or it made the file: it says so, keeps the file, and ends the
    sandbox so that the next command has it read-only. Until the running command returns, commands can write to it.
  - When other programs use up inotify's instances or watches (`fs.inotify.max_user_instances`,
    `fs.inotify.max_user_watches`), awl looks 20 times a second instead of being woken, and says so once. Commands with
    `AWL_SANDBOX_HIDE` do not run then.
  - With `AWL_SANDBOX=docker` this needs the container's first process to be visible to awl; where it is not
    (a daemon on another machine or in a VM), a replaced file is writable to commands until awl is started again.
- Other limit: an `AGENTS.md` in a subfolder is guarded for write/edit only (a command can still create or
  change one).
- **Instruction files follow the rule of `read`.** A project's `AGENTS.md`, `GEMINI.md`, skill or prompt file that is a link to a file
  hidden from the model, or that is not a regular file, is left out, whoever made the link; for an `AGENTS.md` and a hidden skill awl says so. A link to a file that commands
  can read works as before. If your project's `AGENTS.md` is a link to a file in your home folder, `AWL_SANDBOX_HOME` with that file's
  folder brings it back. Your own `~/.config/awl/AGENTS.md`, prompts and skills may be links to anywhere, also when awl runs in
  those folders. When it runs in `~/.agents`, commands can write your skills there, and awl follows a link they make as if it were yours.
- **A file system mounted while awl runs** (a USB stick, a network share) comes read-only to commands, like the rest of the file system,
  unless it is in a folder they may write; one in or over a guarded path there is read-only too. Where the host shares its mounts with the
  sandbox, as with systemd, it appears there within a moment, and goes when you unmount it. It does not matter whether the mount itself is shared, private or a slave.
  A command that runs at that moment has some milliseconds in which it can write to it. When awl cannot make it read-only (a command
  already has a file open there for writing, or a Linux before 5.12), it ends the sandbox and says so, and the next command has it read-only.
  One in a folder that commands cannot enter is left as it is, and awl looks at it again before each command: if that folder is opened while a
  command or background job runs, they can write to it until the next command starts. One that lands below a mount of the sandbox's own
  stays out of reach and changes nothing: commands keep their own empty `/run/user` when you log out and in again, also when you first log in while awl runs. That needs a
  `/run/user` when the sandbox starts; systemd makes it at boot.
- **No network unless you say yes.** Commands share a private localhost (a dev server started in the
  background is reachable from the next command) but nothing beyond it. When the model needs the
  internet it sets `network: true` on one bash call, or calls `fetch` with a URL; awl shows the command or
  URL and asks in every mode but Full access, for that call only. `fetch` runs in awl itself, outside the
  sandbox, so it gets the same question, and a yes covers that site only: a redirect to another scheme, host or
  port stops the fetch and tells the model where it leads, so fetching that URL asks again. With no terminal (`awl -p`) the answer is no. `AWL_SANDBOX_NET=on`, or
  `/network on` typed by you (the model cannot), gives every command the network without asking until
  `/network off` (plan-mode commands stay offline); the sandbox restarts for it, ending background jobs in it. `AWL_NETWORK=off` refuses every
  such call without asking and overrides both (for sandboxes and CI where nobody should be asked).
  - **A name can lead to this computer or the local network.** awl looks a host name up only after your yes, so that no name server hears of it
    before. When `fetch` then finds an address that is not public (this computer, a private network, a cloud machine's metadata address), it asks a second time, before it connects, and says which:
    `docs.example.com is 127.0.0.1: this computer`. It connects to the address it named. A redirect within the site looks the name up again; another such address asks again.
    A URL that itself says `localhost` or an address gets one question. Where `fetch` runs without asking (Full access, or Auto with `/network on` or without the sandbox) there is no such question,
    and none for a command with `network: true`, which can reach the same places.
  - **Your yes is for the files the command names, as they were when awl asked.** A background job, your editor or another program can
    change `fetch.sh` while the question about `sh fetch.sh` stands. So awl looks at these files when it asks and twice after your `y`: at once,
    and again after its snapshot for `/undo`, as the last thing before it starts the command's sandbox. It looks at `package.json` for npm, pnpm, yarn
    and bun and at the makefile for make too. It compares size, times, inode and what is in them. If one was changed, made or removed, nothing
    runs: awl names it and asks again. While a background job that awl knows of runs, the question says which of these files it can change. A process that
    a command left behind with its output sent elsewhere (`cmd >log 2>&1 &`) is not known to awl: the question does not mention it, so a
    question without that sentence does not mean that nothing runs. The looks after your `y` still find what it changed.
    - awl reads up to 64 MB for one look. Of a file past that, or one it cannot read, it compares only size, times and inode. A program that has such a
      file mapped can change it without a trace there. The question names these files when commands can write them.
    - A file of the kernel's (`/proc`, `/sys`) does not count: it is made anew at each look, and no command can store a script there. awl goes by the file
      system the file is on, so a link into `/proc` does not count either, and a file reached through `/proc/self/cwd` does.
    - When the path of a named file, with its folder, is too long for awl (over 4095 bytes), the command does not run.
  - **Not covered: a change after the last look**, before the shell reads the script or while it does. The command's sandbox still has to start then, which
    takes some hundredths of a second, with Docker longer. A background job can see that moment coming (the project folder is opened, for example) and change the
    file just then. The looks make this harder. They do not rule it out.
  - Not covered either: a file that the script itself loads, what a program finds by itself from a folder or a module name
    (`node .`, `go run .`, `python3 -m pkg`, `just`), a file named by a pattern or a variable (`sh *.sh`, `sh $F`) or joined to other text in a
    way awl does not take apart (`make -kfb.mk`, `a.sh,b.sh`; it does see `<a.sh>out`, `--file=a.sh` and `-fa.mk`), a named pipe, what changed before the
    question, and a change while the command runs. With `AWL_SANDBOX=docker` and a `/tmp` of its own (`AWL_SANDBOX_TMP`), awl looks at the host's
    `/tmp`, not at the command's. Read a script before you say yes to it.
- **Your git login works for a command you said yes to, and no command can read it.** When the question is about
  `git push` (or `fetch`, `pull`, `clone`, `ls-remote`), awl asks git's credential helpers and `gh` for your login, outside
  the sandbox, and the question names the repository and the account. After a yes the command's git talks to a relay
  that awl runs on the host's loopback for this one command; the relay adds the login and speaks https to the host itself. So the token is in no file,
  variable or process that the command, a hook of the project or anything else in the sandbox can see.
  - The relay adds the login to git's own requests for that one repository and to nothing else. Requests for other repositories of the same host that
    reach it (git rewrites addresses that begin alike) go on over https without it; the host's API and Git LFS are refused. After a yes to a command that only reads, it refuses a push. It wants a password made for the command,
    and ends with it, so another command of the session cannot use it: it has no network, or, after `/network on`, not the password. (Only there, in plan mode, could a
    background job read the repository with it, if a program of the approved command hands it over while that runs.) A remote changed after the question gets no login.
  - **While the command runs, everything it starts can do what the question says.** A `pre-push` hook of the project, or a script chained to the
    push, can push something else to the same repository. It cannot keep the login for later.
  - The login goes to the host in the question, and which login that is, is up to your helpers: one that answers for every host gives it to any host you say yes to. Read the host.
  - An SSH remote (`git@github.com:you/repo.git`) goes the same way, over https with `gh`'s login. Your SSH keys and
    agent are not used. A host alias from `~/.ssh/config` is not followed: the result says which address to give the remote.
  - awl runs only programs and git settings for this that commands cannot write: not a `gh` in the project, nor a
    credential helper there, also when a file that your git config includes names it. awl reads git's login settings once, checks where each comes from,
    and hands git exactly those; when it cannot read them all, it looks for no login.
    No git that awl runs outside the sandbox writes a log (`trace2`), wherever a config file says to.
  - With no login found awl changes nothing: a push that works with credentials of the project's own works as before.
  - **Full access lends the login without asking, for less.** So does `awl -p` with Full access, where nobody is watching. It is lent for a push to a branch of this project's own repository, and
    `gh pr create` and `gh pr view` there. The project's own repository is its `origin` (or its only remote) as it was when awl started.
    awl refuses the default branch, a force push, deleting a branch, tags, push options, signed pushes, any other repository, and every push with a
    new commit that changes `.github/workflows`; one refused branch refuses the whole push. When the project's remotes changed since then, or a file that
    commands can write has a say in git's `remote` or `url` settings, it lends nothing. `git fetch`, `pull` and `clone` get no login.
    With [`/approve safe`](#safe-commands-without-a-question) on, Full access lends nothing by itself: what needs the login asks, and `awl -p` refuses it.
    - The push itself is judged, not the command, so a hook or a script gets no more. awl keeps it in a repository of its own outside the
      sandbox, fetches the branches' history from the host, checks the two together, and sends on exactly what it checked. What it cannot check
      (over 256 MB, over 2000 new commits, a shallow clone, a folder that the host does not give out, a host that does not answer) it refuses.
    - One line names each branch that went out, from the host's answer. When awl cannot tell from an answer, for example as the command was stopped, it says `may have pushed`. The session record says whether Full access or a yes lent the login (`awl log` shows it).
    - **What this still allows, with nobody asked:** any program in the command can add commits to any branch but the default one, also one that somebody
      else works on or that a deployment follows, make new branches, and open pull requests. A push can start the workflows the repository has, and they run the
      files in the push, with whatever secrets they are given.
  - No question, no login, anywhere else: `/network on` and `AWL_SANDBOX_NET=on` ask nothing, so awl lends none there. In plan mode a yes lets git read,
    never push. `AWL_NETWORK=off` refuses the command. With `AWL_SANDBOX=docker` the container has no way to the relay. With
    `AWL_SANDBOX=off` commands run as you and git finds your login itself. Each time a login is missing, the result and the
    screen say why and what to do.
  - **`gh pr create` and `gh pr view` get it too**, and `git push && gh pr create` asks once for both. `gh` talks to a socket that only its own
    sandbox has. awl does not pass on what `gh` sends: it knows these two commands' requests, and asks GitHub in its own words, about the repository
    in the question and, when that is a fork, the name, id, description and settings of the one it was forked from. So a program in the command can open a pull request there while it runs, and can do nothing else with
    the login. After a yes to `gh pr view`, and in plan mode, it can only read them. Every other `gh` command is refused, and the result says to run it yourself with `!`. When you show `~/.config/gh` to commands
    (`AWL_SANDBOX_HOME`), `gh` has your login anyway, and awl leaves it as it is.
- **Credentials in tool output are withheld.** Before a tool result reaches the model, the screen or the
  session file, awl replaces private key blocks, AWS key ids and secret keys, GitHub, GitLab, Hugging Face
  and npm tokens, `sk-` API keys, Stripe and Google API keys, Slack tokens and JWTs with `[REDACTED]` and
  tells the model and you how many it withheld; files keep the real values. Where a command's output, a
  line read shows, an agy answer or an MCP result is cut short, a key cut in two goes with the cut; the
  files the model attaches for the advisor are redacted too.
  The key awl sends to your model server, if it has 8 bytes or more, is withheld from
  that server's error messages whatever its shape, also with JSON escapes or percent-encoded. When `AWL_KEY_CMD` fails, awl shows its
  error text without the words that may be a new key: 16 bytes or more with a digit in it, or 32 letters or more and nothing else. A path
  under `/home`, `/usr` and the like and the host of a URL show, not its user or password; a relative path or a bare host name is a word as any other. Any
  other word shows, so a short password does.
  A private key is known by its BEGIN line, also when each line has a number, a path, a diff mark or
  indentation before it, or by its END line after full lines of base64. `read` looks in the whole file, so a
  part of a key shows nothing either. Not known: lines from a key's middle that a command prints with neither
  BEGIN nor END, a key with something after each line (`cat -A`, quotes in source code), one whose lines have
  unlike text before them (`git blame` over several commits), and one joined with spaces on a single line.
  Nor, in the view of a background job whose log is over 64 KB (it shows the last part, on your screen only), a
  private key that has something before each line and starts before that part.
  This holds for every `AWL_URL` (a localhost URL can be a proxy to a cloud model) and for a resumed
  session written before. `AWL_REDACT=off` sends tool output as it is (work on credential-handling code).
- write/edit follow the same write rule after resolving symlinks, and ask before every change to `.git`,
  `AGENTS.md`, `GEMINI.md`, `.agents/` or another of the files listed above; read refuses the hidden paths. Without `/usr/bin/bwrap` the model's commands
  are refused (`awl setup` shows the step), and `awl -p` stops before it starts
  ([Running awl in a benchmark or CI container](#running-awl-in-a-benchmark-or-ci-container)); `AWL_SANDBOX=off` turns all of it off. Your own `!` command (`!ls`) is never
  sandboxed.
- `/undo` puts back what the last turn wrote, edited or changed with commands, and removes files it created;
  repeat it to go further back. The model is told what was undone. **What `/undo` or `/rewind` overwrites or
  removes is copied first:** if a file holds anything but what awl's own write or edit last left there (your edit, a command's output,
  another conversation's or another awl's text), `/undo` first copies it and names the copy. An answer names at most 100
  files put back without such a copy, 100 with one and 100 that stay as they are; for more it says how many there are, how many copies, and the folder
  that holds them, each under its path. A line end, a control character or a byte that is no UTF-8 in a file's name makes
  the copy's name plain ASCII with `_`, so that the path shown opens. It looks at each file right before it
  replaces it. The same goes for a text that a write, an edit or a command of that turn met in a file that the turn had
  changed before. If no copy can be made, or the file cannot be read, it stays and `/undo` says so; if a file cannot be
  written, `/undo` names a copy of what it was before the turn.
  A text goes back to the file it came from: a link there now is replaced (its target is not touched). The copy of a link is
  a plain file that holds the link's target as text, `<name>.link-target`, and the answer says so: nothing awl puts under `kept/` is
  a link, and awl makes each copy through a handle on the new folder, following no link. If
  the file's folder is a link now, awl changes the file there only inside the project and only where it finds its own last text of
  that file (the folder was moved); otherwise it leaves what is there alone and names a copy of the text.
  Copies are in `~/.local/state/awl/sessions/undo/kept/`, readable for you only and hidden from commands. They stay at least 7 days: awl
  removes a folder of copies 7 days after it first saw it as a week old, so a wrong clock does not cost a new one. What you put
  into `kept/` yourself stays. If `kept/` itself is a link, awl keeps no copy there, and `/undo` leaves the file alone and says so.
  Not kept: what is saved and overwritten again while one command runs, a text over 16 MB that a later write or command of
  the turn replaces, what commands overwrite where they are not tracked (below), and a save in the instant between
  that look and the replacement.
  Each conversation undoes its own turns, and those of a deleted one, whichever awl deleted it. Until an `/undo`, what
  the turns wrote over is in memory: it is gone when awl exits. An awl that is killed in the middle of an `/undo` leaves the
  files after that point as they were, and they cannot be undone later; what commands had changed is still in the repository below.
  For commands awl records, before and after each one,
  the working directory in a git
  repository of its own under `~/.local/state/awl/sessions/undo/` (hidden from commands, which can
  neither read nor change it; the project's `.git` is never written; `.gitignore`d files are left
  out; no line-ending or filter conversion). Before the first record of a folder, that git copies what the packs of the
  project's own repository hold of the folder's files, to save the time of compressing them again (a copy that takes over 2 s is given up): every file is still read, and what is
  copied is complete, so an `/undo` needs nothing of the project's `.git`, not even when a command deleted it. An object
  whose bytes do not match its name is never written back. That git finds no other git to run, so it never runs
  one in a nested repository, whose config could run commands outside the sandbox. In the sandbox
  that git runs in a bubblewrap of its own with the commands' view (secrets hidden, no network,
  the working directory read-only, that repository writable, no network even when commands
  have it; started once and again whenever the commands' sandbox restarts, each git call joins
  it), so a command that swaps a folder for
  a link to `~/.ssh` while git reads gets nothing into the repository. Undo puts each file the
  commands changed back as it was before the first command that changed it. It leaves alone
  a guarded file (`AGENTS.md`, `.agents`, the git folder) and its `.awl-refused` copy, and never removes a file that was
  there before the command without being in its record (ignored, unreadable, in a nested repository).
  A file or folder that is put back gets its owner, group and permissions back, no permission to read or write that it lost since. `/undo`
  says what it could not give back (another owner takes root) and what it does not know: then the file is readable for you only. Without the
  owner or the group it gets no setuid or setgid bit. A command that changed only an owner or a permission other than the executable bit is not seen.
  Each record is a pair of trees, before and after a command: a change made while a command runs
  (your editor, a background job, another session) counts as the command's, and undo puts it
  back too, with a copy. A file the turn created that a `.gitignore` the turn changed then ignores never
  reaches a tree: undo names it ("left in place") and does not remove it.
  It acts in each folder through a handle opened without following links, so a link swapped in
  meanwhile does not move it outside the working directory. What it wrote back stays in that repository for 7 days
  (`refs/undo/*`). If git fails, nothing changes; if it fails again on the next `/undo`, or in a rewind, what that turn's commands
  changed stays, and the rest is undone. An `/undo` that puts nothing back says so and does not go on to an earlier turn in the same step. One undo reads at most
  256 MB from it. Not tracked: without `git`, when the working directory is your home
  folder, `/` or holds awl's state folder, files over 16 MB and files that
  commands cannot read (`/undo` names both), files inside a nested git repository, what a background job changes after the turn's last command, for the rest of the session once a snapshot takes
  over 5 s (the session's first: the folder is then skipped for a day, as no command of that
  session had run yet) or 2 s (later ones), and in `-p` runs. When git cannot make a record, awl tries again with the next command, and after three
  such failures in a row it makes no more in that session. It also makes no more when the disk with its state folder is almost full: under
  500 MB free, or under a tenth of a disk smaller than 5 GB. It looks at
  this before the session's first record and after each one, so a single large record can still fill the disk. The same holds when the
  repository of that folder has over 2 GB; awl looks at the size now and then, so it can be somewhat more. awl says so and why when it
  stops. What is recorded can still be undone while there is room for the copies that `/undo` makes and for git.
  **After a turn that ran a command awl did not record** (one of the above, or one that goes on in the background), the
  first `/undo` changes nothing and says why; the next one undoes the turn before. If awl has a record of a part of that turn, `/undo` puts that part back
  and says that a command was not recorded. `/rewind` says it too. The same holds for a file over 16 MB, and awl names it: when awl wrote it and could
  not keep what was there, and when a command made, changed or removed it. For that awl compares the size and the time of the last change of such files before
  and after each command, so what a background job writes to a big log while a later command runs counts for that command's turn too. The turn
  can still be undone; when it changed nothing else, `/undo` stops there once and names the log, once for all such turns in a row. awl does not notice when a command changed only
  what it cannot see, such as an ignored file or one in a nested repository: `/undo` then goes on to the turn before.
  Whenever the turn it undid was not the last one, `/undo` says so and shows the start of that turn's prompt, on the screen only: the model
  is not told it, as the prompt can come from a conversation that you deleted or rewound.
- **Four permission modes**, least to most allowed. `/mode NAME` picks one (Shift-Tab cycles all but Full access); `AWL_MODE` sets
  the first (the value in brackets; the name works too: `supervised`, `auto-accept-edits`, `full-access`).

  | Mode | An edit (write/edit) | A command (bash) | A command with `network: true`, or `fetch` | A write outside the project |
  |---|---|---|---|---|
  | **Supervised** (`ask`): ask before commands and file changes | asks | asks | asks | refused |
  | **Auto-accept edits** (`edits`): auto-approve edits, ask before other actions | runs | asks | asks | refused |
  | **Auto** (`auto`, the default): commands and edits run in the sandbox without asking; the network and guarded files still ask | runs | runs | asks | refused |
  | **Full access** (`full`): commands, edits and the network run without asking, including fetch and localhost; the sandbox still confines files, and guarded files still ask | runs | runs | runs | refused |

  With [`AWL_APPROVE=safe`](#safe-commands-without-a-question), a switch beside the modes, "asks" about a command or `fetch`
  becomes "runs, if awl knows that it destroys nothing; else asks". The other columns, and Plan, stay as they are.

  "Outside the project" means outside what commands may write (the project, `/tmp`, build caches,
  `AWL_SANDBOX_WRITE`): no mode asks about it, every mode refuses it. In each of the four modes a write or edit to a
  guarded file (`.git`, `AGENTS.md`, `GEMINI.md`, `.agents/` and the others listed at the top) asks; Plan (below) refuses it without
  asking. `AWL_NETWORK=off` refuses the
  network. **Full access gives the network away without a question.** `fetch` runs in awl itself, outside
  the sandbox, so it reaches anything the host can: services on the host's localhost, the LAN, the cloud
  metadata address 169.254.169.254. A command with `network: true` runs with the host network, the host's
  localhost included. What Full access keeps is bubblewrap for files: commands still see only what the
  sandbox shows, write only where it lets them, and a command without `network: true` stays offline.
  Shift-Tab never enters Full access: only `/mode full` or `AWL_MODE=full` does, and Shift-Tab from it goes
  to Supervised.
  With `AWL_SANDBOX=off` nothing confines commands or guards files, the network question never comes up (but for a
  `fetch` you were asked about whose name leads to an address that is not public), and Auto runs
  them as Full access does.
  A question about an edit shows its diff first. At a command's question `p` allows its prefix (e.g.
  `zig build`) until the conversation ends: after `/new` or `/resume` it asks again. A command that chains,
  redirects or substitutes (`$(…)`, and `${…}`, which can run what a string holds) still asks. `p` is there only
  for commands on a list: those whose arguments name files or things (`ls`, `rg`, `git log`), and build and
  test tools (`make`, `cargo test`, `npm run`, `./gradlew`). Allowing one of those is allowing whatever the
  project's own code and build files do, and what their options can start. Programs that run or evaluate what
  they are given (`python3`, `sh`, `env`, `find`, `printf`, `test`, `trap`), and ones that can delete or overwrite
  any file (`rm`, `sort`, `tree`, also `git diff --output`), ask each time, as does `rg --pre`.
  (awl reads the command as it is written: an option it cannot see there, such as a file named `--pre=x` behind a
  `*`, runs unasked, in the sandbox like the rest.) In
  Supervised and Auto-accept edits `a` allows the rest: the mode becomes Auto. With no terminal
  (`awl -p`) nobody can approve, so what a mode would ask about is refused: Supervised refuses every
  command and file change, Auto-accept edits every command, Supervised, Auto-accept edits and Auto
  every command with `network: true` and every `fetch`, and each of the four, like Plan, a guarded file.
- **When the project is your home folder**, what runs can change any of your files there, also the ones your shell starts from, such as `~/.bashrc`. `/undo` covers little or
  nothing of it. So awl starts in Supervised there. A mode you chose stays: with `AWL_MODE`, in the
  environment or the settings file, or with `--dangerously-skip-permissions`. awl says at the start what the mode allows there, and again when you choose one that asks less or turn `/approve safe` on.
  - It does so in your home folder, in a folder that holds it, in `/`, and in awl's own state folder. What counts is the project, which commands can write, and not the folder you start in: with a `.git` in your home,
    a subfolder without one of its own is part of that project.
  - The same holds in any project while `AWL_SANDBOX_WRITE` names your home folder or a folder that holds it, because commands can then write there.
  - `awl -p` and awl without a terminal **do not start there** unless you chose a mode, since nobody could answer: they stop before their first request with exit status 2 and the reason on stderr, in `--output-format json`'s `error` and in
    `AWL_SUMMARY`. `AWL_MODE=auto` runs as before, with one line on stderr that says what that allows. `AWL_APPROVE=safe` is no choice of a mode.
  - `awl acp` is Supervised there too: its questions go to the editor, and a session's first answer says why. The editor can choose another mode, and one that is set to approve
    by itself answers for you ([acp.md](acp.md)). A subagent is read-only everywhere.
  - `awl --bg` started by hand is Supervised there too, since its questions wait in the agents view. It says so on the stderr it was started with, and again each time it waits for you. A script that starts it there sets `AWL_MODE=auto`.
  - Everywhere else nothing changes, and awl says nothing. **`AWL_SANDBOX` has no part in this:** `off` makes no other project count, and does not stop this in your home folder. awl says at its start when it is `off`, `awl -p` in one line on stderr.
  - **Two limits.** A home folder that is itself under `/tmp` counts only when the project is it or holds it: commands can write all of `/tmp` from any project, so such a home is open to them everywhere.
    And a settings file that commands can write is not used while the sandbox is on, so an `AWL_MODE` in it is no choice: awl names the file on stderr. This can happen where the project holds the file, as in `/`. Set `AWL_MODE` in the environment there.
  - With `/approve safe` on, builds and the other commands it covers run without asking there too, and a build file can say to delete anything in the project.
- **Plan** (`plan`) stands outside the ladder: files are read-only, guarded ones too, with no question; commands run with the project
  mounted read-only, so the model investigates and proposes. A command, and a subagent, run without asking while
  that sandbox is all they get: no network, nothing of yours to write but `/tmp` and the build caches. With
  `AWL_SANDBOX=off`, with `AWL_SANDBOX_NET=on`, or with an `AWL_SANDBOX_WRITE` folder, which stays writable, each asks.
  `network: true`, `fetch`, MCP calls and agy always ask. With no terminal (`awl -p`) its commands run (read-only)
  without asking. Shift-Tab goes Supervised → Auto-accept edits → Auto → Plan → Supervised.
- **A plan starts nothing until you approve it.** In the terminal UI the model hands in its plan and awl asks: `y` goes on in
  Auto, `m` in Supervised, `n` stays in Plan mode ([Plan mode](using.md#plan-mode)). It is one question, by the rules below: no key
  pressed too early and no pasted text answers it. What you approve is what you saw: when the plan's file changed since it was
  shown, awl shows it again and asks again. A yes gives the model that mode and no more: the network, guarded files, MCP calls and
  agy ask as that mode says. An answer to the model's own [question](using.md#questions) gives it nothing but the answer.
- **A key too early for you to have read the question does not answer it.** Until half a second after a question is
  drawn (first, at a new window size, or whole after `s`), a key is ignored and the question says so; each such key, and any
  that is no answer, starts the half second again, so typing on into a question answers nothing. The agents view does the same with
  `y` and `a`. Esc and Ctrl-C stop the task at once (while you ask the model about the request, and for half a second after, Esc goes back to the question).
- **What the model says about its request (`e`) is a claim, and awl does not check it.** A model misled by a page or a file can be wrong
  there too, so what you allow is what the question shows. The answer stands outside the question's yellow edge under “the model says”, with a mark before each row, and with
  control characters written out and credentials masked. Asking allows nothing: the model gets no tools for it, the call stays as it was, no key meanwhile answers it or changes the
  mode (in the agents view `y` and `d` do answer), and the half second starts again when the answer comes.
- **A question shows all of what it asks about.** Under its title stands the whole command (or the
  file's path). One too long for its row breaks at words and before `&&`, `||`, `;` and `|`, and `↳` at the edge says
  that a row goes on with the one above; a row without it starts a line of the command. What you could not see is written out: control and invisible characters and direction
  overrides as `\u{202e}`, more than 40 spaces in a row as `[3000 spaces]`, more than two blank lines as
  `[199 blank lines]`. Nothing in the command or in the lines a change adds is masked there, not even what looks like a
  credential: what you allow is what you read. The row that stays after the answer, the log and `/expand` are masked, and
  so are lines a file already has. A command taller than the screen says how many rows it has, and `p` is offered only
  for a prefix the question can show in full. Enter answers nothing. A key pressed before the question stands is not its answer. In
  `--full` a view scrolled up comes down to the question, and the question is asked again when the window
  changes size. The agents view shows a background agent's question the same way; when it does not fit, `y`
  opens it instead of allowing it (a `y` within half a second of that is no answer either), and PgUp/PgDn
  move through it. What a
  file change writes is not always shown whole: a change of a file, or a new one, shows up to half a screen of its diff and says how many rows
  are not shown, a background agent's question only the path
  (`awl log 1 --full` in another terminal shows the newest session's calls). Right-to-left letters are shown as they are; a
  terminal that reorders them can show a command's words out of order.
  Under `awl acp` the editor draws the question ([acp.md](acp.md)): awl sends the whole command or the file's real path, spelled out
  and unmasked as above, and the diff as it is. An answer counts for the one question it was given to.
- **Background agents** each run in a sandbox of their own. One gets the settings and the current mode
  (`auto` after `a`) of the awl that starts or continues it, but no allowed prefix and no network yes; no
  prompt or message changes its mode. Its questions wait until you answer. Commands of one agent cannot
  read another's session or answer its questions. What agents do share is the project and `/tmp`: a command
  in one can read and change another's `/tmp/awl-<pid>-*.log`, the full output of its long commands and jobs.
- **The agy tool** runs Google's Antigravity CLI as you, outside the sandbox, with agy's own permissions
  and sandbox ([docs/agy.md](agy.md)). It is gated like a command. What agy itself then asks for is asked of you, in Auto too,
  each time, and refused in Plan mode; with nobody to ask it is refused in every mode but Full access. What agy's settings allow it does without asking. awl finds agy only in fixed places
  (`AWL_AGY`, `~/.local/bin`, `/usr/local/bin`, `/usr/bin`), never on `PATH`, and skips one the model's
  commands could write (the project, `/tmp`, `AWL_SANDBOX_WRITE`), so a command cannot plant a program
  that then runs unsandboxed. Once you set agy's model (`/agy model`, `AWL_AGY_MODEL`, `AWL_AGY_MODELS`), a
  call naming any other is refused in every mode. agy's file changes are not covered by `/undo`, and awl's guarded files are not
  guarded from it.
- **MCP servers** ([settings.md](settings.md#mcp-servers)) run outside the sandbox, as you: with your
  environment (less the `AWL_` variables) and their config's `env`, your files and the host network.
  They are programs you installed, and most need what the sandbox takes away (GitHub, the web, a
  token in the environment): one held in the sandbox would be broken, and one given those would be
  as free as outside it. So awl guards the calls instead, as a command with the network:
  - *Every call asks*, for that call only, in every mode but Full access, Plan included;
    the question shows the tool and all of its arguments, offers no prefix and no "all", and
    `/network on` does not answer it. With no terminal (`awl -p`, or a prompt given as an argument)
    no server starts in any mode but Full access, as no call could be approved; a background agent's calls wait in the
    agents view. **Full access runs them
    unasked**, as it runs the network.
  - *`AWL_NETWORK=off` starts no server* and offers no MCP tool (nor does `AWL_MCP=off`, nor a
    subagent).
  - *What starts is what you wrote where the model cannot*: your own config, and under `awl acp` the servers the
    editor sends (next point). The config is read only if
    commands can neither write it nor put another in its place: a config in the project, `/tmp` or
    `AWL_SANDBOX_WRITE`, or in a folder inside one (a project that is the home holds
    `~/.config/awl`), or behind a link in one, is refused with a note. Its servers run in the folder
    of the file the config resolves to. Where commands could change it, it is locked ("awl's own settings",
    below), and so is `AWL_MCP`'s folder, but not one that is or holds the project, the home, the session
    folder or a folder commands write, or is in a project other than the home: there only the file. **No server starts through a link** in
    a folder of yours on the way to the config or the session folder (a stow or dotfiles setup):
    a command that can write that folder in some session moves the link aside and puts a real
    folder in its place, which no mount stops; give both real files and folders. A link a session's
    commands could replace is written down (in the session folder and `$XDG_RUNTIME_DIR`, else
    `/run/user/UID`, which commands cannot reach; one that cannot be read whole, up to 1 MiB,
    starts no server), and a later session that finds a real folder in its place starts no
    server and says what to check. Root's links (`/home -> /var/home`) are fine. A project's
    `.agents/mcp.json` is not read, `--trust` or not: pinning that file would not pin the code its servers run (a script in the project, its
    `node_modules/.bin`, `.npmrc`, `uv.toml`, `pyproject.toml`, the modules `python3 -m` imports),
    which the model's commands can change between sessions. `.agents/` stays guarded, so a command
    cannot add one. A `command` found on `PATH` skips the folders commands can write (a project's
    `.venv/bin`; a relative entry is the project), and a program there, or one a link there leads
    to, does not start; nor does a script whose `#!` interpreter is there (a `#!/usr/bin/env X`
    looks on the server's `PATH`, below; a `#!/usr/bin/env /path/X` runs that path, held to the
    same rule).
  - *An editor is a second source* ([acp.md](acp.md)): `awl acp` starts the stdio servers the editor names for a
    session, outside the sandbox like yours and by the same rules for their program, environment and calls;
    they run in `/`. awl does not know where the editor has them from. Zed's project settings are guarded,
    so a command cannot add one there, but a repository you open can bring its own: whether they
    count is up to the editor and the trust you give the folder in it. `AWL_MCP=off` and `AWL_NETWORK=off` start none.
  - *The config is a secret*: `~/.config/awl/mcp.json` (`$XDG_CONFIG_HOME/awl/mcp.json`) and
    `AWL_MCP`'s file are hidden from commands and from `read` like `~/.ssh`, even where the home is
    shown (`AWL_SANDBOX_HOME`, a project that is the home), and whether or not servers start (`-p`,
    `AWL_NETWORK=off`, a subagent): their `env` holds tokens. awl's own config folder is hidden
    whole, as an empty read-only folder, from commands and from `read` (backup and swap files
    too), so a config saved there by a rename (`sed -i`, an editor) or made while awl runs stays
    hidden too; where a mount or a shown home would show it and it is not there, awl makes it
    (0700). Nothing in the sandbox reads it (awl and its subagents read `AGENTS.md`, `prompts/`
    and `trusted` outside). Not where that folder is or holds the project, the home, the session
    folder or a folder commands write, nor in a project other than the home: there, and for
    `AWL_MCP` anywhere else, a mount on the file. An `AWL_MCP` that is not a file or nothing yet
    (`/dev/null`, a folder, a file of `/proc`) is refused with a note and starts no server. Keep
    tokens in `~/.config/awl/mcp.json`.
  - *A server loads nothing from where commands write*, as far as awl can tell it where to look:
    - it runs in its config file's folder, not awl's working directory, so `python3 -m NAME` does not
      import a module in the project and `npx` does not run the project's `node_modules/.bin`;
    - its `PATH` is awl's (or its config's) without relative folders and folders commands can write,
      so a `#!/usr/bin/env node` does not find a `node` planted in a project's venv;
    - variables that point code loading at a folder are dropped unless its config's `env` sets
      them: `PYTHONPATH` and every `PYTHON*`, `NODE_PATH`, `NODE_OPTIONS`, `LD_*`, `GCONV_PATH`,
      `LOCPATH`, `PERL5*`, `PERLLIB`, `RUBYLIB`, `RUBYOPT`, `GEM_*`, `BUNDLE_*`, `VIRTUAL_ENV`,
      `CONDA_PREFIX`, `npm_config_*`, `NPM_CONFIG_*`, `UV_*`, `PIP_*`, `BASH_ENV`, `ENV`,
      `BASH_FUNC_*`, `CLASSPATH`, `JAVA_TOOL_OPTIONS`, `_JAVA_OPTIONS`, `JDK_JAVA_OPTIONS`,
      `GOFLAGS`, `GOPATH`, `GOENV`, `DENO_DIR`, `GIT_*`, `LUA_PATH*`, `LUA_CPATH*`, `R_LIBS*`,
      `TCLLIBPATH`, `JULIA_*`;
    - so is any other variable (`HOME` aside) whose value, or one of its `:` parts, is a path
      commands can write (`/path`, `~/path`, `@/path`), or one too long to check: one naming the
      project or `/tmp`. Certificate settings (`SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`,
      `REQUESTS_CA_BUNDLE`) are kept when they name a file commands cannot write; an
      `SSH_AUTH_SOCK` under `/tmp` is not (set it in the config's `env` if a server needs it);
    - its temporary files go to a folder of this run's own, `mcp-tmp-PID-HEX` (`TMPDIR`, `TMP`,
      `TEMP`; removed when awl exits), and its caches to `mcp-cache` (`XDG_CACHE_HOME`,
      `npm_config_cache`, `UV_CACHE_DIR`, `GOMODCACHE`, `PUPPETEER_CACHE_DIR`,
      `CYPRESS_CACHE_FOLDER`, `SE_CACHE_PATH`, `PLAYWRIGHT_BROWSERS_PATH`), both in awl's session
      folder, instead of `/tmp`, `~/.npm` and `~/.cache`, which commands write. Its config's `env`
      can name others.
  - *The session folder holds what servers load, so it is guarded*: commands see it empty (a
    tmpfs over it), and every folder around it that they can write (a project that is the home, a
    state folder under `/tmp`) is a mount point in their sandbox, so they cannot rename it aside
    and put their own in its place (a link on the way cannot be pinned). A session with other rules
    (or an older awl) had no such pins, so **no server starts while a folder around the session
    folder is one commands can write**, and none starts when the session folder or its `mcp-cache`
    is not a folder of yours only you can write (a link, another owner, writable by others). An awl
    from before this check, run with such rules, could have left a cache there. Temporary folders
    of runs that are gone are removed when servers next start (an awl in another pid namespace that
    shares this home looks gone too).
  - *A server that stops answering is stopped*: one that does not answer within `AWL_MCP_TIMEOUT`,
    at start or in a call, is ended (writing lines that are not its answer does not count as
    answering), and its tools are not called again that session; so is one a message to was cut
    off (Ctrl-C or a time limit in the middle of writing it).
  - *A result is tool output*: credentials in it are withheld like any other, and it cannot forge a
    message (below). Its text, and the tools' descriptions, reach the model as the server wrote them:
    trust a server's words as far as its author. What awl prints of a config or a server (names,
    errors) has its control bytes replaced.
  - Not covered:
    - what a server does: its file changes are not undone by `/undo`, and guarded files are not
      guarded from it;
    - the files its `args` name: a script in the project, run by `node` or `python3`, is a file
      commands can change, so keep servers out of the project;
    - code a server finds its own way: a config file of its own in the project, an absolute path in
      a variable that names no writable place now, a cache it finds from `$HOME` that commands write
      (`~/.cache`, `~/.npm`, `~/.cargo/registry` with the sources cargo builds from, `~/go/pkg`), which
      the variables above do not move;
    - a script that starts its interpreter itself: pip's and uv's launchers for a long path are
      `#!/bin/sh` and an `'''exec' /path/to/python` line, whose python is not checked;
    - a link replaced in a session awl did not see (an older awl, `AWL_SANDBOX=off`), or before a
      reboot cleared `/run/user` when the session folder was itself behind it;
    - other secret files (`~/.npmrc`, `~/.netrc`, `~/.git-credentials`, cargo's and Hugging
      Face's tokens) are hidden by a mount on the file, made when the session starts: one saved by
      a rename while it runs is readable by its commands until awl restarts;
    - the same for an MCP config outside awl's own config folder (`AWL_MCP` elsewhere) or in one
      commands can write (awl run in `~/.config/awl`): saved by a rename or made while awl runs,
      it is readable until awl restarts, and so are backup and swap files next to it (`mcp.json~`,
      `.mcp.json.swp`); keep tokens in `~/.config/awl/mcp.json`;
    - another awl session: "can commands write it" is judged against this session's sandbox. A
      server installed under another project you run awl in (`~/src/foo-mcp`) can be rewritten by a
      session there, and then runs here as you.
    A server's stderr goes to a log in awl's session folder, which commands cannot read.
- **awl's own settings.** `mcp.json`, `accounts.json` (its `token_cmd`), `trusted` and `settings` (its `AWL_KEY_CMD`,
  its `AWL_SANDBOX`) say what a later awl, in any project, starts outside the sandbox, which folders it trusts and
  whether there is a sandbox; your system prompt files (below) instruct it. In most projects commands cannot reach
  them. They could when the project is or holds `~/.config` or awl's folder in it, or when links lead from
  there into the project (dotfiles). awl follows each path to them, folder by folder and link by link: in this
  run's config folder, in `~/.config/awl`, and what `AWL_MCP` and `AWL_ACCOUNTS` name.
  - *Commands can change nothing on the way*: nothing is done.
  - *What they could change is real folders and files*: awl's config folder (made if it is not there), or the
    single file a link leads to, is read-only to commands, `write` and `edit` from before the first command,
    and nothing above it can be renamed. The rest of the project is writable. A git command that would change
    them stops, and you can run it yourself. If the project is awl's config folder itself, only these files
    are read-only; a missing one of the first four is made, empty.
  - *Otherwise nothing of the model's runs there*: a link in a folder commands can write, a file that is not
    there yet, a file with a second name (a hard link) where commands can write, the project mounted a second
    time around them. So it is with awl started in your home folder when `~/.config` is a link. When it
    starts (`awl -p`: exit 2) awl names the path and what to type: `cd` to your project's folder (a dotfiles
    set-up can stay as it is), the command that makes a missing file, or the variable to unset.

  `/tmp` and the caches count as folders commands can write. Only when `XDG_CONFIG_HOME` (or `HOME`) itself
  names a place there that cannot be locked (CI, embedders) do commands run all the same: the `trusted`,
  `accounts.json` and `settings` in it are then not used, and awl says so. `awl quota` decides as a session in the same folder
  would: where the project holds the accounts file (your home folder, say), it is not read.

  A relative `XDG_CONFIG_HOME` is ignored, as its specification says. Not covered:
    - a file that only a variable names (`AWL_MCP`, `AWL_ACCOUNTS`, `XDG_CONFIG_HOME`), or another `HOME`, when
      the session did not have the variable: a session in a project that holds the folder, and for one in
      `/tmp` or a cache any session, can fill it for a later run that names it. Set `XDG_CONFIG_HOME` for
      every run or none, and to a folder outside `/tmp` and your projects;
    - sessions with `AWL_SANDBOX=off` or of an older awl, and what they left: look at the files once;
    - the milliseconds after you save a file that is locked alone by a rename, as many editors do, or make a
      folder on the way anew: the lock is on the old one. awl stops the running command and background jobs
      then, and the next command has the new one locked, but one writing in a tight loop gets some writes in;
    - what the settings name: a script in an MCP server's `args`, the program in `token_cmd`, and, where only the
      files are read-only, modules beside `mcp.json`;
    - `prompts/` and skills that are links into the project;
    - a home or config folder mounted a second time somewhere inside the project.
- **Earlier output in a later context.** Tool output cannot forge a message header in the session view, add a
  message to a resumed session, or put a checklist into the note after a context reset (that note does quote the model's
  last words, 400 bytes at most, with the note's own markers and the checklist header defused); a line close to a header
  (a space before it, say) can still be printed, and text planted in an output stays readable there. A
  resumed session is trusted as it is in the file, and so are the skills, prompts, `AGENTS.md` and the
  trust file (`~/.config/awl/trusted`, the folders whose own skills load) in your home folder: commands can
  change them only where you made those places writable (awl started in your home folder,
  `AWL_SANDBOX_WRITE` or `XDG_STATE_HOME` pointing there or at `/tmp`, `-r` with a file in the project, a
  skill that is a link into the project, `AWL_SANDBOX=off`). `~/.config/awl` is the exception: where
  commands could write it, it is read-only to them and to `write` and `edit` (its `trusted`,
  `AGENTS.md` and prompts too), unless that folder is the project or holds it.
- **Text you paste** never becomes a command and never attaches a file. Only a `/`, `!` or `@` that you type, or a name that
  you pick from a list or drop as a file, runs, loads or attaches; the same characters in a paste are text. This holds when you
  cut the paste down to them, let Tab complete them, open it with Tab, change it in the editor, bring it back with ↑ or Esc Esc, queue it while awl
  works, and after a restart or in a resumed session. awl does not work it out from the text: it marks each such character as
  it arrives, and keeps the marks in the history file and in the session file beside the message. Where it has no marks (a session
  of awl 0.7.0 or older, a prompt of `awl -p`), a rewind brings the whole prompt back as pasted text. Not covered: a paste that the
  terminal sends without paste marks, which awl cannot tell from typing ([paste.md](paste.md)); what you paste inside the editor that Ctrl-G opens, when nothing in the
  prompt was pasted before; what follows a `/`, `!` or `@` that
  you typed yourself; and prompts that awl 0.7.0 or older wrote to the history file, which count as typed.
- **Your settings file** (`~/.config/awl/settings`) can hold a key, so commands and `read` cannot see it, also where they
  see the folder it is in, and `awl setup` makes it readable to you alone. It is locked with awl's own settings (above).
  When awl reads it, it is held to what your system prompt (below) is held to: a file in `/tmp`, a cache or the project
  (but with the project the home it is used), or behind a link in a folder of yours, is not used, and a note says why.
  awl judges that by its environment alone, before it takes anything from the file. Its key goes to its `AWL_URL` only
  (the default address where it has none):
  not to another server that your environment names, and not to an advisor's. Not covered: `AWL_SANDBOX=off`.
- **Your system prompt** (`~/.config/awl/SYSTEM.md` and `APPEND_SYSTEM.md`) instructs every later run, so it is
  locked with awl's own settings (above), in this run's config folder and in `~/.config/awl`: read-only to
  commands, `write` and `edit`, and where that cannot be made certain nothing of the model's runs. If the project
  is awl's config folder itself, the two files are guarded as a project's `AGENTS.md` is: read-only to commands,
  moved aside if a command makes one, and `write` and `edit` ask you.
  They are held to more when they are read, too: a file is not used, and a note says why, in `/tmp`, a cache or the
  project (but with the project the home it is), behind a link in a folder of yours, or where such a link was
  replaced. Your `AGENTS.md` and `GEMINI.md` beside them are locked in the same way, but refuse nothing: one behind
  a link that commands could replace stays open to them. Not covered, besides what is listed above:
    - `AWL_SANDBOX=off`;
    - a run with `HOME` unset or empty in a project that is the home: awl does not know the folder to lock;
    - the project awl's config folder itself, and awl killed (SIGKILL) while a command runs: a prompt file that the
      command made is not moved aside, and the next run uses it;
    - `AGENTS.md` that a command wrote or replaced through such a link: only the two prompt files are checked for
      that when they are read;
    - the files `AWL_SYSTEM` and `AWL_PROFILE` name, which are read wherever they are.

## Safe commands without a question

`AWL_APPROVE=safe`, or `/approve safe` in a session (off by default): a command that awl knows to destroy nothing runs
without asking, some with the network too. Only you can turn it on: nothing the model writes and no file of the project does.

- *Runs:* git's reads, `git add`, `commit` and `switch`; `ls`, `cat`, `rg` and other reads; build and test tools, for targets and scripts
  with names like `build`, `test` and `lint`, and installs, as long as they do not ask for the network.
- *Runs with the network too:* `curl` that only reads a public web address, and `fetch` of one; `zig fetch`; `ls`, `cat`, `rg` and the like.
- **Every git command with the network asks**, reads too, wherever it stands in the line: `git fetch`, `pull`, `push`, `clone`, and also `git status` when it asks for the network or
  `/network on` gives it to every command. git reads the settings of the repository it runs in, and those can name programs (`core.fsmonitor`, hooks, filters), which would have the network too.
  Every `gh` command with the network asks too, since `gh` can start git. A git command that needs no network runs unasked without it, and the question says so.
  `git push` asks without the network as well: it changes another repository.
  - *Where this holds:* where awl would ask. That is Supervised and Auto-accept edits, and in Auto a command that asks for the network. In Auto, the default mode, after `/network on` (or with `AWL_SANDBOX_NET=on`), and in Full access, git
    runs without a question, with the network and with whatever programs a repository's settings name; `git push` without the network runs in Auto too.
  - *What this costs:* `git fetch`, `pull`, `push` and `clone` ask each time. The question offers no `p` for them. Where `/network on` is why a command such as `git log`, `git status` or `git commit` asks, it does: that yes
    is for every `git log` in this session, in any repository, with the network while it is on, and with whatever programs the settings there name. A `p` you gave before `/network on` counts then too.
  - With `awl -p` nobody can answer, so they are refused. Fetch before you start it; or give every command the network, with `AWL_SANDBOX_NET=on` in Auto, the default mode, where git then runs without a question, whatever a
    repository's settings name; or use Full access.
- *Another program asks with the network* unless awl is sure which one it is. The file that `PATH` gives for its name must be a compiled program of that name (`python3` may lead to `python3.12`; `busybox`, `toybox` and `coreutils`
  hold many), not in a folder `shims`, and commands must not be able to write or replace it, nor to put another one in a folder that `PATH` names before it. So a script
  asks (`npm --version`, `pip list`, a `curl` that is a script), as does what a version manager chooses by a file of the project, and everything while a folder of the project, such as `.venv/bin`, or one in `/tmp`, `/dev` or `/run/user` (where fnm makes its own) stands first on `PATH`.
  With `AWL_SANDBOX=docker` awl cannot see the image's programs, so each asks.
  Not covered, here and for the settings below: a folder of the project that is also mounted at another place (a bind mount), and a folder that awl empties for commands, such as one in `/run` that holds only sockets.
  Do not put such a folder on `PATH` or `LD_LIBRARY_PATH`.
- *Every program with the network asks where commands can write the settings that programs read, or awl is not sure that they cannot:*
  - the project is your home folder (the one in `HOME`, or the one that `/etc/passwd` has for you) or its `.config`;
  - the home is in `/tmp`, `AWL_SANDBOX_WRITE` opens it or `~/.config`, or `HOME` is not set, so that awl does not know it;
  - `XDG_CONFIG_HOME` or a folder of `LD_LIBRARY_PATH` is one that commands can write, or no full path (a colon at the start or the end of `LD_LIBRARY_PATH` counts as one);
  - curl's settings (`~/.curlrc`, or `curlrc` in `~/.config` or `XDG_CONFIG_HOME`) are a link to a file that commands can write.

  Otherwise commands cannot write those settings: of your home they can write only the project and the caches.
- *Asks:* **what can run the project's own code with the network** (`make`, `npm test`, every `go` and every `cargo` command, and every install: npm, pnpm, yarn, bun, pip, uv, poetry, gem, composer, bundle, mix, mise; also what else these tools read the project for, such as `npm view`, `npm audit` and `uv lock`, and `--version` of yarn, pnpm, cargo and rustc.
  The project's files say what these run and where packages come from: scripts in `package.json`, `yarnPath` in `.yarnrc.yml`, `.pnpmfile.cjs`, `-e .` in a `requirements.txt`, the registry and `git` in `.npmrc`, the version of Go in `go.mod`, which `go` fetches and runs, for `go version` too), also while `/network on` gives it to every command;
  `git reset`, `clean`, `checkout`, `rebase`; `npm publish` and its like; `gh` commands that change something; requests that send data or another method than GET; `rm`, `mv`, `cp`, and output sent to a file with `>`. So does
  **everything awl does not know or cannot read with certainty**: another program or option, `$`, backquotes, `sh -c`, a
  script, a variable set before the command, `&`, an address on this machine or a private network, or one where programs could read
  another host than awl does (`https://a.com?q=1`, with no `/` after the host; `https://a.com/?q=1` runs). In a chain (`&&`, `|`, `;`) every part has to
  pass. The question, or the refusal, says why.
- *Your git login is lent only after a yes*: the question about a push, fetch, pull or clone says what it can do with it, and about `gh pr create` and `gh pr view` too. awl has no login to lend for the other `gh` commands: they fail where gh wants one.
  In Full access git runs without a question, except where it needs the login: a push over https or to `git@…`, and a fetch, pull or clone of a private repository. Before a
  fetch, pull or clone over https that awl has a login for, awl asks the host without it whether anyone may read the repository; if so, no login is needed and it runs.
- *Unchanged:* what the sandbox refuses, guarded files, MCP calls, agents and agy, `AWL_NETWORK=off`, Plan mode. Without
  the sandbox (`AWL_SANDBOX=off`) it does nothing.
- *With no terminal* (`awl -p`): what awl knows runs, also in Supervised and Auto-accept edits; the rest is refused, as without it.
- *You see it:* the command's row says `ran as safe`, the session's record `"by":"safe"`, never a yes of yours, `awl log` counts them apart, the status line `approve safe`.
- **The limit: awl reads the command, not what the command starts.** A git command that you allow with the network runs the hooks and the programs that the repository's and your git config name, and they can send anywhere what the sandbox lets them read, the project first of all, and
  do there what your credentials in its reach allow, as with `/network on`. A plain read can carry data out too, in its address.
  `git switch` replaces a file that `.gitignore` names (a `.env`) without a word when the other side has one of that name in the repository.
  For `curl` and `zig fetch` awl looks the name up first, and asks unless it is certain that every address of the name, IPv4 and IPv6, is a public one:
  - Each of the first three nameservers in `/etc/resolv.conf` has to answer in full and to give an IPv4 address. A silent one costs 2 s, and then the command asks. One that this computer has no route to is left out, as long as another one answers. An IPv6 one makes every name ask where the kernel has no IPv6 at all.
  - No line of `/etc/hosts` may give the name another address. A line of over 4,095 bytes in either file makes every name ask. So does one of these `nameserver` lines that begins with a blank or ends as on Windows (CR LF), whose address awl cannot read, or whose interface (`fe80::1%eth0`) is not there.
  - `ndots` (in `/etc/resolv.conf` or `RES_OPTIONS`) above the number of dots in the name asks: programs try other names first then. With `ndots:5`, usual in Kubernetes, nearly every name asks.
  - A very large answer asks: over 512 bytes, some 28 IPv4 or 16 IPv6 addresses.
  - awl looks at these two files and nameservers only. Where the `hosts` line of `/etc/nsswitch.conf` names another source (`myhostname`, `resolve`, `mdns4`), `curl` can get an address from there that awl does not see, such as a local one for this computer's own name.

  Whoever controls the name can still give `curl` and `zig fetch` another address afterwards, and a server can send `zig fetch` on to such an address with a redirect. `fetch` itself connects only to a public address, or asks.
  If that is too much, leave it off.

## Your home folder

Commands see an empty home folder with these put back, and `read` follows the same list:

| What | Access |
|---|---|
| the project (and, for a linked worktree or submodule, the repository it belongs to) | write (a submodule's repository: read) |
| caches: `~/.cache`, `~/.npm`, `~/.cargo/registry`, `~/go/pkg`; `AWL_SANDBOX_WRITE` folders | write |
| in them, what your own builds and hooks later run: `~/.cache/pre-commit`, `~/.cargo/registry/src`, `~/go/pkg/mod`; `~/.cache/zig`, where commands get a cache of their own (`~/.cache/awl-sandbox/zig`) | read |
| every folder on your `PATH`, with the `lib` beside a `bin`, and all of a version manager whose `shims` folder is on it (pyenv, asdf) | read |
| where toolchain variables point: `RUSTUP_HOME`, `GOROOT`, `JAVA_HOME`, `NVM_DIR`, `VIRTUAL_ENV`, `PYTHONPATH` and the like (`vars` in `src/sandbox.zig`) | read |
| `~/.rustup`, `~/.cargo/git`, `~/.local/lib`, `~/.local/go`, `~/.local/share/mise`, mise's trusted configs (`~/.local/state/mise`), uv's and pipx's tools, gems, `~/.m2/repository`, `~/.nuget/packages` | read |
| `~/.config/mise/config.toml` and `~/.cargo/config.toml`, unless anything in them is named like a secret (TOKEN, KEY, PASS, ...) | read |
| `~/.agents/skills` and the folders its links lead to | read |
| `~/.gitconfig`, rewritten: your name and email, ignore and attributes files, line endings, `safe.directory` and filters (Git LFS). Not credential helpers, `url` rewrites, headers, aliases or commit signing, so the model's commits are not signed. A push you allow gets your login without showing it ([above](#safety)) | read |
| `AWL_SANDBOX_HOME` paths | read |

Nothing else in the home is there: other projects, documents, `~/.netrc`, browser profiles, the settings of
every program. A refused `read`, and a command's "No such file" error for a full path, name the setting
that shows the path. To show one project for one run:

    AWL_SANDBOX_HOME=~/code/other awl

- Known secrets (`~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.config/gh`, `~/.config/gcloud`, `~/.gemini`, `~/.docker`,
  `~/.kube`, keyrings, the Local AI key, `~/.netrc`, `~/.git-credentials`, `~/.npmrc`, cargo's and Hugging Face's
  tokens) stay hidden inside a folder you show, unless `AWL_SANDBOX_HOME` names the secret itself.
- `AWL_SANDBOX_HOME=$HOME` shows everything but those.
- Each path must be absolute. A relative or `~` entry in `AWL_SANDBOX_HOME` or `AWL_SANDBOX_WRITE` is used
  nowhere, and awl says so when it starts. A hint names a path as it was given, never where a link in it leads.
- **When the project is your home folder, or contains it, all of the home is the project**: only the known
  secrets are hidden. The same holds for `AWL_SANDBOX_WRITE=$HOME` and for a home under `/tmp`. Start awl inside a project.
- Private package registries need credentials that are now hidden (`~/.npmrc`, `pip.conf`): name the file to
  allow it. A program on `PATH` that is a link to a folder not listed above is not found; name that folder. So is
  a repository's other half elsewhere in the home: the objects of a `git clone --shared` or `--reference`, a
  `--separate-git-dir`.
- A cache is writable and shared with your own programs, as before: a command can change what is in `~/.cache`, and
  anything there is readable, a browser's cached pages included. If your shell runs a file from
  `~/.cache` (some prompt themes do), a command can change that file. Not the four above, which hold code your
  own builds and hooks run: pre-commit, cargo and Go use what is there (a new hook, crate or module needs your
  own run first), and zig builds in its own cache. Go's build cache (`~/.cache/go-build`) is still shared.
  Only those default places: one that `XDG_CACHE_HOME`, `ZIG_GLOBAL_CACHE_DIR`, `PRE_COMMIT_HOME`, `CARGO_HOME`
  or `GOMODCACHE` moves to a place commands write (inside a cache above, `/tmp`, an `AWL_SANDBOX_WRITE` folder)
  stays writable.
- Folders on `PATH` are shown whole, so a password written in a script there can be read.
- A link inside a writable place is not followed when awl decides what to show: a command could have made it.
- Other folders outside the home keep the rules above: readable, not writable. So does the home of
  your account when `HOME` names another folder.

## Hiding files from the model

`AWL_SANDBOX_HIDE=path:path` names files and folders of the project the model must not see. A relative
path is in the project (the git root, even when awl starts in a subfolder: the welcome lists each path as
resolved); an absolute one must be in it too. A name with `:` in it cannot be listed. awl does not start
(exit 2) when an entry starts with `~` (it is not expanded, as in `AWL_SANDBOX_WRITE` and
`AWL_SANDBOX_HOME`), holds the project or awl's session folder, is outside the project, is reached through
a link that leads outside it, or does not fit (at most 32 paths, 8 KB in all): never with part of the list.

**Every hidden path must be there when awl starts**, and where a link to it leads too: create it first,
even empty (`touch .env.local`, `mkdir keys`). awl exits 2 otherwise. **A hidden folder may hold no
symbolic link and no file with a second name** (a hard link, anywhere): awl exits 2 and names each one,
as a command could read it under the other name. Remove them, or hide less. A folder with more than
10000 entries, or 32 folders deep, is refused the same way.
Outside the project commands already cannot see your home folder (except what `AWL_SANDBOX_HOME` or
`AWL_SANDBOX_WRITE` shows), but they can read `/tmp` and the rest of the system: keep secrets in the
project or your home.

- **Commands** (bash, background jobs, subagents, plan mode, `/diff`, `/undo`'s git) find a hidden file
  replaced by a character device they cannot open (`/dev/null`, mounted read-only), and a hidden folder empty
  and read-only. They cannot write, remove, rename or link it, nor rename a folder above it (each is a mount
  point). A link elsewhere in the project that points at it leads to the same device.
- **git and hidden files.** To git the device is not a file: in the sandbox `git add -A`, `git commit -a`,
  `git stash` and `git reset --hard` fail on a hidden path git tracks or would add (untracked and not in
  `.gitignore`). awl says at the start when git tracks or would add one; list it in `.gitignore`. The model is
  told that git commands on hidden paths fail, to add files by name, and never to remove a hidden path from git.
- **read, write and edit** refuse the path and anything under it, after resolving links, and say it
  `is hidden by AWL_SANDBOX_HIDE`; so do the advisor's attached files and an `@file` you type. A hard link
  to a hidden file, or a folder around one moved by other means, is refused too (it is the same file).
  `/undo` never writes or removes a hidden path, and its snapshots leave them out. AGENTS.md, GEMINI.md,
  skills and prompt files inside a hidden path are not loaded.
- **Links.** Your own symbolic links from before awl started (`.env -> .env.development`, a folder on
  the way) are fine: where each leads is hidden too, to commands and to the tools, and awl names each at
  the start (`.env leads to .env.development`), so a link left by a model in an earlier session is seen.
  A link at a hidden path or on the way to it that is made, changed or removed while awl runs, or a second
  name (hard link) of a hidden file, stops every command: the model and you are told each such path, and
  to remove it (or put your own link back), or to start awl again. So a model cannot plant a link at a
  hidden path, nor remove yours, and read what you put there later. `read`, `write`
  and `edit` refuse where a link leads. A link on the way whose target has `..` in it
  (`.env -> sub/../real.env`), or that leads on through a second link, stops awl at the start (exit 2): a
  command could swap the folder before the `..`, or the second link, and send it elsewhere. Make the link
  point straight at its file.
- **A hidden path gone while awl runs** (you removed it, a branch switch) stops every command, with
  `... is hidden but no longer there`, until it is back or you start awl again: so the model cannot make
  it while it is gone. When it is back, or replaced, a hidden folder is checked again for links and
  second names before the next command, and one found stops commands until you remove it. The folders
  above a hidden path are pinned, so a command cannot move them away and make new ones; so are the
  folders above a link on the way to a hidden path, and above where it leads.
- **Hiding guards a file as it is, and against later reads; not against a reader racing a save.** When
  a hidden file is replaced from outside awl (an editor that saves by renaming, `git checkout`), the
  mask stays on the old file and nothing unprivileged can stop the rename. awl stops the sandbox when it
  sees the name change (inotify on the folder that holds it): the running command and background jobs
  end, the model's tool result says `[sandbox stopped: a hidden path (AWL_SANDBOX_HIDE) changed ...]`, you
  get a note, and the next command starts a new sandbox with the new file hidden. A command already
  running when you save can read the new contents before awl stops it (a tight loop does, in
  milliseconds). Save secrets while the agent is idle, or before you start awl. If awl cannot start the
  process that watches, no command runs.
- **What it does not cover.** What git has committed is in the repository, which commands read:
  `git show HEAD:.env` prints it. Remove it from history, or keep such files out of the repository. Copies
  are not hidden. With `AWL_SANDBOX=off` nothing confines commands. agy and MCP servers run outside the
  sandbox and see what you see, as does your own `!command`. A hidden path the sandbox already hides (in the
  home folder) needs no mount.

## The Docker sandbox

`AWL_SANDBOX=docker` runs the model's commands in a Docker container instead of bubblewrap, for a
machine where bubblewrap cannot start and you cannot change that (stock Ubuntu 24.04 without sudo) but
you may run containers (you are in the `docker` group). Its settings are those of
[Berry](https://github.com/turing-machines/berry)'s Docker sandbox, with defaults sized for builds and test runs.
The container shows the same things of the host as the bubblewrap sandbox, worked out by the same code:
the project, `/tmp`, build caches, toolchains and `AWL_SANDBOX_HOME` paths at their own paths, the home
folder otherwise empty and read-only, secrets, sockets and `AWL_SANDBOX_HIDE` paths hidden, `.git/config`,
hooks and `AGENTS.md` read-only. What differs is the rest of the filesystem: commands run the image's
programs (its `/usr`, `/etc`), not the host's. Toolchains kept in your home folder (mise, rustup, uv,
`~/.local`) are mounted as with bubblewrap and run if the image's C library suits them: pick an image
of your own distribution (the default, `ubuntu:24.04`, for Ubuntu 24.04).

| Setting | Default | What it sets |
|---|---|---|
| `AWL_SANDBOX_IMAGE` | `ubuntu:24.04` | The image. It must already be installed (`docker pull ubuntu:24.04`): awl never pulls one, and runs the exact image it found at start, by its ID (`--pull=never`) |
| `AWL_DOCKER_PLATFORM_OK` | unset | `1`: run an image of another architecture than this machine's (see below) |
| `AWL_SANDBOX_MEMORY` | 4096 | MiB of memory; the same with swap, so no swap (`--memory`, `--memory-swap`) |
| `AWL_SANDBOX_CPUS` | unset | CPUs, `0.5` for half of one (`--cpus`); unset: no limit |
| `AWL_SANDBOX_PIDS` | 1024 | Processes and threads at once (`--pids-limit`) |
| `AWL_SANDBOX_FILE_SIZE` | 1024 | MiB a command may write to one file (`--ulimit fsize`) |
| `AWL_SANDBOX_TMP` | unset | MiB of a `/tmp` of the container's own (`--tmpfs`); unset: the host's `/tmp`, as with bubblewrap, so `read` and `write` see what commands put there and job logs are readable from commands |

An invalid value stops awl (exit 2). Every container also gets: no network (`--network=none`;
`AWL_SANDBOX_NET=on`, `/network on` and a command the user lets use the network get Docker's default
bridge network, not the host's, so nothing listening on the host's localhost is reachable), a read-only
root filesystem, no capabilities, `no-new-privileges`, Docker's default seccomp profile (which refuses
user namespaces) and awl's own filter on top (the keyring, `io_uring`, vsock), its own process and IPC
namespaces with an init process, a 64 MiB `/dev/shm`, your user and group ids (files it makes in the
project are yours, and so are the folders awl empties, such as a tmux socket folder), binds that do not
propagate and do not take along what is mounted under them (Docker 25 and later), no Docker socket, and
no environment variable beyond the allowlist, which reaches the container through a file descriptor,
not the command line (a value with a line break, bytes that are not UTF-8 or over 60 KB is left out).
Only a local Docker engine is used: awl reads `DOCKER_HOST` (unless `DOCKER_CONTEXT` is set) or the
current context when it starts, refuses anything but a `unix://` socket, and every later docker call
goes there whatever a context change says. Those calls get `HOME`, a fixed `PATH`, the pinned
`DOCKER_HOST` and an empty docker config of awl's own: proxies and credentials in
`~/.docker/config.json` reach no container. It refuses an engine that cannot enforce the memory and
process limits (or a CPU quota when one is set), one that runs containers without a seccomp profile, a
rootless or `userns-remap` engine (your user id would not be yours there), an image that is not a Linux
image, and a path to show or hide with a line break in its name. The docker CLI must be at
`/usr/bin/docker`, `/usr/local/bin/docker` or `/bin/docker` (never found through `PATH`). Docker 23 or later.
An image of another architecture than this machine's (`docker image inspect` against `uname -m`) is
refused too: with qemu's handlers installed it would run without a word, its programs 10 to 40 times
slower. The refusal names both architectures and the `docker pull --platform` that gets the right image;
`AWL_DOCKER_PLATFORM_OK=1` runs it anyway. An image that records no architecture (none, or `unknown`) is
not refused, nor is a `386` image on x86_64, which runs it natively; one awl does not know is compared by
name. The sandbox line in the system prompt names the
image's architecture.
Unlike bubblewrap's sandbox, `/proc/key-users` (how many kernel keys each user id holds) is readable:
Docker lets no mount be put there.

One container serves the session, as one bubblewrap sandbox does: each command joins it (`docker exec`),
so a server a background job starts is reachable from the next command. As there, a signal from inside
(`kill -9 -1`) ends the processes in it, not the sandbox (bubblewrap's needs `/usr/bin/setpriv`, of util-linux, for that; without
it such a signal ends the sandbox, and the next command says so). awl itself, read-only at
`/.awl/awl`, is its first process and runs each command, with the same seccomp filter and its own
process group; when awl's side of a command is killed (a timeout, Ctrl-C, awl exiting) that group gets
TERM, then KILL half a second later. What runs there is a copy of awl made when it starts, in
`.awl-docker` in its state folder (removed by the next awl once this one has ended), so rebuilding or
upgrading awl's file while it runs does not stop the sandbox. `read`'s PDF tools (poppler) run in the
container too: the image needs `poppler-utils` for `read` to open a PDF; their input goes in on the
same pipe, kept in the container until they read it (at most 256 MB unread: a tool that leaves more is ended, and
`read` says that it could not read the PDF), so they too end when awl's side goes. awl never makes the input wait for the tool: Docker
passes on the end of awl's side only after all that came before it. When a
hidden path changes, awl kills the container's first process, so the container ends at once, as the
bubblewrap sandbox does (where the daemon's process IDs are not the host's, as with Docker Desktop,
awl kills its `docker run` instead and the daemon ends the container). The container ends when awl does: its first process waits on a pipe
only awl holds, which no command can open. A command the user lets use the network, and a plan-mode command, get a container of
their own, as with bubblewrap, and so does `/undo`'s git.

Berry's settings and awl's:

| Berry | awl |
|---|---|
| `--pull=never`, image by immutable ID or digest | `--pull=never`; `AWL_SANDBOX_IMAGE` by name or digest, resolved to its ID at start and run by that ID |
| `--network=none` | `--network=none`; `bridge` when the network is allowed (Berry has no network option) |
| `--read-only`, `--cap-drop=ALL`, `--security-opt=no-new-privileges` | the same |
| `--init` | none: awl is the first process and reaps what commands leave behind; Docker's init ends when a command kills its child |
| `--memory` = `--memory-swap` (512 MiB) | the same, 4096 MiB (`AWL_SANDBOX_MEMORY`) |
| `--cpus` (1) | `AWL_SANDBOX_CPUS`, no limit by default |
| `--pids-limit` (64) | 1024 (`AWL_SANDBOX_PIDS`) |
| `--ulimit fsize` (64 MiB) | 1024 MiB (`AWL_SANDBOX_FILE_SIZE`) |
| `--tmpfs /tmp` (64 MiB) | the host's `/tmp`, or a tmpfs of `AWL_SANDBOX_TMP` MiB |
| `--shm-size 1m` | 64 MiB (browsers and test runners need more than 1) |
| `--user uid:gid` | the same |
| the workspace at `/workspace`, `bind-propagation=rprivate`, `bind-recursive=disabled`, paths with `,` or a newline refused | the project and the paths awl shows at their own paths, the same bind options (`bind-recursive` from Docker 25), paths with `,` quoted, paths with a line break refused |
| the environment through a private `--env-file` | through a memory file (`--env-file /proc/self/fd/N`); a value with a line break is left out |
| a local `unix://` endpoint, pinned; the caller's environment does not configure the client | the same: the docker CLI gets `HOME`, a fixed `PATH`, the pinned `DOCKER_HOST` and an empty config of awl's own |
| `docker info`: Linux, memory, pids and CPU limits | the same (CPU only when `AWL_SANDBOX_CPUS` is set), and a seccomp profile |
| one container per command, removed after | one per session (commands join it), removed when awl ends |
| a disk quota for the workspace (optional) | none: the project is your folder, not a volume |

## Running awl in a benchmark or CI container

A benchmark harness or a CI job often copies awl into each task's container and runs `awl -p` there. Such a
container rarely has bubblewrap, and where it does, bubblewrap usually cannot start: Docker's default
seccomp profile and an unprivileged container refuse the user namespaces it needs. awl never runs the
model's commands unsandboxed on its own, so with `AWL_SANDBOX` unset, `awl -p` in Auto, Full access or Plan
mode first tries bubblewrap alone (the sandbox's namespaces, `/proc` and `/dev`, running a shell that does
nothing) and, when it is missing or does not start, stops before its first request: exit status 2, and one
line on stderr that says why (`/usr/bin/bwrap is missing`, or what bubblewrap said) and names the ways on.
`--output-format json`'s `error` and `AWL_SUMMARY`'s carry the same line. Before, the run went on with
every command refused and spent its time limit failing. A try that went well is not made again until
the machine restarts or something it depends on changes: the `bwrap` program, the namespaces, limits and
capabilities awl runs with, or the kernel's settings for user namespaces. awl keeps a note of it in its
session folder (`.sandbox-starts`), which commands cannot see or change. What awl cannot see beforehand, such as an AppArmor profile that
was taken out, then shows at the first command: it is refused, and the next `awl -p` tries again before its first
request. The note never lets a command run without the sandbox. The session sandbox itself still starts at the
first command, and what stops it there for this project alone (too many sockets to hide, a problem with
`AWL_SANDBOX_HIDE`) is still said in each refusal. Supervised and Auto-accept edits refuse every command
under `-p` anyway, so they do not stop.

Where the task's folder is the container's home folder (`/root`) or `/`, name the mode too: `awl -p` stops there without one (see
"When the project is your home folder" above), with `AWL_SANDBOX=off` as well. `AWL_MODE=auto` runs as awl does elsewhere, and the model is
sent the same.

The ways on, for the person who runs the benchmark:

- **`AWL_SANDBOX=off`, only in a container or VM that exists for this one run and is thrown away after
  it.** The container is then the only sandbox. Commands run as awl's own user with nothing of awl's
  around them: they read and write whatever that user can, reach the network (`network: true` and
  `AWL_NETWORK=off` are no longer enforced), and can see awl's process, read its environment in `/proc`
  (where `AWL_KEY` is) and signal it. awl blanks the prompt on its own command line, so a `pkill -f` with a word
  of the task does not match awl; a script that starts awl should read the prompt from a file (`awl -p "$(cat FILE)"`),
  or the script's own shell matches. `write` and `edit` have no path rules either: they change any file
  the user can, the guarded files (`.git/config`, `.git/hooks`, `AGENTS.md`, `.agents`) included. What
  still holds: commands get only the environment allowlist, so `AWL_KEY` and your own variables are not in
  theirs ([embedding.md](embedding.md#environment)); `read`, `write` and `edit` refuse the paths
  `AWL_SANDBOX_HIDE` names; credentials in tool output are withheld; and the mode decides what runs. So
  mount nothing into the container that the run should not change, put no credential in it that matters
  outside the run (give awl a key that a proxy swaps, as the arena does), and do not give it the Docker
  socket. Never set it on your own machine to get past this check. Background jobs still running when `awl -p` ends
  normally go on in the container until you stop them or it.
- **`AWL_SANDBOX=docker`**, where the job can reach a Docker engine: the commands run in a container of
  their own with the same rules ([The Docker sandbox](#the-docker-sandbox)).
- **A container where bubblewrap can start**: bubblewrap installed and user namespaces allowed (this
  project's CI runs its sandbox suite in containers started with `--privileged`).
- **`AWL_SANDBOX=on`** starts the run anyway with every command refused, as before: for a run that needs
  only `read`, `write` and `edit`, such as awl inside an outer sandbox that cannot nest bubblewrap
  ([nested-sandbox.md](nested-sandbox.md)).

The TUI, background agents and subagents do not stop: the TUI says at the start that bubblewrap is
missing, and says it once when the sandbox does not start at the first command.

## Where the sandbox is tested

Each row is a CI job or step (`.github/workflows/ci.yml`), with no check allowed to skip. Ubuntu 24.04
on x86_64 (its protection off, on with the profile, and on without it), the sandbox on aarch64, Docker and Arch Linux run on every change;
the rest of aarch64 and the other rows run nightly and by hand (Actions > CI > Run workflow), as they are slow or need a mirror or registry.

| Where | What is checked |
|---|---|
| Ubuntu 24.04, x86_64 (every change) and aarch64 (the sandbox suites on every change, the others nightly and before a release) | every suite, for the host build; on `main` (x86_64) and nightly (both), the end-to-end, embedding and sandbox suites on the release binary |
| Ubuntu 24.04 with its protection on (`kernel.apparmor_restrict_unprivileged_userns=1`) | the sandbox suite with Ubuntu's own bubblewrap profile, but for the checks that put awl inside a second bubblewrap, which that profile forbids |
| Ubuntu 26.04, x86_64 | every suite; and the sandbox suite with its protection on and no set-up |
| Arch Linux, x86_64 | every suite, for the host build |
| root in a container | the sandbox suite: no capability survives into a command |
| Stock Ubuntu 24.04 | `awl setup` says that the sandbox cannot start; `awl -p` stops before its first request; with `AWL_SANDBOX=on` commands are refused with the reason and the page that says what to do; see below |
| A container without privileges, a host without bubblewrap | `awl -p` stops before its first request (exit 2) with the reason; with `AWL_SANDBOX=on` commands are refused with the reason and read/write keep their rules |
| `AWL_SANDBOX=off` | commands run; the environment allowlist still applies |
| `AWL_SANDBOX=docker` (Ubuntu 24.04, Docker's `ubuntu:24.04`) | `tests/docker.sh`: the mounts, limits, settings, network, the container ending with awl, refusals |
| WSL | not supported: commands are refused before the sandbox starts, and the reason names WSL |

Ubuntu 24.04 blocks bubblewrap through AppArmor until its own profile for it is loaded, once, with sudo;
Ubuntu 26.04 comes with that profile loaded. [ubuntu.md](ubuntu.md) has the commands and the choices
without sudo. Until then awl refuses the model's commands rather than run them unsandboxed (and `awl -p`
stops before it starts, as above), and the message names that page.

WSL is not supported, WSL1 or WSL2. A command there could start Windows programs through `/run/WSL`,
outside the sandbox, so awl refuses the model's commands and `awl -p` stops before it starts. The read tool
does not hide the Windows drives (`/mnt/c`). awl is maintained on native Linux only.
