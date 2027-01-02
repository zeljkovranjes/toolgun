#!/usr/bin/env sh
# Builds toolgun, toolgun-gui and the hook into build/, or runs the tests with `./build.sh test`.
set -eu
cd "$(dirname "$0")"
mkdir -p build

# Odin's own linker on Windows, radlink, crashes linking toolgun (0xc0000005),
# so there Visual Studio's link.exe links it.
flags="-vet -strict-style"
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) flags="$flags -linker:msvc" ;; esac

# On Windows, compile assets/toolgun.rc into build/toolgun.res so toolgun.exe
# and toolgun-gui.exe carry the toolgun icon in Explorer and the taskbar.
win_res_flag=""
win_resource() {
	case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) ;; *) return ;; esac
	rc=""
	if command -v rc.exe >/dev/null 2>&1; then
		rc=$(command -v rc.exe)
	else
		for kit in "/c/Program Files (x86)/Windows Kits/10/bin"/*/x64/rc.exe "/c/Program Files/Windows Kits/10/bin"/*/x64/rc.exe; do
			if [ -x "$kit" ]; then
				rc="$kit"
			fi
		done
	fi
	if [ -n "$rc" ]; then
		MSYS_NO_PATHCONV=1 "$rc" /nologo /i assets /fo build/toolgun.res assets/toolgun.rc
		win_res_flag="-resource:build/toolgun.res"
	elif command -v llvm-rc >/dev/null 2>&1; then
		MSYS_NO_PATHCONV=1 llvm-rc /i assets /fo build/toolgun.res assets/toolgun.rc
		win_res_flag="-resource:build/toolgun.res"
	elif command -v windres >/dev/null 2>&1; then
		windres -I assets assets/toolgun.rc -O res -o build/toolgun.res
		win_res_flag="-resource:build/toolgun.res"
	fi
}
# Odin builds for the running macOS unless told otherwise: a set
# MACOSX_DEPLOYMENT_TARGET is passed on, as clang and cmake take it.
if [ "$(uname -s)" = Darwin ] && [ -n "${MACOSX_DEPLOYMENT_TARGET:-}" ]; then
	flags="$flags -minimum-os-version:$MACOSX_DEPLOYMENT_TARGET"
fi

# The GUI reads fonts with Odin's stb_truetype, which it links from Odin's
# vendor/stb/lib. Odin's Linux releases ship it as source only, and the
# macOS libraries are universal objects Apple's current linker refuses ("slice
# is not page aligned"). So stb is built here with cc, from Odin's own source,
# into build/odin: an Odin root that links to the installed one except for
# vendor/stb. The GUI builds with ODIN_ROOT there; the Odin install is left as
# it is. It is made again when Odin moves or changes. Odin's Windows releases
# ship stb's .lib files, so there the install is used as it is. miniaudio,
# which reads a weapon's sound files, is built the same way, without the
# sound devices SDL has.
gui_root() {
	case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) return ;; esac
	root=$(cd "$(odin root)" && pwd -P)
	shadow=$PWD/build/odin
	lib=$shadow/vendor/stb/lib
	[ "$(uname -s)" = Darwin ] && lib=$lib/darwin
	audio=$shadow/vendor/miniaudio/lib
	[ "$(uname -s)" = Darwin ] && audio=$audio/darwin
	stamp="$root $(odin version)"
	if [ "$(cat "$shadow/.from" 2>/dev/null)" != "$stamp" ] || [ ! -e "$lib/stb_truetype.a" ] || [ ! -e "$lib/stb_rect_pack.a" ] || [ ! -e "$audio/miniaudio.a" ]; then
		rm -rf "$shadow"
		mkdir -p "$shadow/vendor/stb" "$lib" "$shadow/vendor/miniaudio" "$audio"
		for entry in "$root"/*; do
			[ "${entry##*/}" = vendor ] || ln -s "$entry" "$shadow/"
		done
		for entry in "$root"/vendor/*; do
			case "${entry##*/}" in stb | miniaudio) ;; *) ln -s "$entry" "$shadow/vendor/" ;; esac
		done
		for entry in "$root"/vendor/miniaudio/*; do
			[ "${entry##*/}" = lib ] || cp -R "$entry" "$shadow/vendor/miniaudio/"
		done
		for entry in "$root"/vendor/stb/*; do
			[ "${entry##*/}" = lib ] || cp -R "$entry" "$shadow/vendor/stb/"
		done
		for name in stb_truetype stb_rect_pack; do
			${CC:-cc} -c -O2 -fPIC "$shadow/vendor/stb/src/$name.c" -o "$shadow/$name.o"
			${AR:-ar} rcs "$lib/$name.a" "$shadow/$name.o"
			rm "$shadow/$name.o"
		done
		${CC:-cc} -c -O2 -fPIC -DMA_NO_DEVICE_IO "$shadow/vendor/miniaudio/src/miniaudio.c" -o "$shadow/miniaudio.o"
		${AR:-ar} rcs "$audio/miniaudio.a" "$shadow/miniaudio.o"
		rm "$shadow/miniaudio.o"
		echo "$stamp" >"$shadow/.from"
	fi
	export ODIN_ROOT="$shadow"
}

