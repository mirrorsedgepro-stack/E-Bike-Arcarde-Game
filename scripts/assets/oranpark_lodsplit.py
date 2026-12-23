"""Per-LOD split of the Oran Park visual chunks (docs/WORLD_STREAMING.md, docs/PERFORMANCE.md).

    chunks/visual/chunk_XX_YY.glb          lod0_* + lod1_* cells and the lod2 silhouette in ONE file
 -> chunks/visual_lod/chunk_XX_YY_lod0.glb  only the lod0_* nodes
    chunks/visual_lod/chunk_XX_YY_lod1.glb  only the lod1_* nodes
    chunks/visual_lod/chunk_XX_YY_lod2.glb  only the lod2 node (a few kB .. 100 kB)

Why: a FAR (skyline) chunk needs only lod2, but loading the combined scene creates and uploads every LOD0 /
LOD1 mesh of the chunk and then throws them away; and a FULL chunk gets LOD0 and LOD1 in two separately gated
upload steps instead of one. The runtime (game/world/chunk_streamer.gd) uses the split files when they exist
and falls back to the combined file per chunk.

A stage-only rebuild: it reads the finished combined .glb (no OSM, no DEM, no Blender), copies the selected
nodes' meshes / accessors / buffer views byte for byte and writes a new container, so the geometry is identical
by construction. Up to date = split files newer than their source. Chunks without a LOD get no file for it.
"""
from __future__ import annotations

import json
import os
import struct
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

LODS = ("lod0", "lod1", "lod2")
OUT_DIR = "visual_lod"


def read_glb(path: Path) -> tuple[dict, bytes]:
    b = path.read_bytes()
    magic, version, _length = struct.unpack_from("<III", b, 0)
    if magic != 0x46546C67 or version != 2:
        raise ValueError(f"{path}: not a glTF 2 binary")
    jlen, jtype = struct.unpack_from("<II", b, 12)
    if jtype != 0x4E4F534A:
        raise ValueError(f"{path}: first chunk is not JSON")
    doc = json.loads(b[20:20 + jlen])
    off = 20 + jlen
    blob = b""
    if off + 8 <= len(b):
        blen, btype = struct.unpack_from("<II", b, off)
        if btype == 0x004E4942:
            blob = b[off + 8:off + 8 + blen]
    return doc, blob


def write_glb(path: Path, doc: dict, blob: bytes) -> int:
    js = json.dumps(doc, separators=(",", ":")).encode()
    js += b" " * (-len(js) % 4)
    blob += b"\0" * (-len(blob) % 4)
    total = 12 + 8 + len(js) + (8 + len(blob) if blob else 0)
    tmp = path.with_suffix(path.suffix + ".tmp")
    with open(tmp, "wb") as f:
        f.write(struct.pack("<III", 0x46546C67, 2, total))
        f.write(struct.pack("<II", len(js), 0x4E4F534A))
        f.write(js)
        if blob:
            f.write(struct.pack("<II", len(blob), 0x004E4942))
            f.write(blob)
    os.replace(tmp, path)
    return total


def subset(doc: dict, blob: bytes, keep) -> tuple[dict, bytes] | None:
    """A document with only the scene's root nodes for which keep(name) is true (flat scenes, as the pipeline
    writes them). None when no node matches."""
    scene = doc["scenes"][doc.get("scene", 0)]
    picked = [i for i in scene["nodes"] if keep(doc["nodes"][i].get("name", ""))]
    if not picked:
        return None
    mesh_map: dict[int, int] = {}
    mat_map: dict[int, int] = {}
    acc_map: dict[int, int] = {}
    view_map: dict[int, int] = {}
    nodes, meshes, materials, accessors, views = [], [], [], [], []
    out = bytearray()

    def take_accessor(i: int) -> int:
        if i in acc_map:
            return acc_map[i]
        a = dict(doc["accessors"][i])
        vi = a.get("bufferView")
        if vi is not None:
            if vi not in view_map:
                v = dict(doc["bufferViews"][vi])
                start = v.get("byteOffset", 0)
                out.extend(b"\0" * (-len(out) % 4))
                v["byteOffset"] = len(out)
                v["buffer"] = 0
                out.extend(blob[start:start + v["byteLength"]])
                view_map[vi] = len(views)
                views.append(v)
            a["bufferView"] = view_map[vi]
        acc_map[i] = len(accessors)
        accessors.append(a)
        return acc_map[i]

    for ni in picked:
        n = dict(doc["nodes"][ni])
        if n.get("children"):
            raise ValueError("node hierarchy is not supported by the LOD split")
        mi = n.get("mesh")
        if mi is not None:
            if mi not in mesh_map:
                m = dict(doc["meshes"][mi])
                prims = []
                for p in m["primitives"]:
                    p = dict(p)
                    p["attributes"] = {k: take_accessor(v) for k, v in p["attributes"].items()}
                    if "indices" in p:
                        p["indices"] = take_accessor(p["indices"])
                    if "material" in p:
                        old = p["material"]
                        if old not in mat_map:
                            mat_map[old] = len(materials)
                            materials.append(doc["materials"][old])
                        p["material"] = mat_map[old]
                    prims.append(p)
                m["primitives"] = prims
                mesh_map[mi] = len(meshes)
                meshes.append(m)
            n["mesh"] = mesh_map[mi]
        nodes.append(n)
    new_scene = dict(scene)
    new_scene["nodes"] = list(range(len(nodes)))
    res = {"asset": doc["asset"], "scene": 0, "scenes": [new_scene], "nodes": nodes, "meshes": meshes,
           "accessors": accessors, "bufferViews": views, "buffers": [{"byteLength": len(out)}]}
    if materials:
        res["materials"] = materials
    for k in ("extensionsUsed", "extensionsRequired"):
        if k in doc:
            res[k] = doc[k]
    return res, bytes(out)


