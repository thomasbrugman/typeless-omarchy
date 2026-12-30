#!/usr/bin/env bash
# Build an arm64 Typeless from the official x64 .deb:
#   1. compile the arm64 helper libraries (interoperable reimplementations) in helpers/
#   2. download the upstream x64 .deb and swap in an arm64 Electron runtime of
#      the same version (fuses mirrored), arm64 better-sqlite3 (WiseLibs
#      prebuild if one exists for the Electron ABI, otherwise built from npm
#      source with node-gyp), koffi's bundled linux_arm64 build and upstream's
#      @libsql/linux-arm64-gnu addon
#   3. apply patches/ to app.asar (updater off, forced XWayland)
# Result: stage/Typeless, installed by ./install.sh.
#
# Usage: ./build.sh [typeless-version]      (default: the newest version on the update feed)
#        SKIP_HELPERS=1 ./build.sh           reuse helpers/out from a previous run
set -euo pipefail
shopt -s nullglob
cd "$(dirname "$0")"
ROOT=$PWD

FEED=https://typeless-static.com/desktop-release
# With no argument the version comes from the update feed, so a plain
# ./build.sh always tracks the latest release. Pin with ./build.sh 2.2.1 or
# TYPELESS_VERSION=2.2.1.
VERSION=${1:-${TYPELESS_VERSION:-}}
if [ -z "$VERSION" ]; then
  VERSION=$(curl -fsSL "$FEED/latest-linux.yml" | sed -n 's/^version: //p' | head -1)
  [ -n "$VERSION" ] || { echo "could not read the latest version from $FEED/latest-linux.yml" >&2; exit 1; }
fi
DEB=Typeless-$VERSION-x64.deb
STAGE=$ROOT/stage/Typeless
WORK=$ROOT/work

log() { printf '\n==> %s\n' "$*"; }

[ "$(uname -m)" = aarch64 ] || echo "warning: this port targets aarch64; building on $(uname -m)" >&2
for tool in curl bsdtar npx python3 sha256sum sha512sum; do
  command -v "$tool" >/dev/null || { echo "missing required tool: $tool (see README)" >&2; exit 1; }
done
if [ -z "${SKIP_HELPERS:-}" ]; then
  for tool in gcc g++ make pkg-config wayland-scanner; do
    command -v "$tool" >/dev/null || { echo "missing required tool: $tool (see README)" >&2; exit 1; }
  done
fi

# 1. Helpers ---------------------------------------------------------------
if [ -z "${SKIP_HELPERS:-}" ]; then
  log "Building arm64 helper libraries"
  rm -rf helpers/out
  helpers/input-helper/build.sh        # also builds helpers/linux-shared (AT-SPI helper)
  helpers/keyboard-helper/build.sh
  helpers/context-helper/build.sh
  helpers/util-helper/build.sh
  helpers/libopusenc/build.sh
  helpers/libopuschunk/build.sh
fi

# 2. Upstream package --------------------------------------------------------
mkdir -p dl
if [ ! -f "dl/$DEB" ]; then
  log "Downloading $DEB"
  curl -fL --retry 3 -o "dl/$DEB.part" "$FEED/$DEB" && mv "dl/$DEB.part" "dl/$DEB"
fi
# The update feed publishes the sha512 of the current release only.
feed_version=$(curl -fsSL "$FEED/latest-linux.yml" | sed -n 's/^version: //p' || true)
if [ "$feed_version" = "$VERSION" ]; then
  want=$(curl -fsSL "$FEED/latest-linux.yml" | awk '/^path:/{p=1} p&&/^sha512:/{print $2; exit}')
  have=$(sha512sum "dl/$DEB" | cut -d' ' -f1 | python3 -c 'import sys,base64;print(base64.b64encode(bytes.fromhex(sys.stdin.read().strip())).decode())')
  [ "$want" = "$have" ] || { echo "sha512 mismatch for dl/$DEB" >&2; exit 1; }
  echo "sha512 verified against the update feed"
else
  echo "note: latest upstream is ${feed_version:-unknown}; cannot verify $VERSION against the feed" >&2
fi

