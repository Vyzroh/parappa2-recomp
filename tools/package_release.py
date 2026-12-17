#!/usr/bin/env python3
"""Package a clean, zero-game-data RecompLauncher release archive.

Produces:
    dist/PaRappa2Recomp-v<version>-Windows-x64.zip   (Windows)
    dist/PaRappa2Recomp-v<version>-Linux-x64.tar.xz  (Linux)
    dist/PaRappa2Recomp-v<version>-macOS-arm64.tar.xz (macOS)

Every archive places `recomplauncher.json` at the top level alongside the
zero-game-data portable binaries (`PaRappa2Runner`, `PaRappa2Prepare`,
`SDL2.dll` on Windows) and `LICENSE`. Strictly excludes any disc image,
PS2 ELF/IRX, generated game code (`port/src/rec/`, `native.bin`, `iop.bin`),
or standalone `PaRappa2.exe` built with embedded game code.

The release is native only: `./setup.sh launcher` builds both programs with
-define:NATIVE_ONLY=true (no emulated GS, VU, DMA, GIF, IPU, IOP or
interpreter), and it needs no iop.bin. The packager refuses a runner that
still has the GS in it.

Usage:
    python tools/package_release.py --version 0.1.0
"""
from __future__ import annotations

import argparse
import hashlib
import json
import platform
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BUILD_DIR = REPO_ROOT / "build"
DIST_DIR = REPO_ROOT / "dist"
MANIFEST_PATH = REPO_ROOT / "recomplauncher.json"
SCHEMA_URLS = (
    "https://raw.githubusercontent.com/elripalda/RecompLauncher/main/docs/recomplauncher.schema.json",
    "https://recomplauncher.com/schema/recomplauncher.json",
)

FORBIDDEN_EXTS = {
    ".iso", ".bin", ".cue", ".img", ".chd", ".elf", ".irx",
    ".wp2", ".int", ".olm", ".xtr", ".pss", ".sav", ".mcd",
}
FORBIDDEN_NAMES = {
    "local.tsv",
    "config.ini",
    "native.bin",
    "iop.bin",
    "parappa2.exe",
    "parappa2",
}


def validate_manifest(skip_remote_schema: bool = False) -> None:
    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    if manifest.get("format") != 1:
        raise ValueError("recomplauncher.json must have format=1")
    if not skip_remote_schema:
        try:
            import jsonschema  # type: ignore
        except ImportError:
            print("  (Note: install `jsonschema` to run full JSON Schema validation)")
            return
        schema = None
        last_err: Exception | None = None
        for url in SCHEMA_URLS:
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "PaRappa2Recomp-Packager/1.0"})
                with urllib.request.urlopen(req, timeout=15) as resp:
                    schema = json.loads(resp.read().decode("utf-8"))
                break
            except Exception as exc:
                last_err = exc
        if schema is None:
            raise RuntimeError(f"Could not fetch RecompLauncher schema: {last_err}")
        jsonschema.validate(instance=manifest, schema=schema)
        print("  Schema check: PASS (against official recomplauncher.schema.json)")


# Text only the emulated GS path of the runtime compiles in (inside
# `when !core.NATIVE_ONLY`): a NATIVE_ONLY build must not contain it.
EMULATION_MARKERS = (
    b"gs: Vulkan renderer unavailable",
    b"ps2: no native code, interpreting everything",
)


def audit_native_only(path: Path) -> None:
    data = path.read_bytes()
    for marker in EMULATION_MARKERS:
        if marker in data:
            raise RuntimeError(
                f"{path.name} is not a NATIVE_ONLY build (it contains {marker.decode()!r}); "
                "run `./setup.sh launcher`, which builds the release native only."
            )
    print(f"  Native-only : PASS ({path.name}, no emulated GS or interpreter linked)")


