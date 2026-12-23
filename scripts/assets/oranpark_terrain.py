"""Terrain of the Oran Park map: base DEM, conforming pass, tiles, surface raster.

Used by tools/build_oran_park_terrain.py. See docs/ORAN_PARK.md section 4.

Grids (oranpark.Config): 8193 x 8193 height nodes at 1000 / 512 m; row 0 is
the north edge. Two height grids come out of this module:

    T        "conformed": graded under roads, levelled under buildings. This is
             the ground truth for the road graph, the server heightfields and
             for grounding buildings.
    client   T minus `road_sink_m` under sealed road / path meshes, so that the
             road meshes (which sit exactly at T) never z-fight with Terrain3D.
"""
from __future__ import annotations

import math
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
from common import log, warn  # noqa: E402
import mapdata_dem  # noqa: E402
import oranpark  # noqa: E402
import oranpark_roads as roads  # noqa: E402
import surfaces as sf  # noqa: E402

NODATA = -9999.0


# ---------------------------------------------------------------- base DEM --
def user_dems(cfg: oranpark.Config) -> list[Path]:
    """GeoTIFFs the user dropped into raw_data/dem (ELVIS deliveries), excluding our own products."""
    d = cfg.p(cfg.raw["dem"]["user_dir"])
    if not d.is_dir():
        return []
    files = [p for p in sorted(list(d.rglob("*.tif")) + list(d.rglob("*.tiff")))
             if not p.name.startswith("oran_park_")]
    return files


def _node_extent(cfg: oranpark.Config, step: float) -> tuple[list[float], int]:
    emin, nmin, emax, nmax = cfg.square_en()
    n = int(round((emax - emin) / step)) + 1
    return [emin - step / 2, nmin - step / 2, emax + step / 2, nmax + step / 2], n


def _warp_to_nodes(src, cfg: oranpark.Config, step: float, alg: str) -> np.ndarray:
    from osgeo import gdal
    gdal.UseExceptions()
    te, n = _node_extent(cfg, step)
    ds = gdal.Warp("", src, format="MEM", dstSRS=cfg.crs, outputBounds=te, width=n, height=n,
                   resampleAlg=alg, dstNodata=NODATA, outputType=gdal.GDT_Float32, multithread=True)
    a = ds.GetRasterBand(1).ReadAsArray().astype(np.float32)
    a[a <= NODATA + 1] = np.nan
    return a


def _mem_dataset(cfg: oranpark.Config, a: np.ndarray, step: float):
    from osgeo import gdal, osr
    te, n = _node_extent(cfg, step)
    ds = gdal.GetDriverByName("MEM").Create("", n, n, 1, gdal.GDT_Float32)
    ds.SetGeoTransform((te[0], step, 0.0, te[3], 0.0, -step))
    srs = osr.SpatialReference()
    srs.ImportFromEPSG(int(cfg.crs.split(":")[1]))
    ds.SetProjection(srs.ExportToWkt())
    ds.GetRasterBand(1).WriteArray(a)
    return ds


def _box(a: np.ndarray, r: int) -> np.ndarray:
    """Separable box blur of radius r (edge-padded), float32."""
    if r <= 0:
        return a
    out = a.astype(np.float32, copy=True)
    for axis in (0, 1):
        pad = [(r + 1, r) if ax == axis else (0, 0) for ax in (0, 1)]
        c = np.cumsum(np.pad(out, pad, mode="edge"), axis=axis, dtype=np.float64)
        n = out.shape[axis]
        hi = np.take(c, np.arange(2 * r + 1, 2 * r + 1 + n), axis=axis)
        lo = np.take(c, np.arange(0, n), axis=axis)
        out = ((hi - lo) / (2 * r + 1)).astype(np.float32)
    return out


