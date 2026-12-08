#!/usr/bin/env bash
#
# Runs the OpenTTD APK on an Android emulator and fails unless the game speaks.
#
# This is the device in the loop: it installs the APK, starts it, gets past the
# first-run questions the way a player would, and then checks the speech log.
# Two things are counted separately, because they fail for different reasons:
#   REQUEST <line>  the game asked for a line to be spoken (logged in C++)
#   SPEAK uN        the engine was handed the line (logged in Java)
#   DONE uN         the engine reported that it finished speaking it
# A screen that asks for nothing has no narration; a screen that asks but is
# never spoken has a broken engine. Both fail the build.
#
# Usage: emulator-test.sh <path to the APK>
#
# The emulator must already be booted; the CI workflow starts it.

set -uo pipefail

apk="${1:?usage: emulator-test.sh <apk>}"
log="/tmp/tiq-logcat.txt"
full="/tmp/tiq-logcat-full.txt"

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
echo "== selecting a text-to-speech engine"
# A phone has one selected; a fresh emulator image often has none, which makes
# TextToSpeech fail to start. Select the engine the image ships.
adb shell settings put secure tts_default_synth com.google.android.tts > /dev/null 2>&1 || true
echo "default engine: $(adb shell settings get secure tts_default_synth 2>/dev/null | tr -d '\r')"
adb shell dumpsys package com.google.android.tts 2>/dev/null | grep -E "versionName|codePath" | head -2 || true

echo "== installing $apk"
adb logcat -c || true
if ! adb install -r -g "$apk"; then
	echo "::error::The APK did not install on the emulator."
	exit 1
fi

echo "== starting the app"
adb shell am start -n org.openttd.android/.LauncherActivity || true

python3 - "$log" "$full" <<'PY'
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

log_path, full_path = sys.argv[1], sys.argv[2]
# The first run asks where to keep the savegames; "Keep in app folder" is the
# answer that needs no permissions. Tap it like a player would.
answers = ["keep in app folder", "location_app"]
deadline = time.time() + 420
started = time.time()
last_tap = 0.0
last_report = 0.0

requested = []
spoken = {}
started_engine = False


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


def collect():
    for line in adb("logcat", "-d", "-s", "TIQ_TTS:*").splitlines():
        match = re.search(r"TIQ_TTS\s*:\s*(.+)$", line)
        if not match:
            continue
        payload = match.group(1).strip()
        kind, _, rest = payload.partition(" ")
        if kind == "REQUEST":
            requested.append(rest)
            print("the game asked to say: %s" % rest, flush=True)
        elif kind == "SPEAK":
            utterance_id, _, text = rest.partition(" ")
            spoken.setdefault(utterance_id, set()).add("SPEAK")
            print("engine was handed %s: %s" % (utterance_id, text), flush=True)
        elif kind in ("START", "DONE", "ERROR"):
            spoken.setdefault(rest.strip(), set()).add(kind)
        elif kind in ("INIT_OK", "INIT_FAILED", "ENGINE", "VOICE"):
            print("engine: %s %s" % (kind, rest), flush=True)


def finished():
    return sum(1 for kinds in spoken.values() if "DONE" in kinds)


while time.time() < deadline:
    if time.time() - last_tap > 15:
        last_tap = time.time()
        hit = tap_answer(ui_dump())
        if hit:
            print("answered the first-run question: %s" % hit, flush=True)
            time.sleep(3)
            continue

    collect()

    if len(requested) >= 2 and finished() >= 2:
        break

    if time.time() - last_report > 30:
        last_report = time.time()
        focus = adb("shell", "dumpsys window", "|", "grep", "mCurrentFocus")
        alive = adb("shell", "ps", "-A") or ""
        print("... %ds: %d asked, %d spoken, game process %s, focus %s" % (
            int(time.time() - started), len(requested), finished(),
            "alive" if "openttd" in alive else "missing",
            (focus or "").strip()[:80]), flush=True)

    time.sleep(5)

with open(log_path, "w") as handle:
    handle.write(adb("logcat", "-d", "-s", "TIQ_TTS:*"))
with open(full_path, "w") as handle:
    handle.write(adb("logcat", "-d"))

ok = True
if len(requested) < 2:
    print("::error::The game asked for %d lines; expected 2 (startup and main menu)." % len(requested))
    ok = False
if finished() < 2:
    print("::error::The engine finished %d lines; expected 2." % finished())
    ok = False
for utterance_id in sorted(spoken, key=lambda u: int(u[1:]) if u[1:].isdigit() else 0):
    kinds = spoken[utterance_id]
    if "DONE" not in kinds:
        print("::error::Utterance %s: %s" % (utterance_id, ", ".join(sorted(kinds))))
if ok:
    print("SPEECH OK: the game asked for %d lines and the engine spoke %d." % (len(requested), finished()))
sys.exit(0 if ok else 1)
PY
status=$?

echo "== speech log"
adb logcat -d -s TIQ_TTS:* || true
echo "== game process"
adb shell ps -A 2>/dev/null | grep -i openttd || echo "(no openttd process)"
echo "== game log, last 60 lines"
adb logcat -d -s OpenTTD:* | tail -60 || true
echo "== last 60 lines of everything"
tail -60 "$full" 2>/dev/null || true
echo "== crashes"
adb logcat -d -b crash | tail -40 || true

exit $status
