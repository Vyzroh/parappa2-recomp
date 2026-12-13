#!/usr/bin/env bash
# Recompile PaRappa the Rapper 2 (SCUS_971.67) from the user's PS2 ISO and build build/PaRappa2.exe.
#
# Usage:
#   ./setup.sh                  # recompile (if needed) and build build/PaRappa2.exe
#   ./setup.sh rec              # recompile only into port/src/rec
#   ./setup.sh clean            # clean generated code and build artifacts
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

PS_RECOMP="${PS_RECOMP:-.deps/ps-recomp}"
ODIN="${ODIN:-.tools/odin/dist/odin.exe}"
if [ ! -x "$ODIN" ] && command -v odin >/dev/null 2>&1; then
	ODIN="$(command -v odin)"
fi

if [ ! -x "$ODIN" ]; then
	echo "error: Odin compiler not found at $ODIN (and not in PATH)." >&2
	exit 1
fi

if [ "${1:-}" = "clean" ]; then
	rm -rf port/src/rec build/recomp.exe build/recomp.tsv build/PaRappa2.exe build/SDL2.dll
	echo "cleaned generated files."
	exit 0
fi

# Ensure ps-recomp checkout exists at pinned commit
PS_RECOMP_COMMIT="f2b19bfe247f2da5611dd342209f8622df1d9ab1"
if [ ! -d "$PS_RECOMP/.git" ]; then
	mkdir -p "$PS_RECOMP"
	git -C "$PS_RECOMP" init -q
	git -C "$PS_RECOMP" remote add origin https://github.com/plaught-armor/ps-recomp.git
	git -C "$PS_RECOMP" fetch --depth 1 origin "$PS_RECOMP_COMMIT"
	git -C "$PS_RECOMP" checkout -q FETCH_HEAD
fi

# Apply port patches if not already applied
if [ -f patches/ps-recomp-parappa2.patch ]; then
	if git -C "$PS_RECOMP" apply --check "$ROOT/patches/ps-recomp-parappa2.patch" 2>/dev/null; then
		echo "==> Applying patches/ps-recomp-parappa2.patch to $PS_RECOMP"
		git -C "$PS_RECOMP" apply "$ROOT/patches/ps-recomp-parappa2.patch"
	fi
fi

# Locate ISO image
ISO="${PS_DISC:-}"
if [ -z "$ISO" ] && [ -f local.tsv ]; then
	ISO="$(awk -F '\t' '$1 == "image" { print $2 }' local.tsv | tr -d '\r')"
fi
if [ -z "$ISO" ] && [ -f "PaRappa the Rapper 2 (USA) (En,Ja).iso" ]; then
	ISO="PaRappa the Rapper 2 (USA) (En,Ja).iso"
fi
if [ -z "$ISO" ]; then
	ISO="$(find . -maxdepth 1 -iname '*.iso' -print -quit | sed 's|^\./||')"
fi
if [ -z "$ISO" ] || [ ! -f "$ISO" ]; then
	echo "error: no PaRappa the Rapper 2 PS2 ISO found in $ROOT (or via PS_DISC / local.tsv)." >&2
	exit 1
fi

mkdir -p build .local/cards

echo "==> Building static recompiler (build/recomp.exe)"
"$ODIN" build "$PS_RECOMP/recomp" -collection:ps="$PS_RECOMP" -o:speed -out:build/recomp.exe

{
	cat tools/recomp.tsv
	printf 'disc\t%s\n' "$ISO"
} > build/recomp.tsv

echo "==> Statically recompiling SCUS_971.67 from '$ISO' -> port/src/rec/"
./build/recomp.exe build/recomp.tsv

if [ "${1:-}" = "rec" ]; then
	du -sh port/src/rec
	exit 0
fi

COMMIT="$(git -C "$PS_RECOMP" rev-parse HEAD)"
echo "==> Building native PC port (build/PaRappa2.exe)"
"$ODIN" build port/src -collection:ps="$PS_RECOMP" -define:COMMIT="$COMMIT" -use-separate-modules -o:speed -out:build/PaRappa2.exe

SDL_DLL="$(dirname "$ODIN")/vendor/sdl2/SDL2.dll"
if [ -f "$SDL_DLL" ]; then
	cp -f "$SDL_DLL" build/SDL2.dll
fi

echo "==> Build complete: build/PaRappa2.exe"
