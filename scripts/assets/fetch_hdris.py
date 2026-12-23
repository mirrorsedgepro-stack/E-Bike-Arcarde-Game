#!/usr/bin/env python3
"""Fetch the four Sydney lighting-state HDRIs from Poly Haven (CC0) and write a
Godot Environment (`<state>_env.tres`, Sky + PanoramaSkyMaterial) for each.

    fetch_hdris.py --dry-run
    fetch_hdris.py                      # 1K .exr -> game/assets/hdri
    fetch_hdris.py --res 2K --only night

1K (1024x512) is the default: as a sky behind a moving bike and as the source
of a 128 px radiance map it is enough, and it costs about 1.4 MiB of shared
memory as BC6H with mips (2K: 5.6 MiB). Use 2K for the garage / photo mode.
"""
from __future__ import annotations

import argparse
import sys
import urllib.parse
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
import godot_resources as gr  # noqa: E402
from common import FetchError, human, log, warn  # noqa: E402

MANIFEST = Path(__file__).resolve().parent / "hdri_manifest.json"


def resolve(asset_id: str, res: str, fmt: str, api: str) -> dict:
    data = common.http_json(f"{api}/files/{urllib.parse.quote(asset_id)}")
    try:
        f = data["hdri"][res.lower()][fmt]
    except (KeyError, TypeError) as e:
        raise FetchError(f"Poly Haven {asset_id}: no {res} .{fmt} HDRI (missing key {e})") from e
    return {"url": f["url"], "size": int(f["size"]), "md5": f.get("md5"), "name": f["url"].rsplit("/", 1)[-1]}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common.add_common_args(ap)
    ap.add_argument("--manifest", type=Path, default=MANIFEST)
    ap.add_argument("--res", choices=["1K", "2K"], default="1K")
    ap.add_argument("--format", choices=["exr", "hdr"], default="exr")
    ap.add_argument("--only", action="append", default=[], metavar="STATE")
    a = ap.parse_args(argv)

    manifest = common.load_json(a.manifest)
    states = [s for s in manifest["states"] if not a.only or s["state"] in a.only]
    unknown = set(a.only) - {s["state"] for s in manifest["states"]}
    if unknown:
        print(f"error: unknown state(s): {', '.join(sorted(unknown))}", file=sys.stderr)
        return 2
    a.dest = a.dest.resolve()
    out_dir = a.dest / "hdri"
    total, failed = 0, []
    for st in states:
        try:
            f = resolve(st["asset_id"], a.res, a.format, manifest["source"]["api"])
            total += f["size"]
            log(f"[{st['state']}] polyhaven:{st['asset_id']} {a.res} .{a.format}  {human(f['size'])}")
            if a.dry_run:
                continue
            cached = a.cache / "downloads" / "polyhaven_hdri" / f["name"]
            common.download(f["url"], cached, size=f["size"], md5=f["md5"])
            out_dir.mkdir(parents=True, exist_ok=True)
            pano = out_dir / f["name"]
            if common.verify_file(pano, f["size"], f["md5"]) is not None:
                pano.write_bytes(cached.read_bytes())
            gr.write_texture_import(pano, "hdri")
            env = out_dir / f"{st['state']}_env.tres"
            env.write_text(gr.environment_text(
                panorama=common.res_path(a.dest, pano, a.res_prefix),
                sky_energy=float(st.get("sky_energy", 1.0)), ambient_energy=float(st.get("ambient_energy", 1.0)),
                exposure=float(st.get("exposure", 1.0)), sky_rotation_deg=float(st.get("sky_rotation_deg", 0.0)),
                fog=st.get("fog"), glow=bool(st.get("glow")),
                metadata={"state": st["state"], "asset_id": st["asset_id"], "license": st["license"],
                          "resolution": a.res}), encoding="utf-8")
            log(f"    {pano.name}  {pano.stat().st_size} bytes;  {env.name}")
        except (FetchError, OSError) as e:
            warn(f"[{st['state']}] {e}")
            failed.append(st["state"])
    if a.dry_run:
        log(f"dry run: {len(states)} HDRI(s), about {human(total)}; nothing written")
    if failed:
        print(f"error: failed: {', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
