#!/usr/bin/env sh
# Builds toolgun, toolgun-gui and the hook into build/, or runs the tests with `./build.sh test`.
set -eu
cd "$(dirname "$0")"
mkdir -p build

# The GUI reads fonts with Odin's stb_truetype, which Odin's Linux and macOS
# releases ship as source: build it once if it is missing.
stb() {
	root=$(odin root)
	if [ ! -e "$root/vendor/stb/lib/stb_truetype.a" ] && [ ! -e "$root/vendor/stb/lib/darwin/stb_truetype.a" ]; then
		(cd "$root/vendor/stb/src" && sh build_stb.sh)
	fi
}

# The hook is a .NET assembly: it needs the .NET 10 SDK, on the PATH or in ~/.dotnet.
hook() {
	dotnet=$(command -v dotnet || true)
	if [ -z "$dotnet" ] && [ -x "$HOME/.dotnet/dotnet" ]; then
		dotnet="$HOME/.dotnet/dotnet"
	fi
	if [ -z "$dotnet" ]; then
		echo "build.sh: no .NET SDK found, so no toolgun-hook.dll; install the .NET 10 SDK to build it" >&2
		return 0
	fi
	"$dotnet" build hook -c Release -o build/hook --nologo -v quiet --disable-build-servers
	cp build/hook/toolgun-hook.dll build/toolgun-hook.dll
}

# The GUI builds with -o:speed so the software-rasterized preview holds 60 fps,
# and the full build's CLI too, so dense meshes (rigs, LODs and collision) take
# a third of the time; `./build.sh cli` stays quick to compile.
case "${1:-build}" in
build)
	odin build src/cli -out:build/toolgun -vet -strict-style -o:speed
	stb
	odin build src/gui -out:build/toolgun-gui -vet -strict-style -o:speed
	hook
	;;
cli) odin build src/cli -out:build/toolgun -vet -strict-style ;;
gui)
	stb
	odin build src/gui -out:build/toolgun-gui -vet -strict-style -o:speed
	hook
	;;
hook) hook ;;
test) odin test tests -out:build/tests -vet -strict-style ;;
*)
	echo "usage: $0 [build|cli|gui|hook|test]" >&2
	exit 2
	;;
esac
