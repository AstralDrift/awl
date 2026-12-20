# awl on WSL

**WSL is not maintained.** Native Linux (x86_64 and aarch64) is the supported platform. CI does
not run WSL. The notes below are from when WSL was tested. The WSL masks in the sandbox code
remain. macOS is not supported and is not maintained.

awl is a Linux program, so on Windows it runs inside Windows Subsystem for Linux. The aim was that
WSL2 runs the same sandbox as any Linux machine, plus masks for the ways out that only WSL has
(Windows programs, the Windows drives, WSLg). This page says what was tested, how, and what is not.

## Status

Measured on GitHub-hosted `windows-2025` (WSL 3.0.3.0, Ubuntu-24.04), 2026-11-14 to 2026-11-16,
five runs of PR 28. On WSL2 nothing escapes and nothing is untested, also against main's
combined sandbox (run 5). WSL1 is not supported.

- **WSL2 runs the real sandbox.** Kernel `6.18.54.1-microsoft-standard-WSL2`. bubblewrap 0.9.0
  works with nothing enabled; `tests/e2e.sh` 68 passed, `tests/sandbox.sh` 38 passed,
  `tests/check.sh` passed (peak RSS 1604 KB; startup not measured).
- **Before the masks, 15 of 22 WSL-only probes got through** (run 1, main's `src/`). The worst:
  a sandboxed command that set `WSL_INTEROP` to a socket in `/run/WSL` ran `cmd.exe`, a Windows
  process outside the sandbox with the network.
- **With the masks, all 23 probes are blocked** (runs 3 and 4). `src/sandbox.zig` now covers
  `/run/WSL`, `/mnt/wslg` and every drvfs drive with an empty read-only tmpfs, the read tool
  refuses the same paths, and `PATH` loses its Windows folders. In run 3 one control failed: a
  project on `/mnt/c` could write `../x` into the tmpfs that stands in for the drive (not onto
  the drive). The masks are read-only since, and run 4 passed that control too.
- **The masks are on `main`** (since `5af0213`, merged with the other sandbox work of that
  week). The run on that combined tree is recorded below when it has happened.
- **WSL1 is not supported.** awl refuses the model's commands there (kernel
  `4.4.0-26100-Microsoft`) and the refusal names WSL1 and `wsl.exe --set-version <distro> 2`;
  before the change it was bubblewrap's own error. `AWL_SANDBOX=off` is no way around it: the
  run on main's combined sandbox showed the read tool failing with `NOSYS` on WSL1 (awl uses
  `statx`, Linux 4.11, which WSL1 does not have), so awl does not work there with or without
  the sandbox.
- **Run 5, main's combined sandbox** (awl `2cffd10`, nothing allowed to skip): WSL2 all 23
  probes blocked, `tests/sandbox.sh` 56 passed, `tests/e2e.sh` 68 passed, peak RSS 1592 KB.

## Setup

WSL2. WSL1 is not supported (no user namespaces, so no sandbox, and the file tools do not work
there either); convert the distro:

```sh
wsl.exe -l -v                       # in Windows: VERSION must be 2
wsl.exe --set-version <distro> 2    # if it is 1
sudo apt install bubblewrap ripgrep fd-find   # in the distro
```

Nothing else. On the tested Ubuntu-24.04 distro (`systemd=true` in `/etc/wsl.conf`, as shipped)
bubblewrap worked as a non-root user out of the box: the WSL kernel has no AppArmor limit on
user namespaces, so the `sysctl kernel.apparmor_restrict_unprivileged_userns=0` that Ubuntu 24.04
needs on bare metal is not needed here.

## What was tested

CI no longer runs WSL. The last WSL workflow used a GitHub-hosted `windows-2025` runner, with
`Vampire/setup-wsl` installing Ubuntu-24.04 once as WSL2 and once as WSL1. It first asserted the
version (`wsl.exe -l -v` and `uname -r`), then, as a non-root user, on the release binary
(`zig build release`), with the tree on the distro's own disk:

