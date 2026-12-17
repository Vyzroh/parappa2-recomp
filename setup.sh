#!/usr/bin/env bash
# Build PaRappa the Rapper 2 (SCUS-97167) static PC port & RecompLauncher binaries.
#
# Usage:
#   ./setup.sh                  # dev build: recompile ISO -> build/PaRappa2.exe (the GS emulation is in it:
#                               #   PS_RENDER=gs/compare, the Software GS; for tests and comparison only)
#   ./setup.sh native           # standalone native-only build (the release's code): build/PaRappa2_native.exe
#   ./setup.sh launcher         # RecompLauncher release (zero game data, native only):
#                               #   PaRappa2Prepare + PaRappa2Runner, both -define:NATIVE_ONLY=true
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

case "$(uname -s)" in
	MINGW*|MSYS*|CYGWIN*) EXE=".exe"; IS_WIN=1 ;;
	*)                    EXE="";     IS_WIN=0 ;;
esac

if [ "${1:-}" = "clean" ]; then
	rm -rf port/src/rec build dist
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

mkdir -p build
COMMIT="$(git -C "$PS_RECOMP" rev-parse HEAD)"
if [ -z "${PORT_VERSION:-}" ]; then
	PORT_VERSION="$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
fi
PORT_VERSION="${PORT_VERSION:-0.1.0}"

PATCH_HASH="none"
if [ -f patches/ps-recomp-parappa2.patch ]; then
	if command -v sha256sum >/dev/null 2>&1; then
		PATCH_HASH="$(sha256sum patches/ps-recomp-parappa2.patch | awk '{print substr($1,1,16)}')"
	elif command -v shasum >/dev/null 2>&1; then
		PATCH_HASH="$(shasum -a 256 patches/ps-recomp-parappa2.patch | awk '{print substr($1,1,16)}')"
	elif command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1; then
		PY_BIN="$(command -v python3 || command -v python)"
		PATCH_HASH="$("$PY_BIN" -c 'import hashlib; print(hashlib.sha256(open("patches/ps-recomp-parappa2.patch","rb").read()).hexdigest()[:16])')"
	fi
fi

copy_sdl_dll() {
	if [ "$IS_WIN" = "1" ]; then
		local sdl_dll
		sdl_dll="$(dirname "$ODIN")/vendor/sdl2/SDL2.dll"
		if [ -f "$sdl_dll" ]; then
			cp -f "$sdl_dll" build/SDL2.dll
		fi
	elif [ "$(uname -s)" = "Darwin" ]; then
		local target="${1:-build/PaRappa2}"
		if command -v brew >/dev/null 2>&1; then
			local sdl_prefix mv_prefix vl_prefix
			sdl_prefix="$(brew --prefix sdl2 2>/dev/null || true)"
			if [ -n "$sdl_prefix" ] && [ -f "$sdl_prefix/lib/libSDL2-2.0.0.dylib" ]; then
				cp -f "$sdl_prefix/lib/libSDL2-2.0.0.dylib" build/libSDL2-2.0.0.dylib
				chmod 755 build/libSDL2-2.0.0.dylib
			fi
			vl_prefix="$(brew --prefix vulkan-loader 2>/dev/null || true)"
			if [ -n "$vl_prefix" ] && [ -f "$vl_prefix/lib/libvulkan.1.dylib" ]; then
				cp -f "$vl_prefix/lib/libvulkan.1.dylib" build/libvulkan.1.dylib
				chmod 755 build/libvulkan.1.dylib
			fi
			mv_prefix="$(brew --prefix molten-vk 2>/dev/null || true)"
			if [ -n "$mv_prefix" ] && [ -f "$mv_prefix/lib/libMoltenVK.dylib" ]; then
				cp -f "$mv_prefix/lib/libMoltenVK.dylib" build/libMoltenVK.dylib
				chmod 755 build/libMoltenVK.dylib
			fi
		fi
		if command -v install_name_tool >/dev/null 2>&1 && [ -f "$target" ]; then
			install_name_tool -add_rpath "@executable_path" "$target" 2>/dev/null || true
			for dylib in /opt/homebrew/opt/sdl2/lib/libSDL2-2.0.0.dylib /usr/local/opt/sdl2/lib/libSDL2-2.0.0.dylib; do
				install_name_tool -change "$dylib" "@rpath/libSDL2-2.0.0.dylib" "$target" 2>/dev/null || true
			done
		fi
	fi
}

