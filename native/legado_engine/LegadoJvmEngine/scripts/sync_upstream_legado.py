#!/usr/bin/env python3
from __future__ import annotations
"""
Sync & drift-verification tool for upstream Legado Kotlin/Java core sources
(upstream Legado checkout -> `LegadoJvmEngine/src/legado-core/`).

Clean Architecture v3 rules:
  - ZERO hand-translation of Kotlin to Java.
  - ZERO RSS / Glide / Room / LocalBook / Bookmark files imported.
  - 29 `// LEAFLOW-SEAM` files are explicitly protected from clobbering during sync.
  - 15 Room/Parcelize/ExploreAdapter mechanically-stripped entity/pipeline files are tracked separately.
  - All other 120 upstream files are verified byte-for-byte verbatim against upstream Legado.

Usage:
    python3 LegadoJvmEngine/scripts/sync_upstream_legado.py --legado-root /path/to/legado --check
    LEGADO_ROOT=/path/to/legado python3 LegadoJvmEngine/scripts/sync_upstream_legado.py
"""
import argparse
import os
import shutil
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
LEGADO_ROOT = os.environ.get("LEGADO_ROOT", "")
CORE_ROOT = os.path.join(ROOT, "LegadoJvmEngine", "src", "legado-core")
CORE_KT = os.path.join(CORE_ROOT, "kotlin")
CORE_JAVA = os.path.join(CORE_ROOT, "java")

RHINO_DIR = ""
APP_SRC = ""

# Mechanically-stripped Room/Parcelize entity DTOs & 1-line WebBook ExploreAdapter import remap
MECHANICALLY_STRIPPED = {
    "io/legado/app/model/webBook/WebBook.kt",
    "io/legado/app/data/entities/BookChapter.kt",
    "io/legado/app/data/entities/BookSource.kt",
    "io/legado/app/data/entities/BookSourcePart.kt",
    "io/legado/app/data/entities/Cache.kt",
    "io/legado/app/data/entities/Cookie.kt",
    "io/legado/app/data/entities/HttpTTS.kt",
    "io/legado/app/data/entities/ReplaceRule.kt",
    "io/legado/app/data/entities/SearchBook.kt",
    "io/legado/app/data/entities/rule/BookInfoRule.kt",
    "io/legado/app/data/entities/rule/ContentRule.kt",
    "io/legado/app/data/entities/rule/ExploreRule.kt",
    "io/legado/app/data/entities/rule/ReviewRule.kt",
    "io/legado/app/data/entities/rule/SearchRule.kt",
    "io/legado/app/data/entities/rule/TocRule.kt",
}


def find_upstream_source(rel: str) -> str | None:
    for base in (RHINO_DIR, APP_SRC):
        cand = os.path.join(base, rel)
        if os.path.isfile(cand):
            return cand
    return None


def iter_core_files():
    for lang_dir in ("java", "kotlin"):
        base = os.path.join(CORE_ROOT, lang_dir)
        if not os.path.isdir(base):
            continue
        for dp, _, fns in os.walk(base):
            for fn in sorted(fns):
                if fn.endswith((".kt", ".java")):
                    full = os.path.join(dp, fn)
                    rel = os.path.relpath(full, base).replace("\\", "/")
                    yield full, rel


