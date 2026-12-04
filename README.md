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

- **A faster, lighter editor.** `toolgun hook on` makes s&box's editor open
  faster and use less memory, without touching s&box's files: through Proton,
  bullshido opens in 79 s instead of 99 and a fresh clone in 48 s instead of
  106, with 4.3 GB instead of 6.0.
- **Sets s&box up.** `toolgun setup` installs s&box in one go on Linux, macOS
  and Windows, and `toolgun doctor --fix` repairs an install that won't run.
- **The editor on a Mac.** s&box's Windows build under Wine, at 60 fps on an M1.
- **Project checks.** `toolgun project check` reports the settings the engine
  refuses or changes when it loads a `.sbproj`.
- **Projects.** `toolgun project new` makes a project from the install's
  templates; `info`, `list` and `open` show projects and open them in s&box.
- **Finds s&box anywhere**: Steam libraries, `FACEPUNCH_ENGINE`, a running
  s&box, or a search of your drives.
- **Doctor and updates.** `toolgun doctor` reports your machine and install and
  what is out of date; `toolgun update` brings s&box up to date.
- **A desktop app.** `toolgun-gui` does all of the above in a window.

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

`sbox-cli`, which ships with s&box, needs a running editor or game. toolgun
doesn't: it works on project files and the install directly.

<br>

#### License

<sup>
toolgun has no license file yet.
</sup>
