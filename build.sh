#!/bin/sh
# Build the programs in cmd/. Builds the vendored ThorVG static library first if needed.
# Needs fcft + pixman installed (pacman -S fcft).
#   ./build.sh [app...]          release build (default: all of them)
#   ./build.sh debug [app...]    debug build
#   ./build.sh run [app [args]]  release build of one app (default: ogbar), then run it
set -e
cd "$(dirname "$0")"

[ -f deps/odin_delin/delin.odin ] || git submodule update --init deps/odin_delin

if [ ! -f build/thorvg/src/libthorvg-1.a ]; then
	git submodule update --init deps/thorvg deps/odin-wayland
	# CPU engine + C API only: svg + png loaders (icons; text is fcft's job),
	# no threads/OpenMP.
	# partial=false: with partial rendering, draw(clear=false) still clears the
	# bounding box of every new shape, which breaks drawing in several passes.
	meson setup build/thorvg deps/thorvg --buildtype=release \
		-Ddefault_library=static -Dstatic=true \
		-Dengines=cpu -Dloaders=svg,png -Dsavers= -Dbindings=capi \
		-Dthreads=false -Dextra= -Dtests=false -Db_pie=true -Dpartial=false
	ninja -C build/thorvg
fi

APPS="ogbar minibar oglaunch oglock"
mode=release
case "${1:-}" in debug|run) mode=$1; shift ;; esac
flags=-o:speed
[ "$mode" = debug ] && flags=-debug

# Odin's scratch memory comes in blocks of 4 MB, and what was used of one stays
# resident; there are three. Smaller ones are freed when more was needed.
# Not for oglock: a freed block is not wiped, the one that is kept is.
build() {
	small=-define:DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE=262144
	[ "$1" = oglock ] && small=
	odin build "cmd/$1" -out:"$1" $flags $small
}

# run: just the one app, the rest of the arguments are its own
if [ "$mode" = run ]; then
	app=${1:-ogbar}
	[ $# -gt 0 ] && shift
	build "$app"
	exec "./$app" "$@"
fi

[ $# -gt 0 ] && APPS=$*
for app in $APPS; do
	build "$app"
done
