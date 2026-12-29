#!/bin/sh
# Build ogbar and oglaunch. Builds the vendored ThorVG static library first if needed.
# Needs fcft + pixman installed (pacman -S fcft).
#   ./build.sh          release build
#   ./build.sh debug    debug build
#   ./build.sh run      release build, then run
set -e
cd "$(dirname "$0")"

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

case "${1:-build}" in
	debug) odin build . -out:ogbar -debug; odin build cmd/oglaunch -out:oglaunch -debug ;;
	run)   odin build . -out:ogbar -o:speed && exec ./ogbar ;;
	*)     odin build . -out:ogbar -o:speed; odin build cmd/oglaunch -out:oglaunch -o:speed ;;
esac
