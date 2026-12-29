#!/usr/bin/env bash
# Builds the arm64 typeless-atspi-helper and installs it next to
# libInputHelper.so (the only helper that spawns it). Usage: ./build.sh [test]
#   test  - also build test/a11y_client_test (client-module smoke test)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_ROOT="$(cd "$HERE/.." && pwd)/out"
ARCH_DIR="build/linux/arm64"
OUT_DIR="$OUT_ROOT/linux-shared/$ARCH_DIR"
OBJ_DIR="$HERE/.obj"

CC="${CC:-gcc}"
CXX="${CXX:-g++}"
COMMON_FLAGS=(-O2 -g -fPIE -Wall -Wextra -Wno-unused-parameter -fstack-protector-strong
              -D_FORTIFY_SOURCE=2 -fno-omit-frame-pointer)
PKGS=(atspi-2 gio-2.0 gobject-2.0 glib-2.0 dbus-1)
PKG_CFLAGS=($(pkg-config --cflags "${PKGS[@]}"))
PKG_LIBS=($(pkg-config --libs "${PKGS[@]}"))

mkdir -p "$OUT_DIR" "$OBJ_DIR"

HELPER_CXX=(a11y_helper_main.cpp a11y_handlers.cpp atspi_accessible.cpp a11y_ipc.cpp)
HELPER_C=(native_child_guard.c)
OBJS=()
for src in "${HELPER_CXX[@]}"; do
    obj="$OBJ_DIR/${src%.cpp}.o"
    "$CXX" -std=c++17 "${COMMON_FLAGS[@]}" "${PKG_CFLAGS[@]}" -c "$HERE/$src" -o "$obj"
    OBJS+=("$obj")
done
for src in "${HELPER_C[@]}"; do
    obj="$OBJ_DIR/${src%.c}.o"
    "$CC" -std=gnu11 "${COMMON_FLAGS[@]}" -c "$HERE/$src" -o "$obj"
    OBJS+=("$obj")
done

"$CXX" -pie -Wl,-z,max-page-size=65536 -Wl,-z,relro,-z,now -Wl,--as-needed -o "$OUT_DIR/typeless-atspi-helper" \
    "${OBJS[@]}" "${PKG_LIBS[@]}" -ldl -lpthread
echo "built $OUT_DIR/typeless-atspi-helper"

"$CC" -O2 -g -fPIC -shared -fvisibility=hidden -Wall -Wextra -fstack-protector-strong \
    -D_FORTIFY_SOURCE=2 \
    -Wl,-soname,libtypeless-runtime.so -Wl,-z,max-page-size=65536 -Wl,-z,relro,-z,now \
    -Wl,--as-needed -o "$OUT_DIR/libtypeless-runtime.so" "$HERE/libtypeless-runtime.c" -pthread
echo "built $OUT_DIR/libtypeless-runtime.so"

dest="$OUT_ROOT/input-helper/$ARCH_DIR"
mkdir -p "$dest"
install -m 0755 "$OUT_DIR/typeless-atspi-helper" "$dest/typeless-atspi-helper"
echo "copied -> $dest/typeless-atspi-helper"

if [[ "${1:-}" == "test" ]]; then
    TEST_DIR="$HERE/test/build"
    mkdir -p "$TEST_DIR"
    # The client module is what libInputHelper.so compiles in.
    CLIENT_SRCS=(a11y_client.cpp native_child.cpp a11y_ipc.cpp)
    "$CC" -std=gnu11 "${COMMON_FLAGS[@]}" -c "$HERE/native_child_guard.c" \
        -o "$TEST_DIR/native_child_guard.o"
    "$CXX" -std=c++17 "${COMMON_FLAGS[@]}" -fvisibility=hidden -I"$HERE" \
        "$HERE/test/a11y_client_test.cpp" "${CLIENT_SRCS[@]/#/$HERE/}" \
        "$TEST_DIR/native_child_guard.o" \
        -o "$TEST_DIR/a11y_client_test" -ldl -lpthread
    echo "built $TEST_DIR/a11y_client_test"
    "$CC" -O2 -Wall -Wextra "$HERE/test/runtime_test.c" \
        -L"$OUT_DIR" -Wl,-rpath,"$OUT_DIR" -ltypeless-runtime -lpthread \
        -o "$TEST_DIR/runtime_test"
    echo "built $TEST_DIR/runtime_test"
fi