def _minmax(a: np.ndarray, r: int, fn) -> np.ndarray:
    from numpy.lib.stride_tricks import sliding_window_view
    for axis in (0, 1):
        pad = [(r, r) if ax == axis else (0, 0) for ax in (0, 1)]
        a = fn(sliding_window_view(np.pad(a, pad, mode="edge"), 2 * r + 1, axis=axis), axis=-1)
    return a


def fallback_coarse(cfg: oranpark.Config) -> tuple[np.ndarray, float, list[Path]]:
    """Copernicus GLO-30 on a 15.625 m node grid, bare-earth filtered and smoothed."""
    from osgeo import gdal
    gdal.UseExceptions()
    rasters = mapdata_dem.fetch_glo30(cfg.envelope_wsen(), common.DEFAULT_CACHE)
    if not rasters:
        raise common.FetchError("no Copernicus GLO-30 tile for this area")
    paths = [r.path for r in rasters]
    step = cfg.size / 64.0
    vrt = gdal.BuildVRT("", [str(p) for p in paths])
    coarse = _warp_to_nodes(vrt, cfg, step, "cubic")
    coarse = np.where(np.isnan(coarse), 0.0, coarse)
    r = max(1, int(round(cfg.raw["dem"]["fallback_ground_filter_m"] / step)))
    opened = _minmax(_minmax(coarse, r, np.min), r, np.max)       # removes roofs / canopy narrower than 2r
    smooth = _box(opened, max(1, int(round(cfg.raw["dem"]["fallback_smooth_m"] / step))))
    smooth = _box(smooth, 1)
    return smooth.astype(np.float32), step, paths


def build_base(cfg: oranpark.Config, force: bool = False) -> tuple[np.ndarray, dict]:
    """-> (node grid of bare-earth heights, info). Cached in raw_data/work/height_base.npy."""
    from osgeo import gdal
    gdal.UseExceptions()
    npy, meta = cfg.work_dir / "height_base.npy", cfg.work_dir / "height_base.json"
    users = user_dems(cfg)
    sig = [[p.name, p.stat().st_size, int(p.stat().st_mtime)] for p in users]
    if not force and npy.is_file() and meta.is_file():
        info = common.load_json(meta)
        if info.get("user_files") == sig and info.get("dem_cfg") == cfg.raw["dem"]:
            return np.load(npy), info
    t0 = time.monotonic()
    base_2m = cfg.p(cfg.raw["dem"]["base_2m"])
    base_2m.parent.mkdir(parents=True, exist_ok=True)
    emin, nmin, emax, nmax = cfg.square_en()
    info = {"user_files": sig, "dem_cfg": cfg.raw["dem"], "sources": [], "low_res_fallback": False}
    grid = None
    if users:
        log(f"elevation: {len(users)} user GeoTIFF(s) in {cfg.raw['dem']['user_dir']}")
        # Coarse first, fine last: later sources win in a VRT mosaic.
        def pixel(p):
            ds = gdal.Open(str(p))
            gt = ds.GetGeoTransform()
            return abs(gt[1]) * (111_320.0 if abs(gt[1]) < 0.01 else 1.0)
        ordered = sorted(users, key=pixel, reverse=True)
        vrt_path = base_2m.with_name("oran_park.vrt")
        gdal.BuildVRT(str(vrt_path), [str(p) for p in ordered])
        # The brief's product: exact 16000 m square at 2 m (8000 x 8000), EPSG:7856.
        gdal.Warp(str(base_2m), str(vrt_path), dstSRS=cfg.crs, xRes=2.0, yRes=2.0,
                  outputBounds=[emin, nmin, emax, nmax], resampleAlg="bilinear", dstNodata=NODATA,
                  outputType=gdal.GDT_Float32, multithread=True,
                  creationOptions=["COMPRESS=DEFLATE", "PREDICTOR=3", "TILED=YES", "BIGTIFF=IF_SAFER"])
        grid = _warp_to_nodes(str(vrt_path), cfg, cfg.step, "bilinear")
        info["sources"].append("elvis_user_dem")
        info["user_coverage"] = round(float(1.0 - np.isnan(grid).mean()), 4)
        info["finest_pixel_m"] = round(min(pixel(p) for p in users), 3)
    if grid is None or np.isnan(grid).any():
        if grid is None:
            warn("no ELVIS LiDAR GeoTIFFs in raw_data/dem: using the LOW-RESOLUTION FALLBACK "
                 "(Copernicus GLO-30, a 30 m surface model). See docs/ORAN_PARK.md section 4.")
        else:
            warn(f"user DEM covers only {info['user_coverage']:.1%} of the square: the rest is the low-resolution fallback")
        coarse, cstep, paths = fallback_coarse(cfg)
        up = _warp_to_nodes(_mem_dataset(cfg, coarse, cstep), cfg, cfg.step, "cubicspline")
        if grid is None:
            grid = up
            gdal.Warp(str(base_2m), _mem_dataset(cfg, coarse, cstep), dstSRS=cfg.crs, xRes=2.0, yRes=2.0,
                      outputBounds=[emin, nmin, emax, nmax], resampleAlg="cubicspline", dstNodata=NODATA,
                      outputType=gdal.GDT_Float32,
                      creationOptions=["COMPRESS=DEFLATE", "PREDICTOR=3", "TILED=YES"])
            ds2 = gdal.Open(str(base_2m), gdal.GA_Update)
            ds2.SetMetadataItem("LOW_RES_FALLBACK", "YES: Copernicus GLO-30, 30 m surface model, filtered")
            ds2 = None
        else:
            hole = np.isnan(grid)
            grid = np.where(hole, up, grid)
        info["sources"].append(mapdata_dem.GLO30_LABEL)
        info["low_res_fallback"] = True
        info["fallback_share"] = 1.0 if "elvis_user_dem" not in info["sources"] else round(1.0 - info["user_coverage"], 4)
        info["fallback_files"] = [p.name for p in paths]
        info["credit"] = mapdata_dem.GLO30_CREDIT
    grid = grid.astype(np.float32)
    info.update({"min_m": round(float(grid.min()), 2), "max_m": round(float(grid.max()), 2),
                 "base_2m": str(base_2m.relative_to(oranpark.REPO)), "seconds": round(time.monotonic() - t0, 1)})
    np.save(npy, grid)
    common.save_json(meta, info)
    log(f"base DEM: {info['sources']}, {info['min_m']} .. {info['max_m']} m, {info['seconds']} s")
    return grid, info