if [ "${1:-}" = "launcher" ]; then
	RL_ACH_DEFINE=""
	if [ -f lib/RecompAchievements/sdk/CMakeLists.txt ]; then
		echo "==> Building RecompAchievements SDK (build/rl_ach/)"
		python3 tools/build_rl_ach.py || python tools/build_rl_ach.py
		RL_ACH_DEFINE="-define:RL_ACH=true"
	fi

	# The release is native only: no emulated GS, VU, DMA, GIF, IPU, IOP or
	# interpreter (core.NATIVE_ONLY). Easy Setup then makes native.bin alone.
	echo "==> Building RecompLauncher setup helper (build/PaRappa2Prepare${EXE}, NATIVE_ONLY)"
	"$ODIN" build prepare/src \
		-collection:ps="$PS_RECOMP" \
		-define:NATIVE_ONLY=true \
		-define:COMMIT="$COMMIT" \
		-define:PORT_VERSION="$PORT_VERSION" \
		-define:PATCH_HASH="$PATCH_HASH" \
		-o:speed \
		-out:"build/PaRappa2Prepare${EXE}"

	echo "==> Building RecompLauncher runner (build/PaRappa2Runner${EXE}, NATIVE_ONLY)"
	"$ODIN" build runner/src \
		-collection:ps="$PS_RECOMP" \
		-define:NATIVE_ONLY=true \
		-define:COMMIT="$COMMIT" \
		-define:PORT_VERSION="$PORT_VERSION" \
		${RL_ACH_DEFINE} \
		-use-separate-modules \
		-o:speed \
		-out:"build/PaRappa2Runner${EXE}"

	copy_sdl_dll "build/PaRappa2Runner${EXE}"
	echo "==> RecompLauncher build complete: build/PaRappa2Prepare${EXE}, build/PaRappa2Runner${EXE}"
	exit 0
fi

# Locate ISO image for standalone build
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

mkdir -p .local/cards

echo "==> Building static recompiler (build/recomp${EXE})"
"$ODIN" build "$PS_RECOMP/recomp" -collection:ps="$PS_RECOMP" -o:speed -out:"build/recomp${EXE}"

{
	cat tools/recomp.tsv
	printf 'disc\t%s\n' "$ISO"
} > build/recomp.tsv

echo "==> Statically recompiling SCUS_971.67 from '$ISO' -> port/src/rec/"
"./build/recomp${EXE}" build/recomp.tsv

# The disc's own sound modules (PS_SOUND=old, dev build only): the native-only
# build has no IOP to run them on.
if [ "${1:-}" != "native" ]; then
	echo "==> Recompiling the disc's sound modules (PS_SOUND=old only) -> build/iop.bin"
	"$ODIN" build iop/cli -collection:ps="$PS_RECOMP" -o:speed -out:"build/iopc${EXE}"
	"./build/iopc${EXE}" "$ISO" build/iop.bin
fi

if [ "${1:-}" = "rec" ]; then
	du -sh port/src/rec
	exit 0
fi

if [ "${1:-}" = "native" ]; then
	echo "==> Building standalone native-only PC port (build/PaRappa2_native${EXE})"
	"$ODIN" build port/src -collection:ps="$PS_RECOMP" -define:COMMIT="$COMMIT" -define:NATIVE_ONLY=true -use-separate-modules -o:speed -out:"build/PaRappa2_native${EXE}"
	copy_sdl_dll
	echo "==> Build complete: build/PaRappa2_native${EXE}"
	exit 0
fi

echo "==> Building dev PC port with the GS emulation (build/PaRappa2${EXE})"
"$ODIN" build port/src -collection:ps="$PS_RECOMP" -define:COMMIT="$COMMIT" -use-separate-modules -o:speed -out:"build/PaRappa2${EXE}"

copy_sdl_dll
echo "==> Build complete: build/PaRappa2${EXE}"
