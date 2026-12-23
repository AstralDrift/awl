# awl on Ubuntu

awl runs the model's commands in a sandbox made with bubblewrap. Ubuntu lets only programs that have an
AppArmor profile for it make such a sandbox.

| | Set-up | Tested |
|---|---|---|
| Ubuntu 26.04 | `sudo apt install bubblewrap`; the profile comes loaded | the sandbox suite, once by hand (2026-12-22); not in CI |
| Ubuntu 24.04 | the steps below, once | the sandbox suite, on every change |

awl itself never needs sudo. Leave `kernel.apparmor_restrict_unprivileged_userns` at 1: turning it off
takes the protection from every program on the machine, and awl does not need that.

## Ubuntu 24.04

First look for a profile that something else added for bubblewrap. Two of them for one program conflict:

    sudo grep -Rln '/usr/bin/bwrap' /etc/apparmor.d/

If that prints nothing, load the profile Ubuntu ships for bubblewrap but leaves off:

    sudo apt install bubblewrap apparmor-profiles
    sudo install -m 644 /usr/share/apparmor/extra-profiles/bwrap-userns-restrict /etc/apparmor.d/
    sudo apparmor_parser -r /etc/apparmor.d/bwrap-userns-restrict

It is loaded again at each start of the machine. It lets bubblewrap make a sandbox and takes the
capabilities from what runs inside. Other programs use bubblewrap too, and it applies to them: some Flatpak
apps [had trouble with it](https://bugs.launchpad.net/ubuntu/noble/+source/apparmor/+bug/2072811). To undo it:

    sudo apparmor_parser -R /etc/apparmor.d/bwrap-userns-restrict
    sudo rm /etc/apparmor.d/bwrap-userns-restrict

A command in awl's sandbox cannot make a sandbox of its own (a browser's, for example), here as elsewhere.

### Before an upgrade to 26.04

Ubuntu 26.04 has the same profile, in a file of the same name. A profile of another name for `/usr/bin/bwrap`,
such as many guides have you write, conflicts with it, and people have been
[left without a login screen](https://www.lowlevelmanager.com/2026/11/blank-gdm-after-ubuntu-2604-lts-upgrade.html).
Remove such a one before you upgrade; the `grep` above finds it. The upgrade itself, with the profile
from this page in place, has not been tested.

## Without sudo

- **An administrator can do the steps above once.** After that nobody needs sudo to use awl.
- **Docker, if you can already use it**: `AWL_SANDBOX=docker` runs the commands in a container
  ([The Docker sandbox](safety.md#the-docker-sandbox)). Do not join the `docker` group for awl's sake: it
  [gives root-level privileges](https://docs.docker.com/engine/install/linux-postinstall/) to everything you
  run. The default image, `ubuntu:24.04`, is bare: it has no git and no Python. Name one that has what your
  project needs in `AWL_SANDBOX_IMAGE`.
- Otherwise awl still reads, writes and edits files with the model, and refuses its commands.

## Desktop

`sudo apt install wl-clipboard` lets Ctrl-V attach a screenshot under Wayland.
