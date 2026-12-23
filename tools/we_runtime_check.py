#!/usr/bin/env python3
"""Render packaged scenes using the app's library, synthetic audio and a fixed timestep."""
import argparse
import json
import os
from collections import Counter
from pathlib import Path
import subprocess
import sys


def library_root():
    result = subprocess.run(["defaults", "read", "com.a55555.livewallpaper", "libraryRoot"],
                            capture_output=True, text=True)
    return Path(result.stdout.strip()) if result.stdout.strip() else Path.home() / "wallpaper"


def render(exe, folder, out, frames, size):
    png = out / (folder.name + ".png")
    env = dict(os.environ, WP_FORCE_AUDIO_OFF="1", WP_TEST_AUDIO="0.65", WP_FX_REPORT="1")
    proc = subprocess.run([str(exe), "-libraryRoot", str(folder.parent), "--warmrender",
                           folder.name, str(png), str(frames), str(size)],
                          env=env, capture_output=True, text=True, timeout=180)
    report = next((line[9:] for line in proc.stdout.splitlines() if line.startswith("FXREPORT ")), None)
    if proc.returncode or not report or not png.is_file() or not png.stat().st_size:
        raise ValueError(f"render failed ({proc.returncode}): {(proc.stderr or proc.stdout)[-400:]}")
    return json.loads(report)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=Path("/Applications/LiveWallpaper.app"))
    parser.add_argument("--library", type=Path, help="Library root, defaults to the configured folder")
    parser.add_argument("--out", type=Path, default=Path(".build/scene-check"))
    parser.add_argument("--baseline", type=Path, help="Compare with an earlier report.json")
    parser.add_argument("--frames", type=int, default=105)
    parser.add_argument("--size", type=int, default=640)
    parser.add_argument("ids", nargs="*", help="Optional subset of library folders")
    args = parser.parse_args()
    exe = args.app.resolve() / "Contents/MacOS/LiveWallpaper"
    root = (args.library or library_root()).resolve()
    folders = [root / name for name in args.ids] or sorted(p.parent for p in root.glob("*/scene.pkg"))
    if not (args.app / "Contents/Resources/ShaderCompiler/version").is_file():
        parser.error("App is missing the bundled shader compiler")
    if not folders or not exe.is_file() or args.frames < 1 or args.size < 2:
        parser.error("Check library, application, frame count and render size")
    baseline = json.loads(args.baseline.read_text()) if args.baseline else {}
    args.out.mkdir(parents=True, exist_ok=True)
    results = {}
    failed = 0
    for folder in folders:
        title = folder.name
        try:
            title = json.loads((folder / "project.json").read_text(encoding="utf-8-sig")).get("title", title)
            result = render(exe, folder, args.out, args.frames, args.size)
        except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
            result = dict(compiled=[], drawn=[], gaps=[], errors=[str(exc)])
        old = baseline.get(folder.name)
        if old:
            for gap in sorted(set(result["gaps"]) - set(old["gaps"])):
                result["errors"].append("new gap: " + gap)
            # Compiler indices are scene-local and can change when a scene is updated.
            before = Counter(k.split("/", 2)[-1] for k in old["drawn"])
            after = Counter(k.split("/", 2)[-1] for k in result["drawn"])
            for name, count in (before - after).items():
                result["errors"].append(f"{count} fewer runtime draws for {name}")
        results[folder.name] = dict(title=title, **result)
        if result["errors"]:
            failed += 1
        print(f"{title} | runtime draws {len(result['drawn'])}/{len(result['compiled'])} "
              f"| gaps {len(result['gaps'])} | errors {result['errors']}", flush=True)
    (args.out / "report.json").write_text(json.dumps(results, indent=2, ensure_ascii=False))
    return int(failed != 0)


if __name__ == "__main__":
    sys.exit(main())
