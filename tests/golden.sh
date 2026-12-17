#!/usr/bin/env bash
# Headless golden-run verification for PaRappa the Rapper 2 (USA, SCUS-97167).
# Usage:
#   tests/golden.sh [stage|movie|card|all] [outdir] [--no-poke]
# Environment overrides:
#   GOLDEN_BIN      executable path (default: build/PaRappa2.exe or build/PaRappa2)
#   GOLDEN_SCALE    internal render scale (default: 1)
#   GOLDEN_NO_POKE  set to 1 to run the movie part without PS_POKE=0x380018=1
#   GOLDEN_STAGE_SCORE  expected Stage 1 score (default: 174, the score of the
#                   stage part's press list)
#
# Always runs headless and muted (PS_HEADLESS=1, PS_MUTE=1; never PS_VOLUME)
# with PS_COMPAT=1 and PS_COMPAT_PROBE=0 so the compat input probe never
# interferes with scripted presses or skips the title idle movie.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PART="all"
OUTDIR=""
NO_POKE="${GOLDEN_NO_POKE:-0}"

for arg in "$@"; do
	case "$arg" in
		stage|movie|card|all) PART="$arg" ;;
		--no-poke) NO_POKE=1 ;;
		-h|--help)
			sed -n '2,12p' "$0"
			exit 0
			;;
		*)
			if [ -z "$OUTDIR" ]; then
				OUTDIR="$arg"
			else
				echo "error: unexpected argument: $arg" >&2
				exit 2
			fi
			;;
	esac
done

if [ -z "$OUTDIR" ]; then
	OUTDIR=".local/native-port/golden"
fi

# Resolve Python interpreter (python3 on Linux/macOS, python on Git Bash/Windows).
PYTHON=""
if command -v python3 >/dev/null 2>&1 && python3 -c "import sys" >/dev/null 2>&1; then
	PYTHON="python3"
elif command -v python >/dev/null 2>&1 && python -c "import sys" >/dev/null 2>&1; then
	PYTHON="python"
else
	echo "error: python3 or python not found in PATH." >&2
	exit 1
fi

# Resolve executable.
if [ -n "${GOLDEN_BIN:-}" ]; then
	BIN="$GOLDEN_BIN"
elif [ -x "build/PaRappa2.exe" ]; then
	BIN="build/PaRappa2.exe"
elif [ -x "build/PaRappa2" ]; then
	BIN="build/PaRappa2"
else
	echo "error: build/PaRappa2.exe (or build/PaRappa2) not found; run ./setup.sh or set GOLDEN_BIN." >&2
	exit 1
fi
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"

# Convert a path to host form (Windows drive path under Git Bash/MSYS, unchanged on Unix).
host_path() {
	if command -v cygpath >/dev/null 2>&1; then
		cygpath -m "$1"
	else
		printf '%s' "$1"
	fi
}

# Resolve disc image (default: first .iso in repo root, or PS_DISC if set).
if [ -n "${PS_DISC:-}" ]; then
	DISC_HOST="$PS_DISC"
else
	ISO_PATH="$(ls "$ROOT"/*.iso 2>/dev/null | head -n 1 || true)"
	if [ -z "$ISO_PATH" ]; then
		echo "error: no .iso found in $ROOT and PS_DISC is not set." >&2
		exit 1
	fi
	DISC_HOST="$(host_path "$ISO_PATH")"
fi

SCALE="${GOLDEN_SCALE:-1}"
mkdir -p "$OUTDIR"
OUTDIR_ABS="$(cd "$OUTDIR" && pwd)"

join_press() {
	local IFS=,
	printf '%s' "$*"
}