# The hook and the Unreal importer's reader are .NET programs: they need the
# .NET 10 SDK, on the PATH or in ~/.dotnet.
find_dotnet() {
	dotnet=$(command -v dotnet || true)
	if [ -z "$dotnet" ] && [ -x "$HOME/.dotnet/dotnet" ]; then
		dotnet="$HOME/.dotnet/dotnet"
	fi
	if [ -z "$dotnet" ]; then
		echo "build.sh: no .NET SDK found, so no $1; install the .NET 10 SDK to build it" >&2
		return 1
	fi
}

mocap() {
	find_dotnet mocap/toolgun-mocap || return 0
	"$dotnet" publish mocap -c Release -o build/mocap --nologo -v quiet --disable-build-servers
	# The arm64 LibTorch package links to the build machine's Homebrew.
	# Resolve its bundled OpenMP runtime even on Macs without Homebrew.
	if [ "$(uname -s)" = Darwin ]; then
		lib=build/mocap/libtorch_cpu.dylib
		omp=$(otool -L "$lib" | awk '$1 ~ /^\/.*\/libomp\.dylib$/ { print $1; exit }')
		if [ -n "$omp" ]; then
			test -f build/mocap/libomp.dylib
			install_name_tool -change "$omp" @loader_path/libomp.dylib "$lib"
			codesign --force --sign - "$lib"
		fi
	fi
}

hook() {
	find_dotnet toolgun-hook.dll || return 0
	"$dotnet" build hook -c Release -o build/hook --nologo -v quiet --disable-build-servers
	cp build/hook/toolgun-hook.dll build/toolgun-hook.dll
}

# The Unreal importer reads packages and containers with CUE4Parse (FModel's
# parser), fetched at the commit in unreal/CUE4PARSE with unreal/patches
# applied, into build/cue4parse. cmake and a C++ compiler, when present, also
# build its native part (ACL, the animation codec of cooked UE5 games).
unreal() {
	find_dotnet build/unreal/toolgun-unreal.dll || return 0
	src=build/cue4parse
	stamp="$(cat unreal/CUE4PARSE) acl-recursive $(cat unreal/patches/*.patch 2>/dev/null | cksum)"
	if [ "$(cat "$src/.toolgun" 2>/dev/null)" != "$stamp" ]; then
		rm -rf "$src"
		git clone -q https://github.com/FabianFG/CUE4Parse.git "$src"
		git -C "$src" checkout -q "$(cat unreal/CUE4PARSE)"
		git -C "$src" submodule -q update --init --recursive --depth 1 CUE4Parse-Natives/ACL/external/acl
		for patch in unreal/patches/*.patch; do
			[ -e "$patch" ] && git -C "$src" apply "$PWD/$patch"
		done
		echo "$stamp" >"$src/.toolgun"
	fi
	# ACL's headers put `template` before names without template arguments,
	# which recent clang rejects as an error.
	if [ "$(uname -s)" = Darwin ]; then
		export CXXFLAGS="${CXXFLAGS:-} -Wno-error=missing-template-arg-list-after-template-kw"
	fi
	"$dotnet" build unreal -c Release -o build/unreal --nologo -v quiet --disable-build-servers -p:NuGetAudit=false
}

updater() {
	odin build src/updater -out:build/toolgun-update $flags $win_res_flag -o:speed
}

# The GUI builds with -o:speed so the software-rasterized preview holds 60 fps,
# and the full build's CLI too, so dense meshes (rigs, LODs and collision) take
# a third of the time; `./build.sh cli` stays quick to compile.
case "${1:-build}" in
build)
	win_resource
	odin build src/cli -out:build/toolgun $flags $win_res_flag -o:speed
	gui_root
	odin build src/gui -out:build/toolgun-gui $flags $win_res_flag -o:speed
	updater
	hook
	unreal
	mocap
	;;
cli)
	win_resource
	odin build src/cli -out:build/toolgun $flags $win_res_flag
	;;
gui)
	win_resource
	gui_root
	odin build src/gui -out:build/toolgun-gui $flags $win_res_flag -o:speed
	updater
	hook
	unreal
	mocap
	;;
hook) hook ;;
mocap) mocap ;;
unreal) unreal ;;
test-updater) odin test src/updater -out:build/updater-tests $flags ;;
test)
	odin test src/updater -out:build/updater-tests $flags
	odin test tests -out:build/tests $flags
	gui_root
	odin test src/gui -out:build/gui-tests $flags -define:ODIN_TEST_THREADS=1
	;;
*)
	echo "usage: $0 [build|cli|gui|hook|unreal|mocap|test|test-updater]" >&2
	exit 2
	;;
esac
