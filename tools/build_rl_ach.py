#!/usr/bin/env python3
"""Build lib/RecompAchievements/sdk static library into build/rl_ach/.

Works on Windows (auto-detects Visual Studio 2022 vcvars64.bat), Linux, and macOS.
Outputs:
    Windows: build/rl_ach/rl_achievements.lib
    Unix:    build/rl_ach/librl_achievements.a
"""
from __future__ import annotations

import os
import platform
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SRC_DIR = REPO_ROOT / "lib" / "RecompAchievements" / "sdk"
BUILD_DIR = REPO_ROOT / "build" / "rl_ach"


def find_vcvars64() -> Path | None:
    vswhere = Path(r"C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe")
    if vswhere.is_file():
        try:
            inst = subprocess.check_output(
                [
                    str(vswhere),
                    "-latest",
                    "-products", "*",
                    "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
                    "-property", "installationPath",
                ],
                text=True,
                stderr=subprocess.DEVNULL,
            ).strip()
            if inst:
                cand = Path(inst) / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
                if cand.is_file():
                    return cand
        except Exception:
            pass
    for base in (
        Path(r"C:\Program Files\Microsoft Visual Studio"),
        Path(r"C:\Program Files (x86)\Microsoft Visual Studio"),
    ):
        if not base.is_dir():
            continue
        for cand in sorted(base.glob("*/*/VC/Auxiliary/Build/vcvars64.bat"), reverse=True):
            if cand.is_file():
                return cand
    return None


def main() -> int:
    if not (SRC_DIR / "CMakeLists.txt").is_file():
        print(f"error: {SRC_DIR}/CMakeLists.txt not found (run git submodule update --init)", file=sys.stderr)
        return 1

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    cmake_args = [
        "cmake",
        "-S", str(SRC_DIR),
        "-B", str(BUILD_DIR),
        "-DCMAKE_BUILD_TYPE=Release",
        "-DRL_ACH_TESTS=OFF",
        "-DRL_ACH_SAMPLES=OFF",
        "-DRL_ACH_RETROACHIEVEMENTS=OFF",
    ]
    if shutil.which("ninja"):
        cmake_args += ["-G", "Ninja"]

    if platform.system() == "Windows":
        vcvars = find_vcvars64()
        if not vcvars:
            print("error: Visual Studio vcvars64.bat not found", file=sys.stderr)
            return 1
        # Use a temporary batch file in build/rl_ach to avoid cmd.exe quoting quirks.
        gen = "Ninja" if shutil.which("ninja") else "NMake Makefiles"
        bat = BUILD_DIR / "_build.bat"
        bat.write_text(
            f'@echo off\r\n'
            f'call "{vcvars}" >nul || exit /b 1\r\n'
            f'cmake -S "{SRC_DIR}" -B "{BUILD_DIR}" -G "{gen}" '
            f'-DCMAKE_BUILD_TYPE=Release '
            f'-DCMAKE_POLICY_DEFAULT_CMP0091=NEW -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded '
            f'-DRL_ACH_TESTS=OFF -DRL_ACH_SAMPLES=OFF -DRL_ACH_RETROACHIEVEMENTS=OFF || exit /b 1\r\n'
            f'cmake --build "{BUILD_DIR}" --target rl_achievements || exit /b 1\r\n',
            encoding="utf-8",
        )
        r = subprocess.run(["cmd.exe", "/c", str(bat)], cwd=REPO_ROOT)
        if r.returncode != 0:
            return r.returncode
        out = BUILD_DIR / "rl_achievements.lib"
    else:
        r = subprocess.run(cmake_args, cwd=REPO_ROOT)
        if r.returncode != 0:
            return r.returncode
        r = subprocess.run(["cmake", "--build", str(BUILD_DIR), "--target", "rl_achievements"], cwd=REPO_ROOT)
        if r.returncode != 0:
            return r.returncode
        out = BUILD_DIR / "librl_achievements.a"

    if not out.is_file():
        print(f"error: expected library not produced: {out}", file=sys.stderr)
        return 1
    print(f"built {out} ({out.stat().st_size:,} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