summarize_run() {
	local label="$1"
	local dir="$2"
	local min_frames="$3"
	local note="${4:-}"
	local want_score="${5:-}"
	"$PYTHON" - "$label" "$dir" "$min_frames" "$note" "$want_score" <<'PY'
import glob, hashlib, json, math, os, struct, sys, wave

label, d, min_frames, note, want_score = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
log_path = os.path.join(d, "run.log")
compat = None
peeks = []  # (vblank, addr, value) from PS_PEEK's "peek: vblank V [0xA] = D (0xH)"
with open(log_path, "r", encoding="utf-8", errors="replace") as f:
    for line in f:
        if line.startswith("compat: "):
            compat = json.loads(line[len("compat: "):])
        elif line.startswith("peek: vblank "):
            t = line.split()
            peeks.append((int(t[2]), int(t[3].strip("[]"), 16), int(t[5])))

if compat is None:
    print(f"FAIL [{label}]: no compat line in {log_path}", file=sys.stderr)
    sys.exit(1)

emu = compat.get("emu", {})
interp = emu.get("interp_insns", {})
ee_interp = interp.get("ee", compat.get("interp_insns", 0))
iop_interp = interp.get("iop", 0)
unimpl = compat.get("unimplemented", [])
fatal = compat.get("fatal", "")
result = compat.get("result", "")
frames = compat.get("frames", 0)
sif_cmds = emu.get("sif_cmds", 0)
sif_rpc = emu.get("sif_rpc", 0)
ipu_cmds = emu.get("ipu_cmds", 0)

print(f"=== {label} ===")
print(f"  frames={frames} result={result} unimplemented={unimpl} fatal={fatal!r}")
print(f"  interp_ee={ee_interp} interp_iop={iop_interp} sif_cmds={sif_cmds} sif_rpc={sif_rpc} ipu_cmds={ipu_cmds}")
if note:
    print(f"  note: {note}")

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

shots = sorted(glob.glob(os.path.join(d, "shot_*.ppm")))
for p in shots:
    print(f"  {os.path.basename(p)}: sha256={sha256_file(p)}")

wav_path = os.path.join(d, "audio.wav")
if os.path.exists(wav_path):
    with wave.open(wav_path, "rb") as w:
        ch, sw, fr, nf = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        raw = w.readframes(nf)
        n = len(raw) // 2
        if n > 0:
            # Stride by 8 samples for fast RMS over long WAVs
            samples = struct.unpack(f"<{n}h", raw)
            sub = samples[::8]
            rms = math.sqrt(sum(x * x for x in sub) / len(sub))
            pk = max(abs(x) for x in sub)
        else:
            rms, pk = 0.0, 0
    print(f"  audio.wav: sha256={sha256_file(wav_path)} ({nf/max(fr,1):.1f}s {fr}Hz {ch}ch rms={rms:.1f} peak={pk})")

assert result == "frames", f"{label}: unexpected compat result {result!r}"
assert unimpl == [], f"{label}: unimplemented calls {unimpl}"
assert fatal == "", f"{label}: fatal error {fatal!r}"
assert frames >= min_frames, f"{label}: only {frames} frames (expected >= {min_frames})"
assert len(shots) > 0, f"{label}: no screenshots produced"
if want_score:
    names = {0x189338: "score", 0x18931c: "rank_level", 0x1896d8: "saved score", 0x189700: "disp_level"}
    for vb, a, v in peeks:
        print(f"  peek vblank {vb}: {names.get(a, hex(a))} = {v}")
    scores = [v for vb, a, v in peeks if a in (0x189338, 0x1896d8)]
    assert len(scores) == 3, f"{label}: expected 3 score peeks, got {peeks}"
    assert all(v == int(want_score) for v in scores), f"{label}: score {scores}, expected {want_score}"
    print(f"  score: {scores[0]} (expected {want_score})")
PY
}

