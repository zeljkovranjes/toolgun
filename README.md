toolgun
=======

<img src="assets/toolgun.svg" alt="toolgun" width="96" align="right">

[<img alt="github" src="https://img.shields.io/badge/github-zeljkovranjes/toolgun-8da0cb?style=for-the-badge&labelColor=555555&logo=github" height="20">](https://github.com/zeljkovranjes/toolgun)
[<img alt="docs" src="https://img.shields.io/badge/docs-wiki-66c2a5?style=for-the-badge&labelColor=555555" height="20">](https://github.com/zeljkovranjes/toolgun/wiki)

toolgun is a toolkit for s&box developers, written in [Odin]: a command line
tool and a desktop app. It works on projects and the s&box install from
outside the editor, as s&box phases out editor libraries.

[Odin]: https://odin-lang.org

```console
$ ./build.sh
$ build/toolgun project check ~/MyGame
$ build/toolgun-gui
```

`build.sh` needs the Odin compiler on the `PATH` and writes `build/toolgun`
and `build/toolgun-gui`; `./build.sh cli` builds only the command line tool.
With the .NET 10 SDK (on the `PATH` or in `~/.dotnet`) it also builds the
editor hook, `build/toolgun-hook.dll`.

<br>

## Features

- **Project checks.** `toolgun project check` reads a `.sbproj` the way the
  engine does and reports settings it refuses or changes on load: a bad ident
  or type, a reference that is not a package ident, a missing startup scene.
- **New projects.** `toolgun project new` makes a project from the install's
  templates exactly as the launcher and `sbox-cli --new` do.
- **Projects at a glance.** `toolgun project info` and `toolgun project list`
  show a project, or every project under a folder.
- **Opens projects in s&box.** `toolgun project open` starts the editor on a
  project: the native build, or the Windows build through Steam and Proton.
- **Finds s&box anywhere.** `FACEPUNCH_ENGINE` (and on Windows the user's
  saved value in the registry), every Steam library (on Windows wherever the
  registry says Steam is), and the folder of a running s&box, Proton included.
  When all of those miss, it searches the drives and home folder. When several
  installs turn up it lists them and asks which to use, then remembers the
  answer. `toolgun engine --use DIR` picks one by hand.
- **Doctor.** `toolgun doctor` reports the OS and its version, CPU, RAM and
  GPUs, the installed s&box version and when it was built and updated, and how
  it compares to the latest release and master of `Facepunch/sbox-public`,
  as text or `--json`.
- **Updates.** `toolgun update` brings s&box up to date: a Steam install is
  updated by Steam, which toolgun waits for (s&box and its editor closed),
  nudges when it has not started, and follows step by step through its
  manifest and log; a checkout of `sbox-public` is pulled and set up again.
  With several installs it asks which to update.
- **Sets s&box up.** With none found, `toolgun setup` installs it in one go:
  through Steam (Proton on Linux, Steam from Flathub when it is missing), from
  source with `--source`, or on macOS under toolgun's own Wine. `toolgun
  doctor --fix` puts right what keeps an install from running, such as a
  `DOTNET_ROOT` that stops the editor under Proton.
- **Off slow NTFS mounts.** Wine is 10–30 times slower per file operation on
  an NTFS drive mounted with ntfs-3g (FUSE) than with the kernel's ntfs3:
  `toolgun doctor` names the mount and its `/etc/fstab` line when the install
  or a project is on one. `doctor --fix` switches the line to ntfs3 (with a
  backup, the volume checked clean first, through pkexec's password dialog)
  and mounts it again once nothing holds it; without root, `toolgun project
  move` copies a project to a fast disk, checks every file, and leaves a link
  at the old path.
- **A faster, lighter editor.** `toolgun hook on` loads toolgun's hook into
  s&box's editor, which changes it in memory only and steps aside when an
  update moved what it changes. Compiled code, assets and shaders come from a
  cache while unchanged: through Proton, bullshido opens in 79 s instead of 99,
  a fresh clone in 48 s instead of 106, with 4.3 GB instead of 6.0.
- **The editor on a Mac.** s&box's Windows build under Wine, Rosetta 2 and
  MoltenVK, with the hook fixing what Metal lacks: 60 fps on an M1.
- **Fast.** One arena per run and folders listed with `getdents` on Linux:
  listing 46 projects in a tree of 50,000 files takes 0.4 s.
- **A desktop app.** `toolgun-gui` shows the same things in a window: the
  installs, the Doctor report, a folder's projects with their checks, a form
  for new projects, and any project opened from disk, with a button that opens
  it in s&box. Each screen shows the `toolgun` command that does the same.

The [wiki] covers each one with examples.

[wiki]: https://github.com/zeljkovranjes/toolgun/wiki

<br>

## Example

```console
$ toolgun project new "My Cool Game" --template game.playercontroller
/home/me/my_cool_game/my_cool_game.sbproj
toolgun: created My Cool Game from the game.playercontroller template

$ toolgun project check addons/chomnrs-playground
/mnt/projects/sbox/addons/chomnrs-playground/chomnrs_playground.sbproj
  error  ParentPackage "facepunch.sandbox#local" is not a package ident such as facepunch.sandbox, so the addon is not compiled against its parent
1 error, 0 warnings
```

`project check` exits with 1 when a project has an error, so it can gate a
commit or a CI job.

<br>

## Comparison to sbox-cli

`sbox-cli`, which ships with s&box, drives an editor or game that is running.
toolgun needs neither: it reads and writes project files directly, by the
rules in the engine's `ProjectConfig` and `Package.TryParseIdentParts`.

<br>

#### License

<sup>
toolgun has no license file yet.
</sup>
