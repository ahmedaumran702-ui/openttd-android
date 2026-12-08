#!/usr/bin/env bash
#
# Runs the OpenTTD APK on an Android emulator and fails unless the game speaks.
#
# This is the device in the loop: it installs the APK, starts it, gets past the
# first-run questions the way a player would, and then checks the speech log.
# The game logs every line it asks the text-to-speech engine to say (SPEAK) and
# every callback the engine reports back (START, DONE, ERROR). A build where a
# screen goes silent fails here instead of reaching a player.
#
# Usage: emulator-test.sh <path to the APK>
#
# The emulator must already be booted; the CI workflow starts it.

set -uo pipefail

apk="${1:?usage: emulator-test.sh <apk>}"
log="/tmp/tiq-logcat.txt"

echo "== waiting for the emulator"
adb wait-for-device
for _ in $(seq 1 120); do
	if [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]; then break; fi
	sleep 5
done
adb shell wm dismiss-keyguard > /dev/null 2>&1 || true
adb shell input keyevent 82 > /dev/null 2>&1 || true
adb shell settings put global window_animation_scale 0 > /dev/null 2>&1 || true
adb shell settings put global transition_animation_scale 0 > /dev/null 2>&1 || true
adb shell settings put global animator_duration_scale 0 > /dev/null 2>&1 || true

echo "== speech engines on this image"
adb shell pm list packages 2>/dev/null | grep -i tts || echo "(no package with tts in its name)"
echo "default engine: $(adb shell settings get secure tts_default_synth 2>/dev/null | tr -d '\r')"

echo "== installing $apk"
adb logcat -c || true
if ! adb install -r -g "$apk"; then
	echo "::error::The APK did not install on the emulator."
	exit 1
fi

echo "== starting the app"
adb shell am start -n org.openttd.android/.LauncherActivity || true

python3 - "$log" <<'PY'
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

log_path = sys.argv[1]
tag = "TIQ_TTS"
# The first run asks where to keep the savegames; "Keep in app folder" is the
# answer that needs no permissions. Tap it like a player would.
answers = ["keep in app folder", "location_app", "keep in the app folder"]
deadline = time.time() + 900


def adb(*args):
    return subprocess.run(["adb", *args], capture_output=True, text=True).stdout


def ui_dump():
    for _ in range(3):
        adb("shell", "uiautomator", "dump", "/sdcard/ui.xml")
        xml = adb("shell", "cat", "/sdcard/ui.xml")
        if xml.lstrip().startswith("<?xml"):
            return xml
        time.sleep(3)
    return ""


def tap_answer(xml):
    try:
        root = ET.fromstring(xml)
    except ET.ParseError:
        return None
    for node in root.iter("node"):
        for field in ("text", "content-desc"):
            label = (node.get(field) or "").strip()
            if not label:
                continue
            for answer in answers:
                if answer in label.lower():
                    numbers = [int(n) for n in re.findall(r"-?\d+", node.get("bounds") or "")]
                    if len(numbers) == 4:
                        adb("shell", "input", "tap",
                            str((numbers[0] + numbers[2]) // 2),
                            str((numbers[1] + numbers[3]) // 2))
                        return label
    return None


spoken = {}
last_tap = 0.0
while time.time() < deadline:
    if time.time() - last_tap > 15:
        last_tap = time.time()
        hit = tap_answer(ui_dump())
        if hit:
            print("answered the first-run question: %s" % hit, flush=True)
            time.sleep(3)
            continue

    for line in adb("logcat", "-d", "-s", tag + ":*").splitlines():
        match = re.search(r"\b(SPEAK|START|DONE|ERROR) (u\d+)(?: (.*))?$", line)
        if not match:
            continue
        kind, utterance_id, text = match.group(1), match.group(2), (match.group(3) or "").strip()
        if kind == "SPEAK":
            print("asked to say %s: %s" % (utterance_id, text), flush=True)
        spoken.setdefault(utterance_id, set()).add(kind)

    if len(spoken) >= 2 and all("DONE" in kinds for kinds in spoken.values()):
        break
    time.sleep(5)

with open(log_path, "w") as handle:
    handle.write(adb("logcat", "-d"))

ok = True
if not spoken:
    print("::error::The game never asked the speech engine to say anything.")
    ok = False
for utterance_id in sorted(spoken, key=lambda u: int(u[1:])):
    kinds = spoken[utterance_id]
    print("utterance %s: %s" % (utterance_id, ", ".join(sorted(kinds))))
    if "DONE" not in kinds:
        print("::error::Utterance %s was asked for but never spoken." % utterance_id)
        ok = False
if len(spoken) < 2:
    print("::error::Expected two spoken lines (startup and main menu), the game said %d." % len(spoken))
    ok = False
if ok:
    print("SPEECH OK: the game spoke %d lines through the Android engine." % len(spoken))
sys.exit(0 if ok else 1)
PY
status=$?

echo "== speech log"
adb logcat -d -s TIQ_TTS:* || true
echo "== game log, last 80 lines"
adb logcat -d -s OpenTTD:* | tail -80 || true
echo "== crashes"
adb logcat -d -b crash | tail -40 || true

exit $status