def audit_archive_entries(entries: list[str]) -> None:
    if "recomplauncher.json" not in entries:
        raise RuntimeError("Archive is missing top-level recomplauncher.json")
    for entry in entries:
        p = Path(entry)
        parts_lower = [part.lower() for part in p.parts]
        if any(bad in parts_lower for bad in ("game", "recomp", "cards", ".local", "work", "rec")):
            raise RuntimeError(f"Forbidden directory in release archive: {entry}")
        if p.name.lower() in FORBIDDEN_NAMES:
            raise RuntimeError(f"Forbidden file in release archive: {entry}")
        if p.name.upper().startswith(("SCUS_", "SLUS_", "SLPS_", "SLPM_", "SCES_", "SLES_")):
            raise RuntimeError(f"Forbidden PS2 executable in release archive: {entry}")
        if p.suffix.lower() in FORBIDDEN_EXTS:
            raise RuntimeError(f"Forbidden game-data extension in release archive: {entry}")
    print(f"  Audit check : PASS ({len(entries)} files, zero game data)")


def collect_release_files() -> list[tuple[Path, str]]:
    is_win = platform.system() == "Windows"
    exe = ".exe" if is_win else ""
    files: list[tuple[Path, str]] = [
        (MANIFEST_PATH, "recomplauncher.json"),
        (REPO_ROOT / "LICENSE", "LICENSE"),
        (REPO_ROOT / "docs" / "release-readme.txt", "README.txt"),
    ]
    for name in (f"PaRappa2Runner{exe}", f"PaRappa2Prepare{exe}"):
        p = BUILD_DIR / name
        if not p.is_file():
            raise FileNotFoundError(
                f"Missing built binary: {p}. Run `./setup.sh launcher` first."
            )
        files.append((p, name))

    if is_win:
        sdl = BUILD_DIR / "SDL2.dll"
        if not sdl.is_file():
            raise FileNotFoundError(f"Missing SDL2.dll at {sdl}")
        files.append((sdl, "SDL2.dll"))
    elif platform.system() == "Darwin":
        for dylib in sorted(BUILD_DIR.glob("*.dylib")):
            if dylib.is_file():
                files.append((dylib, dylib.name))

    return files


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser(description="Package a clean RecompLauncher release archive.")
    ap.add_argument("--version", required=True, help="Release version (e.g. 0.1.0)")
    ap.add_argument("--skip-schema", action="store_true", help="Skip online JSON schema check")
    args = ap.parse_args()

    print("==> Validating recomplauncher.json")
    validate_manifest(skip_remote_schema=args.skip_schema)

    files = collect_release_files()
    for src, arc in files:
        if arc.startswith(("PaRappa2Runner", "PaRappa2Prepare")):
            audit_native_only(src)
    audit_archive_entries([arc for _, arc in files])

    DIST_DIR.mkdir(parents=True, exist_ok=True)
    ver = args.version.lstrip("v")
    sys_name = platform.system()
    arch = "arm64" if platform.machine().lower() in ("arm64", "aarch64") else "x64"

    if sys_name == "Windows":
        out_path = DIST_DIR / f"PaRappa2Recomp-v{ver}-Windows-{arch}.zip"
        with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
            for src, arc in files:
                zf.write(src, arc)
        with zipfile.ZipFile(out_path, "r") as zf:
            audit_archive_entries(zf.namelist())
    else:
        os_tag = "macOS" if sys_name == "Darwin" else "Linux"
        out_path = DIST_DIR / f"PaRappa2Recomp-v{ver}-{os_tag}-{arch}.tar.xz"
        with tarfile.open(out_path, "w:xz") as tf:
            for src, arc in files:
                tf.add(src, arcname=arc)
        with tarfile.open(out_path, "r:xz") as tf:
            audit_archive_entries(tf.getnames())

    print(f"\n==> Packaged: {out_path}")
    print(f"    Size    : {out_path.stat().st_size:,} bytes")
    print(f"    SHA-256 : {sha256_file(out_path)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