def split_file(src: Path, out_dir: Path, force: bool = False) -> dict:
    """Splits one combined chunk. Returns {"chunk", "skipped", "bytes": {lod: n}}."""
    stem = src.stem
    marker = out_dir / f"{stem}_lods.json"
    if not force and marker.is_file() and marker.stat().st_mtime >= src.stat().st_mtime:
        try:
            old = json.loads(marker.read_text())
            if all((out_dir / f"{stem}_{lod}.glb").is_file() for lod in old.get("bytes", {})):
                old["skipped"] = True
                return old
        except ValueError:
            pass
    doc, blob = read_glb(src)
    sizes = {}
    for lod in LODS:
        dst = out_dir / f"{stem}_{lod}.glb"
        part = subset(doc, blob, lambda name, lod=lod: name.startswith(lod))
        if part is None:
            dst.unlink(missing_ok=True)
            continue
        sizes[lod] = write_glb(dst, part[0], part[1])
    rec = {"chunk": stem, "source_bytes": src.stat().st_size, "bytes": sizes}
    marker.write_text(json.dumps(rec))
    rec["skipped"] = False
    return rec


def _job(args) -> dict:
    return split_file(Path(args[0]), Path(args[1]), args[2])


def run(cfg, chunks=None, jobs: int = 0, force: bool = False, quiet: bool = False) -> dict:
    """Splits the visual chunks of `chunks` ((cx, cz) keys; None = every file present)."""
    import time
    import oranpark
    vdir = cfg.map_dir / "chunks" / "visual"
    out_dir = cfg.map_dir / "chunks" / OUT_DIR
    out_dir.mkdir(parents=True, exist_ok=True)
    if chunks is None:
        files = sorted(vdir.glob("chunk_*.glb"))
    else:
        files = [vdir / f"{oranpark.stem(*ck)}.glb" for ck in chunks]
        files = [f for f in files if f.is_file()]
    jobs = jobs or os.cpu_count() or 1
    t0 = time.monotonic()
    work = [(str(f), str(out_dir), force) for f in files]
    if jobs == 1 or len(work) < 2:
        recs = [_job(w) for w in work]
    else:
        with ProcessPoolExecutor(max_workers=min(jobs, len(work))) as ex:
            recs = list(ex.map(_job, work, chunksize=4))
    done = [r for r in recs if not r["skipped"]]
    tot = {lod: sum(r["bytes"].get(lod, 0) for r in recs) for lod in LODS}
    summary = {"chunks": len(recs), "written": len(done), "seconds": round(time.monotonic() - t0, 2), "bytes": tot,
               "source_bytes": sum(r["source_bytes"] for r in recs), "jobs": jobs}
    (out_dir / "lod_split_index.json").write_text(json.dumps(summary, indent=1))
    if not quiet:
        mb = lambda n: f"{n / 1048576:.1f} MiB"
        print(f"[lod split] {summary['chunks']} chunk(s), {summary['written']} written in {summary['seconds']} s on "
              f"{jobs} processes: lod0 {mb(tot['lod0'])}, lod1 {mb(tot['lod1'])}, lod2 {mb(tot['lod2'])} "
              f"(combined files: {mb(summary['source_bytes'])})", flush=True)
    return summary
