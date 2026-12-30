# typeless-omarchy

An unofficial arm64 (aarch64) Linux port of [Typeless](https://www.typeless.com),
the AI voice-dictation app, for Omarchy / Hyprland.

Typeless only ships an x64 `.deb` for Linux. The app is Electron, so most of it
runs anywhere once its runtime is swapped, but it loads closed-source x64 native
helpers in-process. On a 16K-page kernel (Apple silicon) x86 emulation isn't an
option, so this repo contains **interoperable arm64 reimplementations** of those
helpers (behaviour reconstructed from the x64 binaries for interoperability),
plus the scripts that turn the official download into a working arm64 install.

The build tracks Typeless's newest release automatically: `./build.sh` reads the
current version from Typeless's update feed, downloads the official `.deb` and
verifies it against the feed's sha512, swaps in the matching arm64 Electron
runtime, rebuilds the native modules, and patches the app bundle. If a future
release changes the bundle layout, the patches fail loudly rather than shipping a
half-ported app. Pin a release with `./build.sh 2.10.0` or
`TYPELESS_VERSION=2.10.0`.

**No Typeless code or binaries are in this repo.** `build.sh` downloads the official
package from Typeless's own update feed at build time (verified against the
feed's sha512) and assembles the port locally. Not affiliated with Typeless.

## Quick start

```bash
./build.sh            # compile helpers, download Typeless, assemble stage/Typeless
./install.sh --all    # app + Hyprland rules + mic-button watcher
```

Then open Typeless from the launcher and sign in.

`./install.sh` without flags installs only the app. `--hyprland` adds the
window rules, `--mic-button[=<source>]` adds the USB-mic button watcher (see
below), and `--all` adds both.

`./uninstall.sh` removes the app, launcher entries, Hyprland rules, the
mic-button service and the installed icons; add `--purge` to also delete
`~/.config/Typeless` (sign-in, history, settings).

## Prebuilt releases

[`.github/workflows/release.yml`](.github/workflows/release.yml) checks
Typeless's update feed every 6 hours and, when a version it has not published
yet appears, builds it on an aarch64 runner and publishes a release with **the
same version number Typeless uses** (upstream `3.0` → release tag `3.0`). The
`.deb` is still fetched from the vendor and checked against the feed's sha512;
only the arm64 runtime, native modules and helpers are ours.

Installing a published build means no toolchain and no compile:

```bash
gh release download --pattern 'Typeless-*-arm64-omarchy.tar.zst' --pattern SHA256SUMS
sha256sum -c SHA256SUMS
tar --zstd -xf Typeless-*-arm64-omarchy.tar.zst
cd Typeless-*-arm64-omarchy
./install.sh --hyprland
```

`gh release download` with no tag downloads the latest release. A newly
published release is then handed to
[`.github/workflows/package.yml`](.github/workflows/package.yml), which builds
the Arch package and deploys the pacman repository (see below).

That builds on Typeless's code without anyone watching, so treat a red run as
"upstream changed something": the patches in `patches/` assert on the bundle
layout they expect and fail loudly rather than shipping a half-ported app.

## Install with pacman

Each release is also repackaged as an Arch package and published as a pacman
repository on GitHub Pages, so it installs and upgrades like any other
package. Add the repository once:

```bash
sudo tee -a /etc/pacman.conf >/dev/null <<'EOF'

[typeless-omarchy]
SigLevel = Optional TrustAll
Server = https://thomasbrugman.github.io/typeless-omarchy
EOF

sudo pacman -Sy
omarchy pkg add typeless-omarchy-bin
```

Upgrades then arrive with `omarchy update` or `pacman -Syu`. The package
installs `/opt/Typeless`, `/usr/bin/typeless`, a desktop entry, and udev rules
that grant the seat user access to `/dev/input/event*` and `/dev/uinput`, so no
group changes or config edits are needed. The floating-bar rules ship in
`/usr/share/typeless-omarchy/hypr/typeless.lua`; the post-install message shows
how to enable them.

Packages are unsigned and the server is HTTPS-only (`TrustAll` above is what
lets pacman accept them). Signing the repository with a key held in CI is the
obvious improvement if that trust model is too loose. `typeless-bin` from the
AUR conflicts, so remove it first — pacman will do it for you on install.

The Package workflow deploys with GitHub Pages, so a fork needs Pages enabled
once with **Source: GitHub Actions** in the repository settings.

### Requirements

- aarch64 Linux with Wayland (tested: Omarchy, Hyprland 0.57, PipeWire)
- Build: `base-devel`, `pkg-config`, `libpulse`, `libsecret`, `glib2`,
  `at-spi2-core`, `dbus`, `wayland`, `wayland-protocols`, `libarchive`
  (`bsdtar`), `curl`, `python3`, `make`, Node.js 20+ (`npx`; CI uses 22).
  When WiseLibs has no arm64 prebuild for the bundled `better-sqlite3`
  version and Electron ABI, `build.sh` compiles that exact version from source
  with `node-gyp` and Electron's headers, which also needs `g++` and network
  access to the npm registry and `electronjs.org`.
- Runtime: `wl-clipboard`, `at-spi2-core`, XWayland
- Read access to `/dev/input/event*` and write access to `/dev/uinput`
  (logind's `uaccess` ACLs, the package's udev rules, or the `input` group)

## What gets built

| Piece | Source | Notes |
|---|---|---|
| Electron runtime | electron/electron releases | Same version as upstream (detected from the `.deb`), fuses mirrored |
| `better-sqlite3` | WiseLibs prebuild, or the bundled version from npm | Matched to the Electron ABI; built with `node-gyp` when WiseLibs has no arm64 prebuild for that ABI |
| `@libsql/linux-arm64-gnu` | bundled in the app | Upstream's arm64 addon is kept; the x64/musl addons are dropped |
| `koffi` | bundled in the app | Its `linux_arm64` build is already in `app.asar`; the other platforms are dropped |
| `libKeyboardHelper.so` | `helpers/keyboard-helper` | Global hotkeys from evdev |
| `libInputHelper.so` + `typeless-clipboard` | `helpers/input-helper` | Text insertion: clipboard + Ctrl+V (Ctrl+Shift+V in terminals) through a uinput keyboard, clipboard restored afterwards |
| `libContextHelper.so` | `helpers/context-helper` | Focused app (Hyprland IPC), focused element / surrounding text / URL (AT-SPI) |
| `libUtilHelper.so` | `helpers/util-helper` | Audio devices, ducking, sounds, device id, permission checks |
| `libopusenc.so` | `helpers/libopusenc` | libopus 1.5.2 + libopusenc 0.2.1 + the app's wrapper API |
| `libopuschunk.so` | `helpers/libopuschunk` | Continuous-encoding chunk sessions (added by Typeless 2.5.0) |
| `typeless-atspi-helper` | `helpers/linux-shared` | Shared out-of-process AT-SPI helper for `libInputHelper` |
| `libtypeless-runtime.so` | `helpers/linux-shared` | Shutdown/spawn gate loaded by the 2.5.0+ app |

Each helper has its own `build.sh` and headless tests under `test/`.

`patches/` edits the app bundle:

- `10-disable-updater.sh` — the upstream feed only has x64 packages, so the
  in-app updater always reports "up to date". To update, run
  `./build.sh <new-version>` and `./install.sh`.
- `20-force-x11.sh` — the floating bar positions itself with raw Xlib calls, so
  the app must run under XWayland. Omarchy sets
  `ELECTRON_OZONE_PLATFORM_HINT=wayland` and Typeless rewrites its own launcher
  entries, so the app relaunches itself once with `--ozone-platform=x11`
  (`TYPELESS_ALLOW_WAYLAND=1` disables this).
- `30-hide-floating-bar-when-idle.sh` — Typeless keeps its transparent 750x500
  floating-bar window mapped for the whole session and hides it only with an
  XShape region. Map it only while the renderer reports UI rects and unmap it
  (`hide()`) when idle, so it stops showing up as an invisible "Status" window in
  Hyprland screen-share / screen-recording pickers. `backgroundThrottling` is
  disabled for the bar so its 100 ms position polling keeps running while hidden.

## Tests

The tests are headless and live in each helper's `test/` directory. They use
[koffi](https://koffi.dev) to load the built `.so` exactly the way the app does:

```bash
# install the test dependency (package-lock.json is checked in)
for f in helpers/*/test/package.json; do (cd "$(dirname "$f")" && npm ci); done

# build all helpers (or run ./build.sh for the full app)
./build.sh

# shared AT-SPI helper: codec round trip + libtypeless-runtime gate
helpers/linux-shared/build.sh test
./helpers/linux-shared/test/build/a11y_client_test codec
./helpers/linux-shared/test/build/runtime_test

# context helper (needs a running AT-SPI bus)
node helpers/context-helper/test/harness.mjs
node helpers/context-helper/test/edge.mjs
node helpers/context-helper/test/poll.mjs 10

# input helper ABI (does not need /dev/uinput)
node helpers/input-helper/test/abi_test.mjs

# audio encoders
node helpers/libopusenc/test/test.js
node helpers/libopuschunk/test/test.js

# util helper (needs a running PulseAudio/PipeWire server and secret-tool)
node helpers/util-helper/test/test.js
node helpers/util-helper/test/a11y_test.js

# keyboard helper and end-to-end paste need /dev/uinput; see the header of each file
node helpers/keyboard-helper/test/test.js
```

## Differences from upstream behaviour

- **Hotkeys don't grab the keyboard.** Upstream takes exclusive control of every
  keyboard (EVIOCGRAB) so shortcut keys don't reach apps; that breaks other
  hotkey readers such as Wispr Flow. This port listens passively by default;
  `KEYBOARD_HELPER_NO_GRAB=0` restores grabbing.
- **Non-keyboard buttons work.** Upstream only watches full keyboards; this port
  also reads media/consumer-key devices (headset buttons, remotes) and names
  keys it doesn't know (e.g. `VoiceCommand`, `Fn`).
- **Accessibility check** asks the AT-SPI bus directly instead of going through
  the helper process, which deadlocks while a Typeless window has focus.
- **The 2.5.0+ native runtime is supported.** `libContextHelper`, `libInputHelper`
  and `libUtilHelper` export the 2.5.0 shutdown hook
  (`typeless_shutdown_a11y_client`), and the app's `libtypeless-runtime.so`
  shutdown/spawn gate is reimplemented, so the native runtime setup and
  shutdown sequence succeed.
- **The 2.10.0 helper ABI is supported.** The async context/input calls in
  2.10.0 pass a timeout first (`getFocusedAppInfoAsync`,
  `getFocusedElementInfoAsync`, `getSelectedTextAsync`,
  `getCurrentInputStateAsync`, `getSelectedTextBySimulateCopyAsync`); the
  helpers accept that ABI and use the timeout where the underlying reader has
  a budget. `libContextHelper` also provides the optional
  `getFocusedAppIdentityAsync` binding the 2.10.0 app probes for when context
  collection is disabled.
- **The floating bar is unmapped while idle.** This port hides the bar's
  XWayland window when it has no UI to show, so screen-recording / screen-share
  window pickers don't list a phantom invisible window. While the bar is
  visible, its Hyprland rule keeps `no_focus = true` so the transparent 750x500
  canvas stays click-through; a 50 ms Lua timer clears `no_focus` only while the
  pointer is inside the pill hitbox, and the rules file restores focus to the
  previous window after a bar click so the transcript still goes to the app you
  were dictating into.

## Mic mute button → dictation (`extras/mic-button`)

Some USB mics (e.g. the JIAYZ BY-GM18CU) have a button that toggles a
*hardware* mute and reports nothing to the computer: no key event, no mixer
change. A muted mic streams exact digital zeros, while a live one always has a
noise floor, so `typeless-mic-button` listens to the mic and taps a virtual
`VoiceCommand` key whenever the state flips:

- unmute (LED live) → tap → Typeless starts dictating
- mute → tap → Typeless finishes and pastes

Setup: `./install.sh --mic-button=<source>` (find the source with
`pactl list short sources`; the default is the BY-GM18CU), then in Typeless
set the **Dictate** shortcut by pressing the mic button once.

The key and behaviour are set in `~/.config/typeless-mic-button.env`
(restart with `systemctl --user restart typeless-mic-button`):

| App | `MIC_BUTTON_KEY` | `MIC_BUTTON_MODE` | Bind in the app |
|---|---|---|---|
| Typeless (default) | `voicecommand` | `tap` | Dictate → press the button once |
| Wispr Flow | `f24` + `MIC_BUTTON_MODIFIER=rightctrl` | `hold` | Push-to-talk → unmute, then mute |

Wispr Flow only reads devices that have letter keys, has no `VoiceCommand`
key code and insists on a modifier, so for Wispr the watcher holds
Right Ctrl + F24 while the mic is live (push-to-talk). Its helper also only
opens input devices that exist when it starts: start Wispr after the watcher
(or restart Wispr after restarting the watcher).

- The virtual device is disabled in Hyprland (`config/hypr/typeless.lua`) so
  the key never reaches apps; Typeless reads `/dev/input` directly.
- The watcher keeps a capture stream open, so Omarchy's bar microphone icon
  always shows "in use". The mic's LED is the real indicator.
- It follows the mute state, not Typeless's state: if dictation ends another
  way, the next mute starts one. Press the button again to resync.

## Troubleshooting

- **Orange border / box over the screen:** the floating bar window is missing
  its rules. Manual install: run `./install.sh --hyprland`. Pacman install:
  enable `/usr/share/typeless-omarchy/hypr/typeless.lua` as shown by the
  post-install message. Then restart Typeless.
- **Frosted/blurred rectangle over the screen:** the floating-bar rule is from
  an older install without `no_blur = true`, so Hyprland blurs the transparent
  750x500 canvas. Update `~/.config/hypr/typeless.lua` (re-run
  `./install.sh --hyprland`, or update the package) and reload Hyprland.
- **Done / Dismiss on the floating bar do nothing:** the installed rule has
  `no_focus = true` without the pill-hitbox timer (Hyprland's `no_focus` also
  excludes the window from pointer hit-testing). Update
  `~/.config/hypr/typeless.lua` and reload Hyprland. The current rule keeps the
  canvas click-through and temporarily allows pointer input only over the pill.
- **The mouse is dead over a large rectangle while dictating:** the rule has
  `no_focus` cleared for the whole window, so Hyprland routes the full 750x500
  canvas to Typeless even though only the pill is drawn. Update
  `~/.config/hypr/typeless.lua` and reload Hyprland so only the pill hitbox
  receives input.
- **A blank "Status" / "Typeless-floating-bar" window appears in the screen
  recording picker:** the bar's transparent XWayland canvas is mapped while idle
  (older build without `patches/30-hide-floating-bar-when-idle.sh`). Rebuild /
  update the package so the window is unmapped whenever the bar has nothing to
  draw.
- **App exits at start with `BadWindow`:** it's running on native Wayland; check
  that `patches/20-force-x11.sh` was applied (rebuild).
- **`AT-SPI helper did not exit` or a missing native library on 2.5.0+:** rebuild
  with the current helper sources; the app loads `libtypeless-runtime.so` and
  calls `typeless_shutdown_a11y_client` in each helper.
- **Logs:** start `~/.local/opt/Typeless/typeless` (manual install) or
  `/opt/Typeless/typeless` (pacman) from a terminal; the helpers print to
  stderr. Mic watcher: `journalctl --user -u typeless-mic-button`.

## License

MIT for the scripts and helper sources in this repository; see
[LICENSE](LICENSE). Typeless itself is proprietary, is not included, and is
downloaded from its vendor at build time under its own terms. This is an
unofficial project, not affiliated with or endorsed by Typeless.
