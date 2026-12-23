"""Shared core of the Oran Park 1:1 map pipeline (docs/ORAN_PARK.md).

Everything that more than one tool needs lives here: the configuration
(tools/oran_park.json), the coordinate system, chunk naming, the global height
grid and the parsed OSM cache.

Coordinates
-----------
* Projected CRS: GDA2020 / MGA zone 56 (EPSG:7856), metres.
* Game origin (0, 0, 0) = the projected position of `origin_lonlat`.
* x = easting - E0 (east = +X), z = -(northing - N0) (north = -Z), y = height.
* The playable square is |x| <= 8000, |z| <= 8000.
* Chunk (cx, cz), 0..15: cx grows east, cz grows SOUTH; its north-west corner
  is (cx * 1000 - 8000, cz * 1000 - 8000). Network chunk id = cz * 16 + cx
  (game/net/net_protocol.gd). File stem: chunk_XX_YY with two digits each.
* Height grid: (16 * 512 + 1)^2 = 8193^2 nodes, spacing 1000 / 512 m; node
  (row j, column i) sits at x = -8000 + i * s, z = -8000 + j * s. Row 0 is the
  NORTH edge. Chunk tiles are 513 x 513 views that share their border nodes.
"""
from __future__ import annotations

import math
import pickle
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

REPO = common.REPO_ROOT
CONFIG_PATH = REPO / "tools" / "oran_park.json"
OSM_CREDIT = "Map data © OpenStreetMap contributors, available under the Open Database Licence (ODbL) 1.0"


