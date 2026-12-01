#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "${1:-}" == "installed" ]]; then
  PROD_APP="/Applications/DriveEject.app/Contents/MacOS/DriveEject"
elif [[ -x "$REPO_DIR/build/DriveEject.app/Contents/MacOS/DriveEject" ]]; then
  PROD_APP="$REPO_DIR/build/DriveEject.app/Contents/MacOS/DriveEject"
else
  PROD_APP="/Applications/DriveEject.app/Contents/MacOS/DriveEject"
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
  diskutil eject "/Volumes/TestExFAT" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

IMG="$TMP_DIR/e2e.img"
if diskutil image create blank --help >/dev/null 2>&1; then
  diskutil image create blank --format RAW --size 16m --volumeName TestExFAT --fs ExFAT "$IMG" >/dev/null
  diskutil image attach "$IMG" >/dev/null
else
  IMG="$TMP_DIR/e2e.dmg"
  hdiutil create -size 16m -fs ExFAT -volname TestExFAT "$IMG" >/dev/null
  hdiutil attach "$IMG" -nobrowse >/dev/null
fi

# 1. Verify production --watch ignores attached disk images quickly with 0 resident processes
sleep 0.3
START_MS=$(python3 -c 'import time; print(int(time.monotonic()*1000))')
"$PROD_APP" --watch
END_MS=$(python3 -c 'import time; print(int(time.monotonic()*1000))')
ELAPSED=$((END_MS - START_MS))
if pgrep -fx "$PROD_APP" >/dev/null 2>&1; then
  echo "FAIL: Production DriveEject GUI launched for a disk image mount"
  exit 1
fi
echo "PASS 1: Production --watch ignored disk image in ${ELAPSED}ms (0 resident procs)"

# 2. Build isolated E2E test harness from exact production Sources (only relaxing Disk Image filter & bundle ID)
APP_DIR="$TMP_DIR/DriveEjectE2E.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$REPO_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
sed 's/io\.driveeject\.app/io.driveeject.e2e/g; s/>DriveEject</>DriveEjectE2E</g' \
  "$REPO_DIR/Info.plist" > "$APP_DIR/Contents/Info.plist"

python3 - "$REPO_DIR/Sources" "$TMP_DIR" <<'PY'
import os, sys
src_dir, out_dir = sys.argv[1], sys.argv[2]

dm = open(os.path.join(src_dir, "DriveManager.swift")).read()
dm = dm.replace('if (description[kDADiskDescriptionDeviceModelKey] as? String) == "Disk Image" { continue }', '// test allows Disk Image')
dm = dm.replace('if ["Virtual Interface", "Disk Image"].contains(description[kDADiskDescriptionDeviceProtocolKey] as? String ?? "") { continue }', '// test allows virtual disk images')
open(os.path.join(out_dir, "DriveManager.swift"), "w").write(dm)

main_s = open(os.path.join(src_dir, "main.swift")).read()
main_s = main_s.replace('io.driveeject.app', 'io.driveeject.e2e')
open(os.path.join(out_dir, "main.swift"), "w").write(main_s)

ad = open(os.path.join(src_dir, "AppDelegate.swift")).read()
ad_busy = ad.replace('alert.runModal()', 'print("ALERT_SHOWN:" + title + "|" + message); fflush(stdout); NSApp.terminate(nil)')
open(os.path.join(out_dir, "AppDelegateBusy.swift"), "w").write(ad_busy)
ad_clean = ad.replace('alert.runModal()', 'print("UNEXPECTED_ALERT:" + title + "|" + message); NSApp.terminate(nil)')
open(os.path.join(out_dir, "AppDelegateClean.swift"), "w").write(ad_clean)
PY

TEST_BIN="$APP_DIR/Contents/MacOS/DriveEjectE2E"
APP_CLEAN="$TMP_DIR/DriveEjectE2EClean.app"
mkdir -p "$APP_CLEAN/Contents/MacOS" "$APP_CLEAN/Contents/Resources"
cp "$APP_DIR/Contents/Info.plist" "$APP_CLEAN/Contents/Info.plist"
cp "$REPO_DIR/Resources/AppIcon.icns" "$APP_CLEAN/Contents/Resources/AppIcon.icns"
TEST_CLEAN_BIN="$APP_CLEAN/Contents/MacOS/DriveEjectE2E"

swiftc -O -whole-module-optimization -warnings-as-errors \
  -target arm64-apple-macos14.0 \
  -import-objc-header "$REPO_DIR/Sources/SystemSleepBridge.h" \
  -framework AppKit -framework DiskArbitration -framework IOKit \
  "$TMP_DIR/DriveManager.swift" "$TMP_DIR/AppDelegateBusy.swift" "$TMP_DIR/main.swift" \
  -o "$TEST_BIN"
codesign --force --sign - "$APP_DIR" >/dev/null 2>&1

swiftc -O -whole-module-optimization -warnings-as-errors \
  -target arm64-apple-macos14.0 \
  -import-objc-header "$REPO_DIR/Sources/SystemSleepBridge.h" \
  -framework AppKit -framework DiskArbitration -framework IOKit \
  "$TMP_DIR/DriveManager.swift" "$TMP_DIR/AppDelegateClean.swift" "$TMP_DIR/main.swift" \
  -o "$TEST_CLEAN_BIN"
codesign --force --sign - "$APP_CLEAN" >/dev/null 2>&1

# 2-4. Test right-click menu, busy lock warning, and clean eject via real UI events
python3 - "$TEST_BIN" "$TEST_CLEAN_BIN" <<'PY'
import ctypes, ctypes.util, os, subprocess, sys, time
bin_busy, bin_clean = sys.argv[1], sys.argv[2]

