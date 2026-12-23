#!/usr/bin/env python3
"""Stage-only rebuild: split the Oran Park visual chunks per LOD (scripts/assets/oranpark_lodsplit.py).

    python3 tools/split_oran_park_lods.py                  # every chunk, all cores, skips up-to-date ones
    python3 tools/split_oran_park_lods.py --chunks 7,7,9,9 --jobs 4 --force

Reads  assets_cache/oran_park/map_data/chunks/visual/chunk_XX_YY.glb
Writes assets_cache/oran_park/map_data/chunks/visual_lod/chunk_XX_YY_lod{0,1,2}.glb  (+ lod_split_index.json)
Then:  tools/install_oran_park.sh --link game/assets   (a linked install already sees the new directory)
       godot --headless --path game --import
tools/build_oran_park_chunks.py runs this stage after the buildings (--lod-split, default on).
"""
import argparse
import sys
from pathlib import Path

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent / "scripts" / "assets"))
import oranpark  # noqa: E402
import oranpark_lodsplit  # noqa: E402


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path)
    ap.add_argument("--chunks", help="x0,z0,x1,z1 inclusive, several joined with ';' (default: all)")
    ap.add_argument("--jobs", type=int, default=0, help="processes (default: all cores)")
    ap.add_argument("--force", action="store_true")
    a = ap.parse_args(argv)
    cfg = oranpark.Config(a.config)
    try:
        chunks = cfg.parse_chunks(a.chunks) if a.chunks else None
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    if not (cfg.map_dir / "chunks" / "visual").is_dir():
        print("error: no chunks/visual directory: run tools/build_oran_park_chunks.py first", file=sys.stderr)
        return 1
    oranpark_lodsplit.run(cfg, chunks, jobs=a.jobs, force=a.force)
    return 0


if __name__ == "__main__":
    sys.exit(main())
