#!/usr/bin/env sh
# Builds toolgun, toolgun-gui and the hook into build/, or runs the tests with `./build.sh test`.
set -eu
cd "$(dirname "$0")"
mkdir -p build

# The GUI reads fonts with Odin's stb_truetype, which it links from Odin's
# vendor/stb/lib. Odin's Linux releases ship it as source only, and the
# macOS libraries are universal objects Apple's current linker refuses ("slice
# is not page aligned"). So stb is built here with cc, from Odin's own source,
# into build/odin: an Odin root that links to the installed one except for
# vendor/stb. The GUI builds with ODIN_ROOT there; the Odin install is left as
# it is. It is made again when Odin moves or changes.
gui_root() {
	root=$(cd "$(odin root)" && pwd -P)
	shadow=$PWD/build/odin
	lib=$shadow/vendor/stb/lib
	[ "$(uname -s)" = Darwin ] && lib=$lib/darwin
	stamp="$root $(odin version)"
	if [ "$(cat "$shadow/.from" 2>/dev/null)" != "$stamp" ] || [ ! -e "$lib/stb_truetype.a" ] || [ ! -e "$lib/stb_rect_pack.a" ]; then
		rm -rf "$shadow"
		mkdir -p "$shadow/vendor/stb" "$lib"
		for entry in "$root"/*; do
			[ "${entry##*/}" = vendor ] || ln -s "$entry" "$shadow/"
		done
		for entry in "$root"/vendor/*; do
			[ "${entry##*/}" = stb ] || ln -s "$entry" "$shadow/vendor/"
		done
		for entry in "$root"/vendor/stb/*; do
			[ "${entry##*/}" = lib ] || cp -R "$entry" "$shadow/vendor/stb/"
		done
		for name in stb_truetype stb_rect_pack; do
			${CC:-cc} -c -O2 -fPIC "$shadow/vendor/stb/src/$name.c" -o "$shadow/$name.o"
			${AR:-ar} rcs "$lib/$name.a" "$shadow/$name.o"
			rm "$shadow/$name.o"
		done
		echo "$stamp" >"$shadow/.from"
	fi
	export ODIN_ROOT="$shadow"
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
	gui_root
	odin build src/gui -out:build/toolgun-gui -vet -strict-style -o:speed
	hook
	;;
cli) odin build src/cli -out:build/toolgun -vet -strict-style ;;
gui)
	gui_root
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