log "Unpacking $DEB"
rm -rf "$WORK" && mkdir -p "$WORK/x64"
(cd "$WORK/x64" && bsdtar -xf "$ROOT/dl/$DEB" && bsdtar -xf data.tar.* && bsdtar -xf control.tar.*)
X64=$WORK/x64/opt/Typeless

ELECTRON=$(grep -aoE 'Chrome/[0-9.]+ Electron/[0-9.]+' "$X64/typeless" | head -1 | sed 's/.*Electron\///')
[ -n "$ELECTRON" ] || { echo "could not detect the Electron version" >&2; exit 1; }
echo "upstream Electron: $ELECTRON"

EZIP=electron-v$ELECTRON-linux-arm64.zip
if [ ! -f "dl/$EZIP" ]; then
  log "Downloading $EZIP"
  curl -fL --retry 3 -o "dl/$EZIP" "https://github.com/electron/electron/releases/download/v$ELECTRON/$EZIP"
fi
ELECTRON_SUM=$(curl -fsSL "https://github.com/electron/electron/releases/download/v$ELECTRON/SHASUMS256.txt" \
  | awk -v f="$EZIP" '$2 == f || $2 == "*" f { print; exit }')
[ -n "$ELECTRON_SUM" ] || { echo "no checksum for $EZIP in Electron's SHASUMS256.txt" >&2; exit 1; }
(cd dl && printf '%s\n' "$ELECTRON_SUM" | sed 's/ \*/  /' | sha256sum -c -)

# 3. Assemble ----------------------------------------------------------------
log "Assembling stage/Typeless"
rm -rf "$ROOT/stage" && mkdir -p "$STAGE"
bsdtar -xf "dl/$EZIP" -C "$STAGE"
mv "$STAGE/electron" "$STAGE/typeless"
rm -rf "$STAGE/resources/default_app.asar" "$STAGE/clang_x64_v8_arm64"
cp -a "$X64/LICENSE.electron.txt" "$X64/LICENSES.chromium.html" "$STAGE/"
# Chromium falls back to the user-namespace sandbox only if chrome-sandbox is
# absent; a per-user install can't make it setuid root.
rm -f "$STAGE/chrome-sandbox"