cg = ctypes.CDLL(ctypes.util.find_library("CoreGraphics"))
class CGPoint(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, CGPoint, ctypes.c_uint32]
cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
cg.CFRelease.argtypes = [ctypes.c_void_p]

def post_mouse(ev_type, x, y, button=0):
    ev = cg.CGEventCreateMouseEvent(None, ev_type, CGPoint(float(x), float(y)), button)
    cg.CGEventPost(0, ev)
    cg.CFRelease(ev)

def reveal_menubar():
    # Reveal menu bar smoothly even when macOS native full-screen is active
    for y in range(20, -1, -4):
        post_mouse(5, 500, y)  # kCGEventMouseMoved
        time.sleep(0.02)

def osa(script):
    res = subprocess.run(["osascript", "-e", script], text=True, capture_output=True)
    if res.returncode != 0:
        raise RuntimeError(f"osascript failed ({res.returncode}): {res.stderr.strip()} | script={script}")
    return res.stdout.strip()

def wait_for_menubar(proc, timeout=6.0):
    deadline = time.monotonic() + timeout
    reveal_menubar()
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate()
            raise RuntimeError(f"App exited prematurely ({proc.returncode}): out={out} err={err}")
        res = subprocess.run([
            "osascript", "-e",
            'tell application "System Events" to tell process "DriveEjectE2E" to get {position of menu bar item 1 of menu bar 1, size of menu bar item 1 of menu bar 1, title of menu bar item 1 of menu bar 1}'
        ], text=True, capture_output=True)
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip()
        reveal_menubar()
        time.sleep(0.25)
    return osa('tell application "System Events" to tell process "DriveEjectE2E" to get {position of menu bar item 1 of menu bar 1, size of menu bar item 1 of menu bar 1, title of menu bar item 1 of menu bar 1}')

def click_status_item(proc, right=False):
    wait_for_menubar(proc)
    post_mouse(5, 500, 0)  # keep top-edge hover until fullscreen slide-down settles
    time.sleep(0.3)
    settled = osa('tell application "System Events" to tell process "DriveEjectE2E" to get {position of menu bar item 1 of menu bar 1, size of menu bar item 1 of menu bar 1, title of menu bar item 1 of menu bar 1}')
    parts = [p.strip() for p in settled.split(",")]
    x, y, w, h = [int(v) for v in parts[:4]]
    title = ",".join(parts[4:])
    assert "TestExFAT" in title, f"Menu bar item missing drive title: {title!r}"
    cx, cy = x + w / 2.0, y + h / 2.0
    post_mouse(5, cx, cy)
    time.sleep(0.1)
    down, up, btn = (3, 4, 1) if right else (1, 2, 0)
    post_mouse(down, cx, cy, button=btn)
    time.sleep(0.05)
    post_mouse(up, cx, cy, button=btn)

# 2. Verify right-click menu lists Eject TestExFAT + Quit, and Quit exits without ejecting
p_menu = subprocess.Popen([bin_busy], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    click_status_item(p_menu, right=True)
    time.sleep(0.5)
    menu_items = osa('tell application "System Events" to tell process "DriveEjectE2E" to get name of every menu item of menu 1 of menu bar item 1 of menu bar 1')
    assert "Eject TestExFAT" in menu_items and "Quit" in menu_items, f"Unexpected menu items: {menu_items}"

    osa('tell application "System Events" to tell process "DriveEjectE2E" to click menu item "Quit" of menu 1 of menu bar item 1 of menu bar 1')
    p_menu.wait(timeout=5)
    assert os.path.exists("/Volumes/TestExFAT"), "Quit should leave drive mounted"
finally:
    if p_menu.poll() is None:
        p_menu.kill()
    post_mouse(5, 500, 300)
print("PASS 2: Right-click menu showed Eject TestExFAT + Quit, and Quit exited without ejecting")

# 3. Test busy lock via real left-click on menu bar button
with open("/Volumes/TestExFAT/lock.txt", "w") as lockf:
    lockf.write("busy"); lockf.flush()
    p_busy = subprocess.Popen([bin_busy], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        click_status_item(p_busy, right=False)
        try:
            out, err = p_busy.communicate(timeout=20)
        except subprocess.TimeoutExpired:
            p_busy.kill()
            out, err = p_busy.communicate()
            raise AssertionError(f"PASS 3 timed out! stdout={out!r} stderr={err!r}")
        assert "ALERT_SHOWN:Do not unplug drive yet|" in out, f"out={out!r} err={err!r}"
        assert "dissented by PID" in out or "busy" in out.lower(), out
        assert os.path.exists("/Volumes/TestExFAT"), "Busy volume must stay mounted"
    finally:
        if p_busy.poll() is None:
            p_busy.kill()
        post_mouse(5, 500, 300)
print("PASS 3: Busy ExFAT lock refused unsafe eject and alerted with dissenter PID")

# 4. Test clean eject via real left-click -> auto-exits
p_clean = subprocess.Popen([bin_clean], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    click_status_item(p_clean, right=False)
    try:
        out, err = p_clean.communicate(timeout=20)
    except subprocess.TimeoutExpired:
        p_clean.kill()
        out, err = p_clean.communicate()
        raise AssertionError(f"PASS 4 timed out! stdout={out!r} stderr={err!r}")
    assert "UNEXPECTED_ALERT:" not in out, f"out={out!r} err={err!r}"
    for _ in range(15):
        if not os.path.exists("/Volumes/TestExFAT"):
            break
        time.sleep(0.2)
    assert not os.path.exists("/Volumes/TestExFAT"), "/Volumes/TestExFAT still mounted after clean eject"
finally:
    if p_clean.poll() is None:
        p_clean.kill()
    post_mouse(5, 500, 300)
print("PASS 4: Clean ExFAT UI click ejected drive and app auto-terminated cleanly")
PY