# ------------------------------------------------------------------------------
# Part 1: stage (boot -> menus -> Stage 1 full playthrough -> clear/results)
# ------------------------------------------------------------------------------
run_stage() {
	local dir="$OUTDIR_ABS/stage"
	mkdir -p "$dir"
	rm -f "$dir"/shot_*.ppm "$dir"/audio.wav "$dir"/run.log

	# Menu navigation + Stage 1 Single Play rhythm chart (68 notes across Lessons 1-4,
	# derived from Stage 1's timing table at 108.0 BPM, tick-0 at vblank 5547).
	# Score check (PS_PEEK, port/src/devpoke.odin): the running score is
	# global_data.global_ply[0].score, RAM 0x00189338 (global_data 0x189300,
	# found from GlobalTimeJob 0x11bdb8); at the results step the game copies
	# it to game_status.scoreG[0], 0x001896d8 (game_status 0x189638, from
	# clearStageCheck 0x11bd30), and sets game_status.disp_level, 0x00189700
	# (1 = Good), which the save screen writes to the card. The rank on screen
	# is global_ply[0].rank_level, 0x0018931c. Peeked at vblank 15500 (stage
	# end) and 16690 (save screen); the check wants both scores equal to
	# GOLDEN_STAGE_SCORE. (0x01c53b34 is the bonus game's count, 0 here.)
	local presses=(
		"Start@750"          # skip attract intro to Title screen
		"Start@1050"         # dismiss Title "PRESS START"
		"Start@1300"         # confirm New Game / enter City Hall
		"Cross@1650"         # dismiss City Hall intro
		"Right@2200+15"      # walk right on map to Stage 1
		"Cross@2300"         # open Stage 1 mode menu
		"Cross@3500"         # select Single Play
		"Start@4300"         # skip Stage 1 opening cutscene into practice
		"Start@4600"         # skip practice intro
		"Start@4900"         # exit practice into Stage 1 intro
		"Start@5400"         # skip Stage 1 pre-song cutscene into gameplay
		# Lesson 1 (8 single-button prompts)
		"Triangle@6879+2"    # Lesson 1, line 1 (note 1/1)
		"Circle@7145+2"      # Lesson 1, line 2 (note 1/1)
		"Cross@7412+2"       # Lesson 1, line 3 (note 1/1)
		"Square@7678+2"      # Lesson 1, line 4 (note 1/1)
		"Triangle@7945+2"    # Lesson 1, line 5 (note 1/1)
		"Circle@8211+2"      # Lesson 1, line 6 (note 1/1)
		"Cross@8477+2"       # Lesson 1, line 7 (note 1/1)
		"Square@8744+2"      # Lesson 1, line 8 (note 1/1)
		# Lesson 2 (8 two-button prompts)
		"Triangle@9543+2"    # Lesson 2, line 1 (note 1/2)
		"Circle@9576+2"      # Lesson 2, line 1 (note 2/2)
		"Circle@9809+2"      # Lesson 2, line 2 (note 1/2)
		"Cross@9843+2"       # Lesson 2, line 2 (note 2/2)
		"Cross@10076+2"      # Lesson 2, line 3 (note 1/2)
		"Square@10109+2"     # Lesson 2, line 3 (note 2/2)
		"Square@10342+2"     # Lesson 2, line 4 (note 1/2)
		"Triangle@10376+2"   # Lesson 2, line 4 (note 2/2)
		"Triangle@10609+2"   # Lesson 2, line 5 (note 1/2)
		"Cross@10642+2"      # Lesson 2, line 5 (note 2/2)
		"Cross@10875+2"      # Lesson 2, line 6 (note 1/2)
		"Triangle@10908+2"   # Lesson 2, line 6 (note 2/2)
		"Circle@11141+2"     # Lesson 2, line 7 (note 1/2)
		"Square@11175+2"     # Lesson 2, line 7 (note 2/2)
		"Square@11408+2"     # Lesson 2, line 8 (note 1/2)
		"Circle@11441+2"     # Lesson 2, line 8 (note 2/2)
		# Lesson 3 (8 three-button prompts)
		"Triangle@12207+2"   # Lesson 3, line 1 (note 1/3)
		"Triangle@12224+2"   # Lesson 3, line 1 (note 2/3)
		"Circle@12240+2"     # Lesson 3, line 1 (note 3/3)
		"Circle@12473+2"     # Lesson 3, line 2 (note 1/3)
		"Circle@12490+2"     # Lesson 3, line 2 (note 2/3)
		"Cross@12507+2"      # Lesson 3, line 2 (note 3/3)
		"Cross@12740+2"      # Lesson 3, line 3 (note 1/3)
		"Cross@12756+2"      # Lesson 3, line 3 (note 2/3)
		"Square@12773+2"     # Lesson 3, line 3 (note 3/3)
		"Square@12990+2"     # Lesson 3, line 4 (note 1/3)
		"Square@13006+2"     # Lesson 3, line 4 (note 2/3)
		"Triangle@13040+2"   # Lesson 3, line 4 (note 3/3)
		"Triangle@13206+2"   # Lesson 3, line 5 (note 1/3)
		"Triangle@13223+2"   # Lesson 3, line 5 (note 2/3)
		"Cross@13239+2"      # Lesson 3, line 5 (note 3/3)
		"Circle@13339+2"     # Lesson 3, line 6 (note 1/3)
		"Circle@13356+2"     # Lesson 3, line 6 (note 2/3)
		"Square@13372+2"     # Lesson 3, line 6 (note 3/3)
		"Triangle@13472+2"   # Lesson 3, line 7 (note 1/3)
		"Triangle@13489+2"   # Lesson 3, line 7 (note 2/3)
		"Cross@13506+2"      # Lesson 3, line 7 (note 3/3)
		"Square@13606+2"     # Lesson 3, line 8 (note 1/3)
		"Square@13622+2"     # Lesson 3, line 8 (note 2/3)
		"Circle@13639+2"     # Lesson 3, line 8 (note 3/3)
		# Lesson 4 (4 finale combination prompts)
		"Triangle@14338+2"   # Lesson 4, line 1 (note 1/6)
		"Triangle@14355+2"   # Lesson 4, line 1 (note 2/6)
		"Circle@14372+2"     # Lesson 4, line 1 (note 3/6)
		"Circle@14405+2"     # Lesson 4, line 1 (note 4/6)
		"Circle@14421+2"     # Lesson 4, line 1 (note 5/6)
		"Cross@14438+2"      # Lesson 4, line 1 (note 6/6)
		"Cross@14605+2"      # Lesson 4, line 2 (note 1/5)
		"Square@14638+2"     # Lesson 4, line 2 (note 2/5)
		"Square@14671+2"     # Lesson 4, line 2 (note 3/5)
		"Square@14688+2"     # Lesson 4, line 2 (note 4/5)
		"Triangle@14704+2"   # Lesson 4, line 2 (note 5/5)
		"Triangle@14871+2"   # Lesson 4, line 3 (note 1/4)
		"Square@14904+2"     # Lesson 4, line 3 (note 2/4)
		"Square@14938+2"     # Lesson 4, line 3 (note 3/4)
		"Cross@14971+2"      # Lesson 4, line 3 (note 4/4)
		"Cross@15137+2"      # Lesson 4, line 4 (note 1/5)
		"Cross@15154+2"      # Lesson 4, line 4 (note 2/5)
		"Circle@15171+2"     # Lesson 4, line 4 (note 3/5)
		"Circle@15204+2"     # Lesson 4, line 4 (note 4/5)
		"Triangle@15237+2"   # Lesson 4, line 4 (note 5/5)
	)
	local press_str
	press_str="$(join_press "${presses[@]}")"

	echo "==> [stage] Running 16700-frame Stage 1 playthrough into $dir ..."
	(
		cd "$dir"
		PS_DISC="$DISC_HOST" \
		PS_HEADLESS=1 \
		PS_MUTE=1 \
		PS_SCALE="$SCALE" \
		PS_COMPAT=1 \
		PS_COMPAT_PROBE=0 \
		PS_FRAMES=16700 \
		PS_WAV="audio.wav" \
		PS_PRESS="$press_str" \
		PS_SHOT="7200,10000,12500,15500,16500" \
		PS_PEEK="0x189338@15500,0x18931c@15500,0x189338@16690,0x1896d8@16690,0x189700@16690" \
		"$BIN" >"run.log" 2>&1
	)
	summarize_run "stage" "$dir" 16700 "Stage 1 score from RAM by PS_PEEK (global_ply[0].score 0x189338 at stage end and save screen, game_status.scoreG[0] 0x1896d8 at the save screen), expected ${GOLDEN_STAGE_SCORE:-174}; stage end on shot_15500.ppm (rank shown, not the score), results/save screen on shot_16500.ppm" "${GOLDEN_STAGE_SCORE:-174}"
}

