# awl on Ubuntu

awl runs the model's commands in a sandbox made with bubblewrap. Ubuntu lets only programs that have an
AppArmor profile for it make such a sandbox.

| | Set-up | Tested |
|---|---|---|
| Ubuntu 26.04 (experimental) | `sudo apt install bubblewrap`; the profile comes loaded | the sandbox suite, nightly in CI |
| Ubuntu 24.04 | the steps below, once | on every change, on x86_64: the sandbox suite after these steps, and that awl runs no command before them |

`awl setup` says whether the sandbox starts on your machine, and prints these steps where they are what is missing.
awl itself never needs sudo. Leave `kernel.apparmor_restrict_unprivileged_userns` at 1: turning it off
takes the protection from every program on the machine, and awl does not need that.

## Ubuntu 24.04

**If you use Flatpak apps, read this first.** Flatpak uses bubblewrap too, so the profile below applies to its
apps. Ubuntu once turned it on for everyone in 24.04 and [took it
back](https://bugs.launchpad.net/ubuntu/noble/+source/apparmor/+bug/2072811), because some of them, KeePassXC
for one, could no longer save files, and Steam failed. If one of yours stops working, undo it as shown below.

First look for a profile that something else added for bubblewrap. Two of them for one program conflict:

    sudo grep -Rln '/usr/bin/bwrap' /etc/apparmor.d/

If it prints a file, bubblewrap has a profile already: try awl before you change anything.

If it prints nothing, load the profile Ubuntu ships for bubblewrap but leaves off. It is one file of the package
`apparmor-profiles`. Take it out of the package and do not install that: it would also turn on 19 profiles for other
programs, file sharing (`smbd`) and `ping` among them.

    sudo apt update && sudo apt install bubblewrap
    cd "$(mktemp -d)" && apt download apparmor-profiles && dpkg-deb -x apparmor-profiles_*.deb .
    sudo install -m 644 usr/share/apparmor/extra-profiles/bwrap-userns-restrict /etc/apparmor.d/
    sudo apparmor_parser -r /etc/apparmor.d/bwrap-userns-restrict

It is loaded again at each start of the machine. It lets bubblewrap make a sandbox and takes the
capabilities from what runs inside.

To undo it:

    sudo apparmor_parser -R /etc/apparmor.d/bwrap-userns-restrict
    sudo rm /etc/apparmor.d/bwrap-userns-restrict

A command in awl's sandbox cannot make a sandbox of its own (a browser's, for example), here as elsewhere.

### Before an upgrade to 26.04

Ubuntu 26.04 has the same profile, in a file of the same name. A profile of another name for `/usr/bin/bwrap`,
such as many guides have you write, conflicts with it, and people have been [left without a login
screen](https://www.lowlevelmanager.com/2026/11/blank-gdm-after-ubuntu-2604-lts-upgrade.html). The `grep`
above finds most of them, and `sudo aa-status` lists every loaded one. Unload such a one with `sudo
apparmor_parser -R FILE`, then delete the file.

Undo the profile from this page too, with the two commands above: 26.04 brings its own, newer one. The upgrade has
not been tested, with or without it.

## Without sudo

- **An administrator can do the steps above once.** After that nobody needs sudo to use awl.
- **Docker, if you can already use it**: `AWL_SANDBOX=docker` runs the commands in a container
  ([The Docker sandbox](safety.md#the-docker-sandbox)). Do not join the `docker` group for awl's sake: it
  [gives root-level privileges](https://docs.docker.com/engine/install/linux-postinstall/) to everything you
  run. The default image, `ubuntu:24.04`, is bare: it has no git and no Python. Name one that has what your
  project needs in `AWL_SANDBOX_IMAGE`.
- Otherwise awl still reads, writes and edits files with the model, and refuses its commands. `awl -p` does not start.

## Desktop

`sudo apt install wl-clipboard` lets Ctrl-V attach a screenshot under Wayland.