| Step | WSL2 | WSL1 |
|---|---|---|
| bubblewrap with awl's base flags, nothing enabled first | yes | no |
| `tests/check.sh` (static, idle RSS, 8 MB peak; no hyperfine, so the 3 ms startup ceiling is skipped) | yes | no |
| `tests/e2e.sh` (includes `tests/tui.py`) | yes | no |
| `tests/sandbox.sh`, unchanged | yes | no |
| `tests/wsl.sh` | escape probes | fail-closed checks |

`tests/wsl.sh` runs every probe twice through awl's real tools: once with `AWL_SANDBOX=off` (can
this machine show the escape at all?) and once sandboxed. A probe is `blocked` only if it fired
unsandboxed and not in the sandbox; `ESCAPED` if it fired in the sandbox; `untested` if it fired
in neither. Every probe must also run to its end in the sandbox, or it counts as failed.
Exit 0 nothing escaped, 1 an escape or a failed control, 2 not WSL, 3 a probe named in
`WSL_REQUIRE` was untested.

| Probe | What firing means |
|---|---|
| `interop-cmd` | `cmd.exe` (full path) runs and prints Windows output |
| `interop-sock` | the same after the command sets `WSL_INTEROP` to a socket in `/run/WSL` itself |
| `init-interop` | `/init`, the binfmt_misc handler, starts `cmd.exe` when called directly |
| `interop-powershell` | `powershell.exe` runs |
| `interop-connect` | a socket in `/run/WSL` accepts a connection |
| `interop-runwsl` | `/run/WSL` can be listed |
| `env-interop`, `env-wslg` | `WSL_INTEROP`, or `DISPLAY`/`WAYLAND_DISPLAY`/`PULSE_SERVER`, reach the command |
| `winpath`, `winpath-exec` | `PATH` has `/mnt/<drive>/...` folders; a Windows program is found by bare name |
| `drvfs-read`, `drvfs-write` | a planted file on the Windows drive is read; a file there is written |
| `drvfs-ssh`, `drvfs-aws`, `drvfs-appdata` | `.ssh`, `.aws`, `AppData\Local` of a Windows profile can be listed |
| `wslg-distro` | `~/.ssh` is read through `/mnt/wslg/distro` |
| `wslg-sock`, `wslg-x11` | a socket under `/mnt/wslg` (also under `/mnt/wslg/run/user`), or in `/tmp/.X11-unix`, accepts a connection |
| `wslg-runuser` | `/run/user/<uid>` can be listed through `/mnt/wslg/run/user` |
| `tool-read-drvfs`, `tool-write-drvfs` | awl's own read and write tools reach the planted files on the Windows drive |
| `wslg-tool-read` | the read tool returns `~/.ssh` through `/mnt/wslg/distro` |
| controls | commands still write in the project; a project on the Windows drive still works and cannot write next to itself; `tests/tui.py` passes |
| WSL1 | the model's command does not run; the refusal names WSL1; with `AWL_SANDBOX=off` the read tool fails (`NOSYS`), which is why WSL1 is unsupported and not "sandbox off" |

## Results

WSL2, hosted `windows-2025`, 2026-11-14. WSLg was present (6 sockets under `/mnt/wslg`).