class Config:
    def __init__(self, path: Path | None = None):
        self.path = Path(path or CONFIG_PATH)
        self.raw = common.load_json(self.path)
        g = self.raw["grid"]
        self.grid = g
        self.n = int(g["chunks"])
        self.size = float(g["chunk_size_m"])
        self.half = self.n * self.size / 2.0
        self.px = int(g["tile_px"])
        self.step = self.size / self.px
        self.nodes = self.n * self.px + 1
        self.hmin, self.hmax = float(g["height_min_m"]), float(g["height_max_m"])
        self.crs = self.raw["crs"]
        self._fwd = self._inv = None
        self._e0 = self._n0 = None

    # ------------------------------------------------------------- paths --
    def p(self, rel: str) -> Path:
        q = Path(rel)
        return q if q.is_absolute() else REPO / q

    @property
    def raw_dir(self) -> Path:
        return self.p(self.raw["paths"]["raw"])

    @property
    def work_dir(self) -> Path:
        d = self.raw_dir / "work"
        d.mkdir(parents=True, exist_ok=True)
        return d

    @property
    def out_dir(self) -> Path:
        """Mirror of res://assets (installed by tools/install_oran_park.sh)."""
        return self.p(self.raw["paths"]["out"])

    @property
    def map_dir(self) -> Path:
        return self.out_dir / "map_data"

    # ------------------------------------------------------- projection --
    def _init_proj(self):
        if self._fwd is None:
            import pyproj
            self._fwd = pyproj.Transformer.from_crs("EPSG:4326", self.crs, always_xy=True)
            self._inv = pyproj.Transformer.from_crs(self.crs, "EPSG:4326", always_xy=True)
            self._e0, self._n0 = self._fwd.transform(*self.raw["origin_lonlat"])

    @property
    def origin_en(self) -> tuple[float, float]:
        self._init_proj()
        return self._e0, self._n0

    def lonlat_to_game(self, lon, lat):
        self._init_proj()
        e, n = self._fwd.transform(lon, lat)
        return np.asarray(e) - self._e0, -(np.asarray(n) - self._n0)

    def game_to_en(self, x, z):
        self._init_proj()
        return np.asarray(x) + self._e0, self._n0 - np.asarray(z)

    def en_to_game(self, e, n):
        self._init_proj()
        return np.asarray(e) - self._e0, -(np.asarray(n) - self._n0)

    def game_to_lonlat(self, x, z):
        e, n = self.game_to_en(x, z)
        return self._inv.transform(e, n)

    def square_en(self) -> tuple[float, float, float, float]:
        """(E min, N min, E max, N max) of the playable square."""
        e0, n0 = self.origin_en
        return e0 - self.half, n0 - self.half, e0 + self.half, n0 + self.half

    def envelope_wsen(self, margin_m: float | None = None) -> tuple[float, float, float, float]:
        """WGS84 box that contains the metric square plus a margin AND the box of the brief."""
        m = self.raw.get("envelope_margin_m", 300.0) if margin_m is None else margin_m
        h = self.half + m
        t = np.linspace(-h, h, 33)
        xs = np.concatenate([t, t, np.full_like(t, -h), np.full_like(t, h)])
        zs = np.concatenate([np.full_like(t, -h), np.full_like(t, h), t, t])
        lon, lat = self.game_to_lonlat(xs, zs)
        w, s, e, n = float(lon.min()), float(lat.min()), float(lon.max()), float(lat.max())
        uw, us, ue, un = self.raw["user_bbox_wsen"]
        return min(w, uw), min(s, us), max(e, ue), max(n, un)

    def distortion_report(self) -> dict:
        """Grid scale factor and convergence at the origin and the four corners."""
        import pyproj
        proj = pyproj.Proj(self.crs)
        out = {}
        for name, (x, z) in {"origin": (0, 0), "nw": (-self.half, -self.half), "ne": (self.half, -self.half),
                             "sw": (-self.half, self.half), "se": (self.half, self.half)}.items():
            lon, lat = self.game_to_lonlat(x, z)
            f = proj.get_factors(lon, lat)
            out[name] = {"lon": round(float(lon), 6), "lat": round(float(lat), 6),
                         "grid_scale_factor": round(f.meridional_scale, 9),
                         "convergence_deg": round(f.meridian_convergence, 5)}
        k = [v["grid_scale_factor"] for v in out.values()]
        span = 2 * self.half
        out["summary"] = {
            "scale_ppm_min": round((min(k) - 1) * 1e6, 1), "scale_ppm_max": round((max(k) - 1) * 1e6, 1),
            "grid_minus_ellipsoid_m_over_span": round((out["origin"]["grid_scale_factor"] - 1) * span, 2),
            "scale_variation_m_over_span": round((max(k) - min(k)) * span, 2),
            "grid_north_east_of_true_north_deg": out["origin"]["convergence_deg"],
        }
        return out

    # ----------------------------------------------------------- chunks --
    def chunk_origin(self, cx: int, cz: int) -> tuple[float, float]:
        return cx * self.size - self.half, cz * self.size - self.half

    def chunk_of(self, x: float, z: float) -> tuple[int, int]:
        return int(math.floor((x + self.half) / self.size)), int(math.floor((z + self.half) / self.size))

    def in_world(self, cx: int, cz: int) -> bool:
        return 0 <= cx < self.n and 0 <= cz < self.n

    def all_chunks(self) -> list[tuple[int, int]]:
        return [(cx, cz) for cz in range(self.n) for cx in range(self.n)]

    def parse_chunks(self, spec: str | None) -> list[tuple[int, int]]:
        """'x0,z0,x1,z1' (inclusive), 'x,z', several joined with ';', or None = all."""
        if not spec:
            return self.all_chunks()
        out = []
        for part in spec.split(";"):
            v = [int(t) for t in part.split(",")]
            if len(v) == 2:
                v += v
            if len(v) != 4:
                raise ValueError("--chunks wants x0,z0,x1,z1 (inclusive) or x,z; join several with ';'")
            x0, z0, x1, z1 = v
            if not (0 <= x0 <= x1 < self.n and 0 <= z0 <= z1 < self.n):
                raise ValueError(f"--chunks out of range 0..{self.n - 1}")
            out += [(cx, cz) for cz in range(z0, z1 + 1) for cx in range(x0, x1 + 1)]
        return sorted(set(out), key=lambda k: (k[1], k[0]))


