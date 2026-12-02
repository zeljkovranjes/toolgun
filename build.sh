#!/usr/bin/env sh
# Builds toolgun and toolgun-gui into build/, or runs the tests with `./build.sh test`.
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

case "${1:-build}" in
build)
	odin build src/cli -out:build/toolgun -vet -strict-style
	stb
	odin build src/gui -out:build/toolgun-gui -vet -strict-style
	;;
cli) odin build src/cli -out:build/toolgun -vet -strict-style ;;
gui)
	stb
	odin build src/gui -out:build/toolgun-gui -vet -strict-style
	;;
test) odin test tests -out:build/tests -vet -strict-style ;;
*)
	echo "usage: $0 [build|cli|gui|test]" >&2
	exit 2
	;;
esac