# ------------------------------------------------------------------------------
# Part 2: movie (title idle -> full opening movie playback -> return to title)
# ------------------------------------------------------------------------------
run_movie() {
	local dir="$OUTDIR_ABS/movie"
	mkdir -p "$dir"
	rm -f "$dir"/shot_*.ppm "$dir"/audio.wav "$dir"/run.log

	local presses=(
		"Start@750" # skip attract intro to Title screen and wait idle for the movie
	)
	local press_str
	press_str="$(join_press "${presses[@]}")"

	local frames shots poke_arg=()
	if [ "$NO_POKE" = "1" ]; then
		# Full 8 idle timeout cycles before the movie (~32000 start, ~48000 end).
		frames=49000
		shots="31500,35000,40000,45000,48500"
		echo "==> [movie] Running ${frames}-frame title-idle movie test (no PS_POKE) into $dir ..."
	else
		# PS_POKE=0x380018=1 shortens title idle wait from 8 cycles to 1 (movie starts ~5094, ends ~20780).
		frames=21000
		shots="5000,7500,11500,16000,20500,20900"
		poke_arg=(PS_POKE="0x380018=1")
		echo "==> [movie] Running ${frames}-frame title-idle movie test (PS_POKE=0x380018=1) into $dir ..."
	fi

	(
		cd "$dir"
		env \
			PS_DISC="$DISC_HOST" \
			PS_HEADLESS=1 \
			PS_MUTE=1 \
			PS_SCALE="$SCALE" \
			PS_COMPAT=1 \
			PS_COMPAT_PROBE=0 \
			PS_FRAMES="$frames" \
			PS_WAV="audio.wav" \
			PS_PRESS="$press_str" \
			PS_SHOT="$shots" \
			"${poke_arg[@]}" \
			"$BIN" >"run.log" 2>&1
	)
	summarize_run "movie" "$dir" "$frames" "PS_COMPAT_PROBE=0; movie playback logged in run.log"
}

