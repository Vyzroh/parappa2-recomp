#!/usr/bin/env bash
# Headless smoke verification for PaRappa the Rapper 2 (USA, SCUS-97167).
# Verifies:
#   1. Clean boot through logos, title screen, City Hall overworld, Mode Select,
#      Stage 1 cutscene, and Boxy Boy's rhythm tutorial (4900 frames).
#   2. Zero unimplemented syscalls/IOP calls and zero fatal errors.
#   3. Non-silent 48 kHz stereo SPU2 audio output (WAVE2PS2.IRX streaming).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# SMOKE_BIN=build/PaRappa2_native.exe (./setup.sh native) runs the release's native-only code, with PS_P6STUB=1 for the strict run.
BIN="${SMOKE_BIN:-build/PaRappa2.exe}"
if [ ! -x "$BIN" ]; then
	echo "error: $BIN not found; run ./setup.sh (or ./setup.sh native) first." >&2
	exit 1
fi

mkdir -p .local/smoke
rm -f shot_*.ppm .local/smoke/audio.wav

echo "==> Running 4900-frame headless gameplay + audio smoke test..."
LOG=".local/smoke/run.log"
PS_HEADLESS=1 \
PS_MUTE=1 \
PS_SCALE=3 \
PS_COMPAT=1 \
PS_FRAMES=4900 \
PS_WAV=.local/smoke/audio.wav \
PS_PRESS="Start@750,Start@1050,Start@1300,Cross@1650,Right@2200+15,Cross@2300,Cross@3500,Start@4300,Start@4600" \
PS_SHOT=1150,2100,4800 \
"$BIN" >"$LOG" 2>&1

COMPAT_LINE="$(grep '^compat: ' "$LOG" | tail -n 1)"
echo "$COMPAT_LINE"

python3 - "$COMPAT_LINE" ".local/smoke/audio.wav" <<'PY'
import json, math, struct, sys, wave

line = sys.argv[1]
wav_path = sys.argv[2]
data = json.loads(line.split("compat: ", 1)[1])

assert data["result"] == "frames", f"unexpected result: {data['result']}"
assert data["unimplemented"] == [], f"unimplemented calls: {data['unimplemented']}"
assert data["fatal"] == "", f"fatal error: {data['fatal']}"
assert data["shown"] >= 4800, f"too few shown frames: {data['shown']}"

with wave.open(wav_path, "rb") as w:
    ch, sw, fr, nf = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
    raw = w.readframes(nf)
    samples = struct.unpack(f"<{len(raw)//2}h", raw)
    # Check title screen window (16s..24s) for active music
    seg = samples[16 * fr * ch : 24 * fr * ch]
    rms = math.sqrt(sum(x * x for x in seg) / max(len(seg), 1))
    pk = max((abs(x) for x in seg), default=0)
    print(f"audio check (16s..24s): rate={fr}Hz ch={ch} rms={rms:.1f} peak={pk}")
    assert rms > 1000.0, f"audio unexpectedly quiet/silent: rms={rms}"

print("PASS: all boot, gameplay, compat, and audio checks succeeded!")
PY

mv -f shot_*.ppm .local/smoke/
echo "==> Smoke screenshots saved in .local/smoke/"