def run_check() -> int:
    if not os.path.isdir(LEGADO_ROOT):
        print(f"ERROR: Upstream reference repo not found at {LEGADO_ROOT}", file=sys.stderr)
        return 1

    verbatim_ok = 0
    seam_count = 0
    stripped_count = 0
    errors: list[str] = []

    for full, rel in iter_core_files():
        up = find_upstream_source(rel)
        if up is None:
            errors.append(f"[ORPHAN] {rel} has no upstream file in {LEGADO_ROOT}")
            continue
        with open(full, "rb") as f1, open(up, "rb") as f2:
            local_bytes = f1.read()
            up_bytes = f2.read()

        if b"LEAFLOW-SEAM" in local_bytes:
            seam_count += 1
        elif rel in MECHANICALLY_STRIPPED:
            stripped_count += 1
        elif local_bytes == up_bytes:
            verbatim_ok += 1
        else:
            errors.append(f"[UNDECLARED DRIFT] {rel} differs from upstream without LEAFLOW-SEAM or MECHANICALLY_STRIPPED classification")

    if errors:
        print(f"UPSTREAM SYNC CHECK FAILED ({len(errors)} issue(s)):")
        for e in errors:
            print("  -", e)
        return 1

    total = verbatim_ok + seam_count + stripped_count
    print(
        f"OK: Verified {total} legado-core files against upstream "
        f"({verbatim_ok} byte-for-byte verbatim, {stripped_count} mechanically stripped, {seam_count} LEAFLOW-SEAM protected)."
    )
    return 0


def run_sync() -> int:
    if not os.path.isdir(LEGADO_ROOT):
        print(f"ERROR: Upstream reference repo not found at {LEGADO_ROOT}", file=sys.stderr)
        return 1

    updated = 0
    skipped_seam = 0
    skipped_stripped = 0
    missing: list[str] = []

    for full, rel in iter_core_files():
        up = find_upstream_source(rel)
        if up is None:
            missing.append(rel)
            continue
        with open(full, "rb") as f:
            local_bytes = f.read()
        if b"LEAFLOW-SEAM" in local_bytes:
            skipped_seam += 1
            continue
        if rel in MECHANICALLY_STRIPPED:
            skipped_stripped += 1
            continue
        shutil.copy2(up, full)
        updated += 1

    if missing:
        print(f"ERROR: Missing upstream files: {missing}", file=sys.stderr)
        return 1

    # Sync upstream app/src/main/assets/{defaultData,18PlusList.txt} into JAR resources/assets/
    assets_src = os.path.join(LEGADO_ROOT, "app", "src", "main", "assets")
    assets_dst = os.path.join(ROOT, "LegadoJvmEngine", "src", "main", "resources", "assets")
    if os.path.isdir(assets_src):
        if os.path.exists(assets_dst):
            shutil.rmtree(assets_dst)
        os.makedirs(assets_dst, exist_ok=True)
        for item in ("defaultData", "18PlusList.txt"):
            s = os.path.join(assets_src, item)
            d = os.path.join(assets_dst, item)
            if os.path.isdir(s):
                shutil.copytree(s, d)
            elif os.path.isfile(s):
                shutil.copy2(s, d)

    print(
        f"Synced {updated} verbatim upstream Legado files + assets into LegadoJvmEngine/src/legado-core/ "
        f"(preserved {seam_label(skipped_seam)} seams, {skipped_stripped} mechanically stripped)."
    )
    return 0


def seam_label(n: int) -> str:
    return f"{n} LEAFLOW-SEAM"


def main() -> int:
    global LEGADO_ROOT, RHINO_DIR, APP_SRC
    parser = argparse.ArgumentParser(description="Sync or verify LegadoJvmEngine/src/legado-core against upstream Legado")
    parser.add_argument("--check", action="store_true", help="Verify verbatim/seam integrity without modifying files")
    parser.add_argument(
        "--legado-root",
        default=os.environ.get("LEGADO_ROOT", ""),
        help="Path to a local checkout of upstream gedoor/legado (or set LEGADO_ROOT env var)",
    )
    args = parser.parse_args()
    if not args.legado_root or not os.path.isdir(args.legado_root):
        print("ERROR: Please provide a valid upstream Legado checkout via --legado-root or LEGADO_ROOT.", file=sys.stderr)
        return 2
    LEGADO_ROOT = os.path.abspath(args.legado_root)
    RHINO_DIR = os.path.join(LEGADO_ROOT, "modules", "rhino", "src", "main", "java")
    APP_SRC = os.path.join(LEGADO_ROOT, "app", "src", "main", "java")
    return run_check() if args.check else run_sync()


if __name__ == "__main__":
    sys.exit(main())