mkdir -p "$STAGE/resources"
for f in "$X64"/resources/*; do
  case "$(basename "$f")" in app.asar|app.asar.unpacked|lib) ;; *) cp -a "$f" "$STAGE/resources/" ;; esac
done

log "Rebuilding app.asar with arm64 native modules"
npx -y @electron/asar extract "$X64/resources/app.asar" "$WORK/asar"
ABI=$(ELECTRON_RUN_AS_NODE=1 "$STAGE/typeless" -p process.versions.modules)
SQLITE=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$WORK/asar/node_modules/better-sqlite3/package.json")
unknown_native=$(find "$WORK/asar" -type f -name '*.node' \
  ! -path '*/node_modules/better-sqlite3/*' ! -path '*/node_modules/koffi/*' \
  ! -path '*/node_modules/@libsql/*')
[ -z "$unknown_native" ] || {
  echo "upstream app.asar has unrecognised native module(s): $unknown_native" >&2
  exit 1
}
SQLITE_TGZ=better-sqlite3-v$SQLITE-electron-v$ABI-linux-arm64.tar.gz
SQLITE_URL="https://github.com/WiseLibs/better-sqlite3/releases/download/v$SQLITE/$SQLITE_TGZ"
SQLITE_NODE="$WORK/better-sqlite3.node"
rm -f "$SQLITE_NODE"
if [ -f "dl/$SQLITE_TGZ" ] || curl -fsIL -o /dev/null "$SQLITE_URL"; then
  if [ ! -f "dl/$SQLITE_TGZ" ]; then
    log "Downloading $SQLITE_TGZ"
    curl -fL --retry 3 -o "dl/$SQLITE_TGZ.part" "$SQLITE_URL" \
      && mv "dl/$SQLITE_TGZ.part" "dl/$SQLITE_TGZ"
  fi
  rm -rf "$WORK/better-sqlite3-prebuilt" && mkdir -p "$WORK/better-sqlite3-prebuilt"
  bsdtar -xzf "dl/$SQLITE_TGZ" -C "$WORK/better-sqlite3-prebuilt"
  mapfile -t sqlite_nodes < <(find "$WORK/better-sqlite3-prebuilt" -type f -name '*.node')
  [ "${#sqlite_nodes[@]}" -eq 1 ] || {
    echo "expected one .node in $SQLITE_TGZ, found ${#sqlite_nodes[@]}" >&2
    exit 1
  }
  cp "${sqlite_nodes[0]}" "$SQLITE_NODE"
else
  log "No arm64 better-sqlite3 v$SQLITE prebuilt for Electron ABI $ABI; building from source"
  for tool in g++ make; do
    command -v "$tool" >/dev/null || {
      echo "missing required tool for the better-sqlite3 source build: $tool" >&2
      exit 1
    }
  done
  SQLITE_SRC_TGZ=better-sqlite3-v$SQLITE-npm.tar.gz
  if [ ! -f "dl/$SQLITE_SRC_TGZ" ]; then
    log "Downloading $SQLITE_SRC_TGZ"
    curl -fL --retry 3 -o "dl/$SQLITE_SRC_TGZ.part" \
      "https://registry.npmjs.org/better-sqlite3/-/better-sqlite3-$SQLITE.tgz" \
      && mv "dl/$SQLITE_SRC_TGZ.part" "dl/$SQLITE_SRC_TGZ"
  fi
  integrity=$(curl -fsSL "https://registry.npmjs.org/better-sqlite3/$SQLITE" \
    | python3 -c 'import json,sys;print(json.load(sys.stdin).get("dist",{}).get("integrity",""))')
  case "$integrity" in
    sha512-*) ;;
    *) echo "registry metadata has no sha512 integrity for better-sqlite3 $SQLITE" >&2; exit 1 ;;
  esac
  have="sha512-$(sha512sum "dl/$SQLITE_SRC_TGZ" | cut -d' ' -f1 \
    | python3 -c 'import sys,base64;print(base64.b64encode(bytes.fromhex(sys.stdin.read().strip())).decode())')"
  [ "$have" = "$integrity" ] || { echo "sha512 mismatch for dl/$SQLITE_SRC_TGZ" >&2; exit 1; }
  rm -rf "$WORK/better-sqlite3-src" && mkdir -p "$WORK/better-sqlite3-src"
  bsdtar -xzf "dl/$SQLITE_SRC_TGZ" -C "$WORK/better-sqlite3-src" --strip-components 1
  npx -y node-gyp@11 rebuild --directory "$WORK/better-sqlite3-src" \
    --target="$ELECTRON" --runtime=electron --dist-url=https://electronjs.org/headers \
    --arch=arm64 --release --jobs="$(nproc)"
  [ -f "$WORK/better-sqlite3-src/build/Release/better_sqlite3.node" ] || {
    echo "better-sqlite3 source build produced no build/Release/better_sqlite3.node" >&2
    exit 1
  }
  cp "$WORK/better-sqlite3-src/build/Release/better_sqlite3.node" "$SQLITE_NODE"
fi
BSQL_DIR="$WORK/asar/node_modules/better-sqlite3"
[ -d "$BSQL_DIR" ] || { echo "better-sqlite3 is missing from app.asar" >&2; exit 1; }
# Upstream also ships x64 copies (2.10.0: bin/linux-x64-<ABI>/better-sqlite3.node
# and build/Release/test_extension.node). Drop every upstream native file and
# install only our arm64 addon.
find "$BSQL_DIR" -type f -name '*.node' -delete
rm -rf "$BSQL_DIR/build" "$BSQL_DIR/bin"
mkdir -p "$BSQL_DIR/build/Release"
cp "$SQLITE_NODE" "$BSQL_DIR/build/Release/better_sqlite3.node"
log "Verifying better-sqlite3 $SQLITE against the arm64 Electron runtime"
ELECTRON_RUN_AS_NODE=1 BSQL_DIR="$BSQL_DIR" EXPECT_ABI="$ABI" "$STAGE/typeless" -e '
const path = process.env.BSQL_DIR;
if (process.versions.modules !== process.env.EXPECT_ABI)
  throw new Error("Electron ABI changed: " + process.versions.modules + " != " + process.env.EXPECT_ABI);
const Database = require(path);
const db = new Database(":memory:");
db.exec("CREATE TABLE t (x INTEGER); INSERT INTO t VALUES (42)");
const row = db.prepare("SELECT x FROM t").get();
const version = require(path + "/package.json").version;
db.close();
if (row.x !== 42) throw new Error("better-sqlite3 query returned " + JSON.stringify(row));
console.log("better-sqlite3 " + version + " loaded and queried on Electron ABI " + process.versions.modules);
'
[ -d "$WORK/asar/node_modules/koffi/build/koffi/linux_arm64" ] || { echo "koffi has no linux_arm64 build" >&2; exit 1; }
find "$WORK/asar/node_modules/koffi/build/koffi" -mindepth 1 -maxdepth 1 ! -name linux_arm64 -exec rm -rf {} +
log "Verifying koffi against the arm64 Electron runtime"
ELECTRON_RUN_AS_NODE=1 KOFFI_DIR="$WORK/asar/node_modules/koffi" "$STAGE/typeless" -e '
const koffi = require(process.env.KOFFI_DIR);
const pkg = require(process.env.KOFFI_DIR + "/package.json");
if (typeof koffi.load !== "function") throw new Error("koffi.load is missing");
console.log("koffi " + pkg.version + " loaded on " + process.platform + "/" + process.arch);
'
# @libsql/client ships one native addon per platform. Upstream already bundles
# linux-arm64-gnu; drop the other architectures so only aarch64 is unpacked.
LIBSQL_NODE="$WORK/asar/node_modules/@libsql/linux-arm64-gnu/index.node"
[ -f "$LIBSQL_NODE" ] || {
  echo "upstream app.asar has no @libsql/linux-arm64-gnu native module" >&2
  exit 1
}
find "$WORK/asar/node_modules/@libsql" -mindepth 1 -maxdepth 1 -type d \
  \( -name 'linux-*' -o -name 'darwin-*' -o -name 'win32-*' \) \
  ! -name 'linux-arm64-gnu' -exec rm -rf {} +
log "Verifying @libsql/linux-arm64-gnu against the arm64 Electron runtime"
ELECTRON_RUN_AS_NODE=1 LIBSQL_NODE="$LIBSQL_NODE" "$STAGE/typeless" -e '
require(process.env.LIBSQL_NODE);
console.log("@libsql/linux-arm64-gnu loaded on " + process.platform + "/" + process.arch);
'
for p in patches/*.sh; do echo "patch: $(basename "$p")"; bash "$p" "$WORK/asar"; done
npx -y @electron/asar pack "$WORK/asar" "$STAGE/resources/app.asar" --unpack "*.node"

log "Installing arm64 helpers"
# Every native helper directory shipped by upstream must have an arm64
# reimplementation, and vice versa; fail loudly when upstream adds one.
for d in "$X64"/resources/lib/*/; do
  name=$(basename "$d")
  [ -d "$ROOT/helpers/out/$name" ] || {
    echo "upstream ships native helper '$name' with no arm64 reimplementation under helpers/" >&2
    exit 1
  }
done
for d in helpers/out/*/; do
  name=$(basename "$d")
  [ -d "$X64/resources/lib/$name" ] || {
    echo "helpers/out has '$name' but upstream resources/lib does not" >&2
    exit 1
  }
  mkdir -p "$STAGE/resources/lib/$name"
  cp -a "$d"/. "$STAGE/resources/lib/$name/"
done

log "Mirroring the upstream Electron fuses"
npx -y @electron/fuses write --app "$STAGE/typeless" \
  RunAsNode=on EnableCookieEncryption=off EnableNodeOptionsEnvironmentVariable=on \
  EnableNodeCliInspectArguments=on EnableEmbeddedAsarIntegrityValidation=off \
  OnlyLoadAppFromAsar=on LoadBrowserProcessSpecificV8Snapshot=off GrantFileProtocolExtraPrivileges=on

cp -a "$WORK/x64/usr/share/icons" "$ROOT/stage/" 2>/dev/null || true
echo "$VERSION" > "$STAGE/.typeless-omarchy-version"
log "Built Typeless $VERSION (Electron $ELECTRON) at $STAGE — run ./install.sh"
