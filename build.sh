#!/usr/bin/env sh
# Builds toolgun into build/toolgun, or runs its tests with `./build.sh test`.
set -eu
cd "$(dirname "$0")"
mkdir -p build

case "${1:-build}" in
build) odin build src/cli -out:build/toolgun -vet -strict-style ;;
test) odin test tests -out:build/tests -vet -strict-style ;;
*)
	echo "usage: $0 [build|test]" >&2
	exit 2
	;;
esac