# ------------------------------------------------------------------------------
# Part 3: card (save to a fresh memory card copy, then load it in a second run)
# ------------------------------------------------------------------------------
run_card() {
	local base="$OUTDIR_ABS/card"
	local mc_dir="$base/mc"
	local save_dir="$base/save"
	local load_dir="$base/load"
	rm -rf "$mc_dir"
	mkdir -p "$mc_dir" "$save_dir" "$load_dir"
	rm -f "$save_dir"/shot_*.ppm "$save_dir"/audio.wav "$save_dir"/run.log
	rm -f "$load_dir"/shot_*.ppm "$load_dir"/audio.wav "$load_dir"/run.log
	local mc_host
	mc_host="$(host_path "$mc_dir")"

	local save_presses=(
		"Start@750"      # skip attract intro to Title screen
		"Start@1050"     # dismiss Title "PRESS START"
		"Start@1300"     # confirm New Game / enter City Hall
		"Cross@1650"     # talk to Load/Save desk
		"Cross@2150"     # open Load/Save menu (defaults to Save on empty card)
		"Cross@2400"     # select empty slot
		"Cross@2600"     # enter name entry
		"Right@2700+3"   # accept name char 1 ('A')
		"Right@2720+3"   # accept name char 2 ('A')
		"Right@2740+3"   # accept name char 3 ('A')
		"Right@2760+3"   # accept name char 4 ('A')
		"Right@2780+3"   # accept name char 5 ('A')
		"Right@2800+3"   # accept name char 6 ('A')
		"Right@2820+3"   # accept name char 7 ('A')
		"Right@2840+3"   # accept name char 8 ('A')
		"Cross@2900"     # confirm save -> "Save completed." at vblank 3000
	)
	local save_str
	save_str="$(join_press "${save_presses[@]}")"

	echo "==> [card/save] Running 3100-frame save to fresh PS_MC=$mc_dir ..."
	(
		cd "$save_dir"
		PS_DISC="$DISC_HOST" \
		PS_MC="$mc_host" \
		PS_HEADLESS=1 \
		PS_MUTE=1 \
		PS_SCALE="$SCALE" \
		PS_COMPAT=1 \
		PS_COMPAT_PROBE=0 \
		PS_FRAMES=3100 \
		PS_WAV="audio.wav" \
		PS_PRESS="$save_str" \
		PS_SHOT="2950,3000" \
		"$BIN" >"run.log" 2>&1
	)
	if [ ! -d "$mc_dir/memcard0/BASCUS-97167LOG000" ]; then
		echo "FAIL [card/save]: expected save directory $mc_dir/memcard0/BASCUS-97167LOG000 not created" >&2
		exit 1
	fi
	summarize_run "card/save" "$save_dir" 3100 "shot_3000.ppm shows 'Save completed.'; card copy at $mc_dir"

	local load_presses=(
		"Start@750"      # skip attract intro to Title screen
		"Start@1050"     # dismiss Title "PRESS START"
		"Start@1300"     # confirm New Game / enter City Hall
		"Cross@1650"     # talk to Load/Save desk
		"Cross@2150"     # open Load/Save menu (defaults to Load when save exists)
		"Cross@2400"     # select saved file
		"Cross@2600"     # confirm "Load file from MEMORY CARD(PS2)?" YES
		"Cross@2800"     # confirm load -> "Load completed." at vblank 3000
		"Cross@3000"     # dismiss "Load completed." -> return to City Hall
	)
	local load_str
	load_str="$(join_press "${load_presses[@]}")"

	echo "==> [card/load] Running 3150-frame load from PS_MC=$mc_dir ..."
	(
		cd "$load_dir"
		PS_DISC="$DISC_HOST" \
		PS_MC="$mc_host" \
		PS_HEADLESS=1 \
		PS_MUTE=1 \
		PS_SCALE="$SCALE" \
		PS_COMPAT=1 \
		PS_COMPAT_PROBE=0 \
		PS_FRAMES=3150 \
		PS_WAV="audio.wav" \
		PS_PRESS="$load_str" \
		PS_SHOT="2750,3000,3100" \
		"$BIN" >"run.log" 2>&1
	)
	summarize_run "card/load" "$load_dir" 3150 "shot_3000.ppm shows 'Load completed.'; shot_3100.ppm returns to City Hall"
}

case "$PART" in
	stage) run_stage ;;
	movie) run_movie ;;
	card)  run_card ;;
	all)
		run_stage
		run_movie
		run_card
		;;
esac

echo "PASS: golden run ($PART) completed in $OUTDIR_ABS"
