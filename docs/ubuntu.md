# awl on Ubuntu

awl runs the model's commands in a sandbox made with bubblewrap. Ubuntu lets only programs that have an
AppArmor profile for it make such a sandbox.

| | Set-up | Tested |
|---|---|---|
| Ubuntu 26.04 (experimental) | `sudo apt install bubblewrap`; the profile comes loaded | the sandbox suite, nightly in CI |
| Ubuntu 24.04 | the steps below, once | on every change, on x86_64: the sandbox suite after these steps, that bubblewrap stays blocked for other programs, and that awl runs no command before them |

`awl setup` says whether the sandbox starts on your machine, and prints these steps where they are what is missing.
awl itself never needs sudo. Leave `kernel.apparmor_restrict_unprivileged_userns` at 1: turning it off
takes the protection from every program on the machine, and awl does not need that.

## Ubuntu 24.04

The profile below is for one file, `/usr/local/bin/awl`, and changes no other program. So awl has to be that file. With
awl in `~/.local/bin`, where the [README](../README.md#install) puts it:

    sudo apt update && sudo apt install bubblewrap
    sudo install -m 755 ~/.local/bin/awl /usr/local/bin/awl && rm ~/.local/bin/awl
    printf '%s\n' 'abi <abi/4.0>,' 'profile awl /usr/local/bin/awl flags=(unconfined) { userns, }' |
      sudo tee /etc/apparmor.d/awl
    sudo apparmor_parser -r /etc/apparmor.d/awl

It is loaded again at each start of the machine, and stays as it is when you update awl. To update it:
`sudo /usr/local/bin/awl update` ([without sudo each time](using.md#updates-where-root-owns-awl)).

The profile takes nothing from awl and adds one permission: awl, and what awl starts, may make user namespaces. Ubuntu
ships the same kind for Chrome, Flatpak and others. In awl's sandbox a command still cannot make a namespace or a sandbox
of its own (a browser's, for example), here as elsewhere. Keep the file root's: a profile for a path in your home
folder would give the permission to any program that puts itself there. What it cannot prevent: a program that runs as you
can get the permission through awl started with `AWL_SANDBOX=off`, or by asking for the profile by name (`aa-exec -p awl`), as it
can with Flatpak's.

To undo it:

    sudo apparmor_parser -R /etc/apparmor.d/awl
    sudo rm /etc/apparmor.d/awl

### If you followed this page before

It had you load Ubuntu's own profile for bubblewrap. That one applies to every program that uses `/usr/bin/bwrap`, Flatpak
apps too, and some of them can then no longer save files: Ubuntu turned it on for everyone in 24.04 and [took it
back](https://bugs.launchpad.net/ubuntu/noble/+source/apparmor/+bug/2072811). awl no longer needs it. After the steps
above, remove it:

    sudo apparmor_parser -R /etc/apparmor.d/bwrap-userns-restrict
    sudo rm /etc/apparmor.d/bwrap-userns-restrict

### Before an upgrade to 26.04

Ubuntu 26.04 loads its own profile for bubblewrap, in a file named `bwrap-userns-restrict`. Another profile for
`/usr/bin/bwrap`, such as many guides have you write, conflicts with it, and people have been [left without a login
screen](https://www.lowlevelmanager.com/2026/11/blank-gdm-after-ubuntu-2604-lts-upgrade.html). `sudo grep -Rln
'/usr/bin/bwrap' /etc/apparmor.d/` finds most of them, and `sudo aa-status` lists every loaded one. Unload such a one
with `sudo apparmor_parser -R FILE`, then delete the file.

awl's profile is not for bubblewrap, and 26.04 does not need it: undo it too, with the two commands further up. The
upgrade has not been tested, with or without it.

## Without sudo

- **An administrator can do the steps above once.** After that nobody needs sudo to use awl, only to update it.
- **Docker, if you can already use it**: `AWL_SANDBOX=docker` runs the commands in a container
  ([The Docker sandbox](safety.md#the-docker-sandbox)). Do not join the `docker` group for awl's sake: it
  [gives root-level privileges](https://docs.docker.com/engine/install/linux-postinstall/) to everything you
  run. The default image, `ubuntu:24.04`, is bare: it has no git and no Python. Name one that has what your
  project needs in `AWL_SANDBOX_IMAGE`.
- Otherwise awl still reads, writes and edits files with the model, and refuses its commands. `awl -p` does not start.

## Desktop

`sudo apt install wl-clipboard` lets Ctrl-V attach a screenshot under Wayland.
