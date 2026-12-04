#!/bin/sh
# Build ogbar. Builds the vendored Blend2D static library first if needed.
#   ./build.sh          release build
#   ./build.sh debug    debug build
#   ./build.sh run      release build, then run
set -e
cd "$(dirname "$0")"

if [ ! -f build/blend2d/libblend2d.a ]; then
	git submodule update --init deps/blend2d deps/odin-wayland
	cmake -S deps/blend2d -B build/blend2d -G Ninja \
		-DCMAKE_BUILD_TYPE=Release \
		-DBLEND2D_STATIC=ON \
		-DBLEND2D_NO_JIT=ON \
		-DBLEND2D_NO_STDCXX=ON \
		-DBLEND2D_NO_INSTALL=ON \
		-DCMAKE_POSITION_INDEPENDENT_CODE=ON
	cmake --build build/blend2d
fi

case "${1:-build}" in
	debug) odin build . -out:ogbar -debug ;;
	run)   odin build . -out:ogbar -o:speed && exec ./ogbar ;;
	*)     odin build . -out:ogbar -o:speed ;;
esac