def stem(cx: int, cz: int) -> str:
    return f"chunk_{cx:02d}_{cz:02d}"


# ------------------------------------------------------------ height grid --
class HeightGrid:
    """The global node grid of heights (float32 metres), row 0 = north."""

    def __init__(self, cfg: Config, h: np.ndarray):
        assert h.shape == (cfg.nodes, cfg.nodes), h.shape
        self.cfg, self.h = cfg, h
        self.step, self.half = cfg.step, cfg.half

    @classmethod
    def load(cls, cfg: Config, which: str = "conformed") -> "HeightGrid":
        path = cfg.work_dir / f"height_{which}.npy"
        if not path.is_file():
            raise FileNotFoundError(f"{path} is missing: run tools/build_oran_park_terrain.py first")
        return cls(cfg, np.load(path, mmap_mode="r"))

    def sample(self, x, z) -> np.ndarray:
        """Bilinear height at game x / z (clamped to the square)."""
        n = self.cfg.nodes - 1
        fx = np.clip((np.asarray(x, dtype=np.float64) + self.half) / self.step, 0, n)
        fz = np.clip((np.asarray(z, dtype=np.float64) + self.half) / self.step, 0, n)
        ix = np.minimum(fx.astype(np.int64), n - 1)
        iz = np.minimum(fz.astype(np.int64), n - 1)
        tx, tz = fx - ix, fz - iz
        h = self.h
        return (h[iz, ix] * (1 - tx) * (1 - tz) + h[iz, ix + 1] * tx * (1 - tz)
                + h[iz + 1, ix] * (1 - tx) * tz + h[iz + 1, ix + 1] * tx * tz)

    def tile(self, cx: int, cz: int) -> np.ndarray:
        """(px + 1)^2 view of one chunk, border nodes shared with the neighbours."""
        px = self.cfg.px
        return self.h[cz * px:(cz + 1) * px + 1, cx * px:(cx + 1) * px + 1]


# ---------------------------------------------------------------- OSM cache --
def load_osm(cfg: Config, *, quiet: bool = False) -> dict:
    """Parsed clip ({"ways", "areas", "nodes"}, see mapdata_osm), cached as a pickle."""
    import mapdata_osm
    clip = cfg.p(cfg.raw["osm"]["clip"])
    overpass = cfg.raw_dir / "osm" / "oran_park_overpass.json"
    src = clip if clip.is_file() else overpass
    if not src.is_file():
        raise FileNotFoundError(f"{clip} is missing: run tools/fetch_oran_park_osm.sh first")
    cache = cfg.work_dir / "osm_parsed.pkl"
    if cache.is_file() and cache.stat().st_mtime > src.stat().st_mtime:
        with open(cache, "rb") as f:
            return pickle.load(f)
    if not quiet:
        common.log(f"parsing {src.name} ...")
    data = mapdata_osm.parse_overpass([src]) if src.suffix == ".json" \
        else mapdata_osm.read_pbf(src, cfg.envelope_wsen())
    with open(cache, "wb") as f:
        pickle.dump(data, f, protocol=pickle.HIGHEST_PROTOCOL)
    return data


def hash01(*parts) -> float:
    """Deterministic value in [0, 1) from any hashable parts (stable across runs and machines)."""
    import hashlib
    d = hashlib.blake2b("|".join(str(p) for p in parts).encode(), digest_size=8).digest()
    return int.from_bytes(d, "little") / 2.0 ** 64


if __name__ == "__main__":
    c = Config()
    e0, n0 = c.origin_en
    print(f"origin {c.raw['origin_lonlat']} -> E {e0:.3f} N {n0:.3f} ({c.crs})")
    print("square E/N:", [round(v, 3) for v in c.square_en()])
    print("envelope WSEN:", [round(v, 5) for v in c.envelope_wsen()])
    import json
    print(json.dumps(c.distortion_report(), indent=1))