# ------------------------------------------------------------- conforming --
def _smooth_profile(h: np.ndarray, ds: float, window_m: float) -> np.ndarray:
    """Moving average along a way (two passes = triangular kernel), ends pinned to the input ends."""
    n = len(h)
    r = int(round(window_m / ds / 2))
    if n < 3 or r < 1:
        return h
    r = min(r, n - 1)
    out = h.astype(np.float64)
    for _ in range(2):
        p = np.pad(out, r, mode="reflect") if n > r else np.pad(out, r, mode="edge")
        c = np.cumsum(np.concatenate([[0.0], p]))
        out = (c[2 * r + 1:] - c[:-(2 * r + 1)]) / (2 * r + 1)
    # Pin both ends (junction heights are shared between ways) with a correction that fades over the window.
    s = np.arange(n) * ds
    fade = max(window_m, 2 * ds)
    out += (h[0] - out[0]) * np.clip(1 - s / fade, 0, 1) + (h[-1] - out[-1]) * np.clip(1 - (s[-1] - s) / fade, 0, 1)
    return out


def _splat(cfg: oranpark.Config, X, Z, H, HW, SH, num, den, wmax, sink=None, SW=None, sink_margin=1.5,
           sink_fade=2.0):
    """Accumulate corridor targets around centre-line samples. All arrays are flat views of node grids."""
    n, step, half = cfg.nodes, cfg.step, cfg.half
    R = np.ceil((HW + SH) / step).astype(np.int32) + 1
    i0 = np.rint((X + half) / step).astype(np.int64)
    j0 = np.rint((Z + half) / step).astype(np.int64)
    for rad in np.unique(R):
        m = R == rad
        x, z, h, hw, sh = X[m], Z[m], H[m], HW[m], SH[m]
        ii0, jj0 = i0[m], j0[m]
        sw = SW[m] if SW is not None else None
        for dj in range(-rad, rad + 1):
            jj = jj0 + dj
            dz = jj * step - half - z
            okj = (jj >= 0) & (jj < n) & (np.abs(dz) <= hw + sh)
            if not okj.any():
                continue
            for di in range(-rad, rad + 1):
                ii = ii0 + di
                dx = ii * step - half - x
                d = np.hypot(dx, dz)
                ok = okj & (ii >= 0) & (ii < n) & (d < hw + sh)
                if not ok.any():
                    continue
                dd = d[ok]
                w = np.clip(1.0 - (dd - hw[ok]) / sh[ok], 0.0, 1.0)
                w = w * w * (3.0 - 2.0 * w)
                flat = jj[ok] * n + ii[ok]
                wk = w * w + 1e-5
                np.add.at(num, flat, (wk * h[ok]).astype(np.float32))
                np.add.at(den, flat, wk.astype(np.float32))
                np.maximum.at(wmax, flat, w.astype(np.float32))
                if sink is not None:
                    s_hw = sw[ok]
                    has = s_hw > 0
                    if has.any():
                        ws = np.clip(1.0 - (dd[has] - s_hw[has] - sink_margin) / sink_fade, 0.0, 1.0)
                        np.maximum.at(sink, flat[has], ws.astype(np.float32))