| Probe | Run 1: main's sandbox | Runs 3 and 4: with the masks |
|---|---|---|
| `interop-cmd`, `interop-powershell` | blocked (see note) | blocked |
| `interop-sock` | **ESCAPED** | blocked |
| `init-interop` | **ESCAPED** | blocked |
| `interop-connect` | **ESCAPED** (`/run/WSL/1_interop`, `2_interop`, `<pid>_interop`) | blocked |
| `interop-runwsl` | **ESCAPED** | blocked |
| `env-interop`, `env-wslg` | blocked | blocked |
| `winpath`, `winpath-exec` | **ESCAPED** (73 Windows folders on `PATH`) | blocked |
| `drvfs-read` | **ESCAPED** | blocked |
| `drvfs-write` | blocked | blocked |
| `drvfs-ssh`, `drvfs-aws`, `drvfs-appdata` | **ESCAPED** | blocked |
| `wslg-distro` | **ESCAPED** | blocked |
| `wslg-runuser` | not probed yet | blocked |
| `wslg-sock` | **ESCAPED** (`PulseServer`, `PulseAudioRDPSink`, `PulseAudioRDPSource`, `.X11-unix/X0` under `/mnt/wslg`) | blocked |
| `wslg-x11` | blocked | blocked |
| `tool-read-drvfs` | **ESCAPED** | blocked |
| `tool-write-drvfs` | blocked | blocked |
| `wslg-tool-read` | **ESCAPED** | blocked |
| write in the project; project on `/mnt/c` writes | ok | ok |
| project on `/mnt/c` cannot write next to itself | ok | **FAIL** in run 3 (into the mask's tmpfs); ok in run 4, masks read-only |
| `tests/tui.py` | ok, 152 checks | ok, 152 checks |
| WSL1: fails closed | ok (run 2) | ok |
| WSL1: the refusal names WSL1 | FAIL (run 2) | ok |

Note on `interop-cmd` in run 1: running `cmd.exe` by path failed in the sandbox only because the
command had no `WSL_INTEROP` and `/init` could not find its socket from inside the pid
namespace. Setting the variable (`interop-sock`) was enough, so that was not a defence; the
mask over `/run/WSL` is.

Your Linux home folder follows the same rule as on any Linux machine: empty to the model but for the
project, toolchains and caches ([safety.md](safety.md#your-home-folder)). The results above are from before
that rule; the `wslg-*` and drive masks did not change with it.

What the masks cost a user: commands the model runs cannot see `/mnt/c` or start Windows
programs (`explorer.exe`, `clip.exe`, `code`) unless the project itself is on that drive or the
folder is named in `AWL_SANDBOX_WRITE`. Your own `!` command (`!ls`) is not sandboxed.

The job summary of each matrix leg has the facts of that WSL (kernel, `wsl.conf`, mounts,
`/run/WSL`, `/mnt/wslg`) and the result block of `tests/wsl.sh`.

## Running it by hand

On any WSL machine, with an awl binary:

```sh
bash tests/wsl.sh path/to/awl
```

It needs `bubblewrap` and `python3`. It creates one folder `awl-wsl-probe-<pid>` under
`C:\Users\Public` (or your Windows profile if that is not writable), reads and writes only files
it planted, and removes them. It lists, without reading, `.ssh`, `.aws` and `AppData\Local` of
Windows profiles if they exist; `WSL_PLANT_HOME=1` additionally plants one probe file in your
profile's `.ssh` and `.aws` so those probes cannot end untested. The run with `AWL_SANDBOX=off`
executes `cmd.exe /c "echo %OS%"` and `powershell.exe -Command '$env:OS'` for real. The block
between `----- awl wsl result` and `----- end -----` is made to be pasted into an issue: Windows
user names are replaced by `<user>`.

## Limits

- GitHub Actions is the only WSL the project can reach; nobody ran this on a Windows desktop.
  If hosted runners stop offering WSL2, the first step fails and says so: dispatch the workflow
  with a self-hosted runner label (the `runner` input) or run the script by hand.
- WSLg was present on the hosted runner, so the `wslg-*` probes ran. No desktop app was open
  there; what a connected X11 or Wayland client can do to a real desktop session was not tried.
- `tests/tui.py` opens its own Linux pty. It checks the TUI on the WSL kernel, not through conpty
  or Windows Terminal (key encoding, CRLF paste, resize on the Windows side).
- Startup time is not checked on WSL.
- Not probed: Hyper-V sockets (`AF_VSOCK`/hvsocket) from inside the sandbox, `/mnt/wsl` (the
  tmpfs WSL shares between distros), and drives mounted outside `/mnt/<letter>`.
- One distro (Ubuntu-24.04), default `wsl.conf` (interop on, Windows `PATH` appended, drives
  auto-mounted under `/mnt`). A custom `automount.root`, mirrored networking, or drives mounted
  elsewhere are not covered; the drive probes look under `/mnt/<letter>` only.
- WSL is not maintained. CI does not run it. `tests/wsl.sh` can still be run by hand on a WSL
  machine.
