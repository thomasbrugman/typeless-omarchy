#!/usr/bin/env bash
# Typeless keeps its 750x500 transparent floating-bar XWayland window mapped for
# the whole session and hides it only with an XShape bounding region. Hyprland's
# foreign-toplevel list (used by the screen-share / screen-recording window
# picker) includes every mapped window, so the picker shows an invisible "Status"
# window whenever Typeless is open. Unmap the bar while it has no UI rects and
# map it again only while the renderer reports something to draw. Also keep the
# renderer's 100ms position polling running while the window is hidden so the bar
# appears as soon as it has content.
set -euo pipefail
f="$1/dist/main/index.js"
grep -q '__typelessOmarchyHasContent' "$f" && exit 0
python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()

old_web_preferences = "'webPreferences':{'nodeIntegration':!0x1,'contextIsolation':!0x0,'preload':mm}"
new_web_preferences = "'webPreferences':{'nodeIntegration':!0x1,'contextIsolation':!0x0,'backgroundThrottling':!0x1,'preload':mm}"

old_set_shape = "cc=(_0x4c7ec5,_0x15317b)=>{const _0x3b1257=_0x202762;!_0x4c7ec5||_0x4c7ec5[_0x3b1257(0x224)]()||(_0x4c7ec5['setIgnoreMouseEvents'](!0x1,{'forward':!0x1}),_0x4c7ec5[_0x3b1257(0xa1e)](am(_0x15317b)));}"
new_set_shape = (
    "cc=(_0x4c7ec5,_0x15317b)=>{const _0x3b1257=_0x202762;"
    "if(!_0x4c7ec5||_0x4c7ec5[_0x3b1257(0x224)]())return;"
    "_0x4c7ec5['setIgnoreMouseEvents'](!0x1,{'forward':!0x1});"
    "_0x4c7ec5[_0x3b1257(0xa1e)](am(_0x15317b));"
    "const _0xomarchyHasContent=Array.isArray(_0x15317b)&&_0x15317b.some(_0xomarchyRect=>"
    "_0xomarchyRect&&_0xomarchyRect['right']-_0xomarchyRect['left']>=0x1&&"
    "_0xomarchyRect['bottom']-_0xomarchyRect['top']>=0x1);"
    "_0x4c7ec5['__typelessOmarchyHasContent']=_0xomarchyHasContent;"
    "if(_0xomarchyHasContent){_0x4c7ec5['isVisible']()||_0x4c7ec5['showInactive']();}"
    "else if(_0x4c7ec5['isVisible']()){_0x4c7ec5['hide']();}}"
)

old_show = "['showWindow'](_0x2d18b6){_0x2d18b6['showInactive']();}"
new_show = "['showWindow'](_0x2d18b6){if(_0x2d18b6['__typelessOmarchyHasContent']){_0x2d18b6['showInactive']();}}"

for name, old in (
    ("floating-bar webPreferences", old_web_preferences),
    ("floating-bar setShape", old_set_shape),
    ("floating-bar showWindow", old_show),
):
    assert s.count(old) == 1, f"anchor not found exactly once: {name}"

s = s.replace(old_web_preferences, new_web_preferences)
s = s.replace(old_set_shape, new_set_shape)
s = s.replace(old_show, new_show)
open(p, "w").write(s)
PY