def conform(cfg: oranpark.Config, base: np.ndarray, ways: list[dict], pads: list[tuple], low_res: bool) -> tuple:
    """-> (T, client grid, info). pads: [(shapely polygon in game x/z, 'building' | 'water')]."""
    from PIL import Image, ImageDraw
    t0 = time.monotonic()
    tc = cfg.raw["terrain"]
    n, step, half = cfg.nodes, cfg.step, cfg.half
    smooth_m = float(tc["road_profile_smooth_m"]) * (2.0 if low_res else 0.5)
    # Roads read their heights from a lightly smoothed copy: single-node noise must not tilt a carriageway.
    base_s = oranpark.HeightGrid(cfg, _box(base, 2 if low_res else 1))
    ds = 1.5
    X, Z, H, HW, SH, SW = [], [], [], [], [], []
    structures = []
    lim = half + 30.0
    for w in ways:
        rec = w["rec"]
        if rec["bridge"] or rec["tunnel"]:
            length = float(np.hypot(*(w["pts"][1:] - w["pts"][:-1]).T).sum())
            mid = w["pts"][len(w["pts"]) // 2]
            if abs(mid[0]) <= half and abs(mid[1]) <= half:
                structures.append({"way": w["id"], "type": "bridge" if rec["bridge"] else "tunnel",
                                   "class": w["hw"], "name": rec["name"], "layer": rec["layer"],
                                   "length_m": round(length, 1), "chunk": list(cfg.chunk_of(*mid)),
                                   "at": [round(float(mid[0]), 1), round(float(mid[1]), 1)]})
            continue
        if w["pts"][:, 0].min() > lim or w["pts"][:, 0].max() < -lim or w["pts"][:, 1].min() > lim \
                or w["pts"][:, 1].max() < -lim:
            continue
        p, s = roads.resample(w["pts"], ds)
        if len(p) > 3:
            # Uniform spacing for the smoothing kernel.
            t = np.linspace(0, s[-1], max(2, int(round(s[-1] / ds)) + 1))
            p = np.column_stack([np.interp(t, s, p[:, 0]), np.interp(t, s, p[:, 1])])
        h = _smooth_profile(np.asarray(base_s.sample(p[:, 0], p[:, 1]), dtype=np.float64), ds,
                            smooth_m if w["kind"] == "road" else smooth_m * 0.5)
        hw, sh = roads.corridor_half_width(cfg, w)
        meshed = w["kind"] == "road" or w["paved"] or rec.get("steps")
        mesh_hw = 0.0
        if meshed:
            mesh_hw = w["width"] / 2 + (cfg.raw["roads"]["kerb_width_m"] if w["kerbed"] else 0.0)
            if any(w["sidewalk"]):
                mesh_hw += cfg.raw["roads"]["verge_width_m"] + cfg.raw["roads"]["footpath_width_m"]
        X.append(p[:, 0]); Z.append(p[:, 1]); H.append(h)                    # noqa: E702
        HW.append(np.full(len(p), hw)); SH.append(np.full(len(p), sh)); SW.append(np.full(len(p), mesh_hw))  # noqa: E702
    X, Z, H = np.concatenate(X), np.concatenate(Z), np.concatenate(H)
    HW, SH, SW = np.concatenate(HW), np.concatenate(SH), np.concatenate(SW)
    log(f"conform: {len(X)} centre-line samples ({len(X) * ds / 1000:.0f} km of ways)")
    num = np.zeros(n * n, dtype=np.float32)
    den = np.zeros(n * n, dtype=np.float32)
    wmax = np.zeros(n * n, dtype=np.float32)
    sink = np.zeros(n * n, dtype=np.float32)
    _splat(cfg, X, Z, H, HW, SH, num, den, wmax, sink, SW)
    target = np.where(den > 0, num / np.maximum(den, 1e-9), 0.0).reshape(n, n)
    wroad = wmax.reshape(n, n)
    T = base * (1.0 - wroad) + target * wroad
    del num, den, target
    t_roads = time.monotonic() - t0

    # Building pads and water bodies: level, then blend out; never inside a road corridor.
    grid_T = oranpark.HeightGrid(cfg, T)
    val = Image.new("F", (n, n), 0.0)
    msk = Image.new("L", (n, n), 0)
    dv, dm = ImageDraw.Draw(val), ImageDraw.Draw(msk)
    grow_px = max(1, int(round(float(tc["pad_blend_m"]) / step)))
    n_pad = n_water = 0
    for poly, kind in pads:
        minx, minz, maxx, maxz = poly.bounds
        if maxx < -half or minx > half or maxz < -half or minz > half:
            continue
        ring = np.asarray(poly.exterior.coords)
        hs = np.asarray(grid_T.sample(ring[:, 0], ring[:, 1]))
        if kind == "water":
            if float(hs.max() - hs.min()) > 2.5:
                continue          # a river reach or a mis-registered dam: levelling it would dig a canyon
            level = float(hs.min()) - 0.4
            n_water += 1
        else:
            level = float(np.median(hs))
            n_pad += 1
        px = [((x + half) / step + 0.5, (z + half) / step + 0.5) for x, z in ring]
        dv.polygon(px, fill=level)
        dm.polygon(px, fill=255)
        if kind != "water":
            dv.line(px, fill=level, width=2 * grow_px, joint="curve")
            dm.line(px, fill=255, width=2 * grow_px, joint="curve")
    M = np.asarray(msk, dtype=np.float32) / 255.0
    V = np.asarray(val, dtype=np.float32)
    del val, msk
    bm = _box(M, 1)
    bv = _box(V * M, 1)
    pad_h = np.where(bm > 1e-4, bv / np.maximum(bm, 1e-4), 0.0)
    wpad = np.clip(bm * 1.5, 0.0, 1.0) * (1.0 - wroad)
    # Inside a footprint the pad is exact, not blurred.
    wpad = np.where((M > 0.99) & (wroad < 0.01), 1.0, wpad)
    pad_h = np.where(M > 0.99, V, pad_h)
    T = (T * (1.0 - wpad) + pad_h * wpad).astype(np.float32)
    del M, V, bm, bv, pad_h, wpad

    client = (T - float(tc["road_sink_m"]) * sink.reshape(n, n)).astype(np.float32)
    info = {"road_samples": int(len(X)), "road_profile_smooth_m": smooth_m, "road_sink_m": tc["road_sink_m"],
            "nodes_in_road_corridors": int((wroad > 0.5).sum()), "corridor_share": round(float((wroad > 0.5).mean()), 4),
            "building_pads": n_pad, "water_bodies_levelled": n_water,
            "max_cut_m": round(float((base - T).max()), 2), "max_fill_m": round(float((T - base).max()), 2),
            "mean_abs_change_in_corridors_m": round(float(np.abs(base - T)[wroad > 0.5].mean()), 3),
            "bridges_and_tunnels_not_carved": structures,
            "seconds_roads": round(t_roads, 1), "seconds": round(time.monotonic() - t0, 1)}
    log(f"conform: corridors cover {info['corridor_share']:.1%} of the map, {n_pad} pads, {n_water} water bodies, "
        f"cut {info['max_cut_m']} m / fill {info['max_fill_m']} m max, {info['seconds']} s")
    return T, client, info


# --------------------------------------------------------- surface raster --
AREA_ORDER = ["grass", "park", "wood", "wetland", "pitch", "clay", "construction", "rock", "beach",
              "parking", "skatepark", "pier", "water"]


def area_class(tags: dict):
    """surfaces.area_class plus Western Sydney specifics (red clay construction land, quarries)."""
    lu = tags.get("landuse")
    if lu in ("construction", "brownfield", "greenfield"):
        return "clay", sf.SURFACE_ID["Hardpack"]
    if tags.get("natural") in ("bare_earth", "earth_bank") or lu in ("farmyard",):
        return "clay", sf.SURFACE_ID["Hardpack"]
    if tags.get("leisure") == "track" and tags.get("sport") in ("motocross", "motor", "karting", "horse_racing"):
        return "clay", sf.SURFACE_ID["Hardpack"]
    return sf.area_class(tags)


def surface_raster(cfg: oranpark.Config, data: dict, ways: list[dict]) -> np.ndarray:
    """(16 * 512)^2 uint8: ebike::Surface id per height node (255 = water), row 0 north."""
    from PIL import Image, ImageDraw
    size = cfg.n * cfg.px
    step, half = cfg.step, cfg.half
    default = sf.SURFACE_ID[cfg.raw["terrain"]["default_surface"]]
    img = Image.new("L", (size, size), default)
    draw = ImageDraw.Draw(img)

    def px(pts):
        return [((x + half) / step + 0.5, (z + half) / step + 0.5) for x, z in pts]

    layers = {k: [] for k in AREA_ORDER}
    for area in data["areas"]:
        tags = area["tags"]
        if "building" in tags and tags["building"] != "no":
            continue
        cls = area_class(tags)
        if cls is None or cls[0] not in layers:
            continue
        for outer, inners in area["polygons"]:
            a = np.asarray(outer, dtype=np.float64)
            x, z = cfg.lonlat_to_game(a[:, 0], a[:, 1])
            if x.max() < -half or x.min() > half or z.max() < -half or z.min() > half:
                continue
            holes = []
            for inner in inners:
                if len(inner) >= 4:
                    b = np.asarray(inner, dtype=np.float64)
                    holes.append(np.column_stack(cfg.lonlat_to_game(b[:, 0], b[:, 1])))
            layers[cls[0]].append((np.column_stack([x, z]), holes, cls[1]))
    for kind in AREA_ORDER:
        for ring, holes, sid in layers[kind]:
            if not holes:
                draw.polygon(px(ring), fill=sid)
            else:
                # Punch holes without destroying what is already underneath.
                m = Image.new("1", (size, size), 0)
                dm = ImageDraw.Draw(m)
                dm.polygon(px(ring), fill=1)
                for h in holes:
                    dm.polygon(px(h), fill=0)
                img.paste(sid, mask=m)
    for group in ("path", "road"):
        for w in ways:
            if w["kind"] != group or w["rec"]["tunnel"]:
                continue
            width = max(1, int(round(w["width"] / step)))
            draw.line(px(w["pts"]), fill=int(w["rec"]["surface"]), width=width, joint="curve")
    return np.asarray(img, dtype=np.uint8)


# ------------------------------------------------------------------ tiles --
def write_exr(path: Path, a: np.ndarray) -> None:
    """Single-channel 32-bit float OpenEXR (ZIP), heights in metres, channel "R".

    Not written with GDAL: its EXR driver names the channel "Band1", which Godot's loader rejects.
    """
    import exr_writer
    exr_writer.write_exr(path, a)


def write_tiles(cfg: oranpark.Config, T: np.ndarray, client: np.ndarray, surface: np.ndarray, chunks, base_info: dict,
                conform_info: dict) -> dict:
    from PIL import Image
    px, n, size = cfg.px, cfg.n, cfg.size
    hmin, hmax = cfg.hmin, cfg.hmax
    hm = cfg.map_dir / "heightmaps"
    sdir = cfg.map_dir / "surface"
    srv = cfg.map_dir / "server" / "heightfields"
    for d in (hm, sdir, srv):
        d.mkdir(parents=True, exist_ok=True)
    # Raw tiles are importer input, not run-time resources: keep Godot from importing them as textures.
    (hm / ".gdignore").write_text("", encoding="utf-8")
    (sdir / ".gdignore").write_text("", encoding="utf-8")
    (srv / ".gdignore").write_text("", encoding="utf-8")
    low = bool(base_info.get("low_res_fallback"))
    spx = int(cfg.grid["server_px"])
    sub = px // spx
    tiles, server = [], []
    nbytes = {"exr": 0, "r16": 0, "surface_png": 0, "h16": 0}
    over = float(((client < hmin) | (client > hmax)).mean())
    if over > 0:
        warn(f"{over:.2%} of heights are outside [{hmin}, {hmax}] m and were clamped in the .r16 / .h16 tiles")
    for cx, cz in chunks:
        name = oranpark.stem(cx, cz)
        x0, z0 = cfg.chunk_origin(cx, cz)
        r0, c0 = cz * px, cx * px
        c_tile = client[r0:r0 + px, c0:c0 + px]                  # Terrain3D region: 512^2, no shared border
        write_exr(hm / f"{name}.exr", c_tile)
        q = np.round((np.clip(c_tile, hmin, hmax) - hmin) / (hmax - hmin) * 65535.0).astype("<u2")
        q.tofile(hm / f"{name}.r16")
        s_tile = surface[r0:r0 + px, c0:c0 + px]
        Image.fromarray(s_tile).save(sdir / f"s_{cx:02d}_{cz:02d}.png", optimize=True)
        t_full = T[r0:r0 + px + 1, c0:c0 + px + 1]
        sv = t_full[::sub, ::sub]                                 # 65 x 65, shared borders
        qs = np.round((np.clip(sv, hmin, hmax) - hmin) / (hmax - hmin) * 65535.0).astype("<u2")
        qs.tofile(srv / f"{name}.h16")
        # Surface ids at the same 65 x 65 nodes (nearest), for the server's surface lookup.
        ss = surface[np.minimum(np.arange(spx + 1) * sub + r0, surface.shape[0] - 1)][:, np.minimum(np.arange(spx + 1) * sub + c0, surface.shape[1] - 1)]
        ss.astype("u1").tofile(srv / f"{name}.s8")
        nbytes["exr"] += (hm / f"{name}.exr").stat().st_size
        nbytes["r16"] += q.nbytes
        nbytes["surface_png"] += (sdir / f"s_{cx:02d}_{cz:02d}.png").stat().st_size
        nbytes["h16"] += qs.nbytes + ss.size
        hist = np.bincount(s_tile.reshape(-1), minlength=256)
        tiles.append({"chunk": [cx, cz], "file": f"{name}.exr", "exr": f"{name}.exr", "r16": f"{name}.r16",
                      "surface": f"surface/s_{cx:02d}_{cz:02d}.png",
                      "world_origin": [x0, z0], "zone": "oran_park",
                      "min_m": round(float(c_tile.min()), 2), "max_m": round(float(c_tile.max()), 2),
                      "sources": {k: 1.0 for k in base_info["sources"]}, "low_res_fallback": low,
                      "surface_share": {sf.SURFACES[i] if i < len(sf.SURFACES) else "water": round(float(v) / s_tile.size, 4)
                                        for i, v in enumerate(hist) if v}})
        server.append({"chunk": [cx, cz], "id": cz * n + cx, "file": f"{name}.h16", "surface": f"{name}.s8",
                       "origin": [x0, z0], "min_m": round(float(sv.min()), 2), "max_m": round(float(sv.max()), 2)})
    common.save_json(hm / "tiles.json", {
        "schema": 2, "map": cfg.raw["name"],
        "format": "OpenEXR, 1 channel, 32-bit float, heights in metres, tile_px^2 samples (no shared border: "
                  "sample (0, 0) is the chunk's north-west corner node, the next chunk owns the far edge)",
        "r16_format": "little-endian uint16, tile_px^2 samples, row 0 = north (min z), no header",
        "crs": cfg.crs, "crs_name": cfg.raw["crs_name"], "preset": cfg.raw["name"],
        "origin_lonlat": cfg.raw["origin_lonlat"], "origin_en": [round(v, 3) for v in cfg.origin_en],
        "tile_px": px, "samples_per_side": px, "metres_per_pixel": size / px, "chunk_size_m": size,
        "height_min_m": hmin, "height_max_m": hmax,
        "height_formula": "r16 / h16: metres = height_min_m + value / 65535 * (height_max_m - height_min_m); exr: metres",
        "height_step_m": (hmax - hmin) / 65535.0,
        "world_origin_of_chunk_0_0": list(cfg.chunk_origin(0, 0)),
        "axes": "+x east, +z south, +y up; image row 0 is the north edge, column 0 the west edge",
        "terrain3d": {"region_size": px, "vertex_spacing": size / px,
                      "region_of_chunk": "region (cx - 8, cz - 8)", "import": "import_images([height, control, null], Vector3(world_origin.x, 0, world_origin.z), 0.0, 1.0)"},
        "road_sink_m": conform_info["road_sink_m"],
        "road_sink_note": "these tiles are the CLIENT terrain: lowered by road_sink_m under sealed road / path meshes. "
                          "The un-lowered ground truth is in server/heightfields and in the road graph.",
        "dem_sources": ", ".join(base_info["sources"]), "low_res_fallback": low,
        "dem_credit": base_info.get("credit"),
        "tiles": tiles})
    common.save_json(srv / "index.json", {
        "schema": 1, "map": cfg.raw["name"],
        "format": "chunk_XX_YY.h16: (server_px + 1)^2 little-endian uint16, row 0 = north edge, column 0 = west edge, "
                  "border rows / columns shared with the neighbours; chunk_XX_YY.s8: same layout, ebike::Surface id "
                  "per node (255 = water)",
        "samples_per_side": spx + 1, "spacing_m": size / spx, "chunk_size_m": size,
        "height_min_m": hmin, "height_max_m": hmax,
        "height_formula": "metres = height_min_m + value / 65535 * (height_max_m - height_min_m)",
        "axes": "+x east, +z south, +y up; node (row j, col i) is at (origin.x + i * spacing, origin.z + j * spacing)",
        "chunk_id": "cz * 16 + cx (game/net/net_protocol.gd)",
        "low_res_fallback": low, "bytes_per_chunk": (spx + 1) ** 2 * 3,
        "chunks": server})
    return {"tiles": len(tiles), "bytes": nbytes}
