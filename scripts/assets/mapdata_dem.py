"""Elevation sources for build_map_data.py.

Two kinds of source, used in this priority order per sample:
  1. GeoTIFFs dropped by the user (ELVIS / NSW Spatial Services LiDAR DEMs),
     any projected or geographic CRS, finest pixel size first;
  2. the automated fallback: Copernicus DEM GLO-30 (30 m, a *surface* model)
     from the AWS Open Data bucket, no login.

Raster access goes through GDAL's Python binding when present (pacman:
python-gdal) and through rasterio otherwise (venv). Resampling is done here
with numpy (bilinear) after projecting the target points with pyproj, so the
two backends only have to read a pixel window.
"""
from __future__ import annotations

import math
from pathlib import Path

import numpy as np
import pyproj

import common
from common import FetchError, log, warn

GLO30_URL = ("https://copernicus-dem-30m.s3.amazonaws.com/"
             "Copernicus_DSM_COG_10_{lat}_00_{lon}_00_DEM/Copernicus_DSM_COG_10_{lat}_00_{lon}_00_DEM.tif")
GLO30_LABEL = "copernicus_glo30_fallback"
GLO30_CREDIT = ("Contains modified Copernicus DEM GLO-30 data: © DLR e.V. 2010-2014 and © Airbus Defence and "
                "Space GmbH 2014-2018 provided under COPERNICUS by the European Union and ESA; all rights reserved")


def backend_name() -> str:
    try:
        from osgeo import gdal  # noqa: F401
        return "gdal"
    except ImportError:
        pass
    try:
        import rasterio  # noqa: F401
        return "rasterio"
    except ImportError:
        return "none"


class Raster:
    """A north-up single-band raster opened lazily for window reads."""

    def __init__(self, path: Path, label: str):
        self.path, self.label = Path(path), label
        be = backend_name()
        if be == "gdal":
            from osgeo import gdal
            gdal.UseExceptions()
            self._ds = gdal.Open(str(path))
            self.gt = self._ds.GetGeoTransform()
            self.width, self.height = self._ds.RasterXSize, self._ds.RasterYSize
            band = self._ds.GetRasterBand(1)
            self.nodata = band.GetNoDataValue()
            wkt = self._ds.GetProjection()
            self._read = lambda c, r, w, h: band.ReadAsArray(int(c), int(r), int(w), int(h))
        elif be == "rasterio":
            import rasterio
            from rasterio.windows import Window
            self._ds = rasterio.open(path)
            t = self._ds.transform
            self.gt = (t.c, t.a, t.b, t.f, t.d, t.e)
            self.width, self.height = self._ds.width, self._ds.height
            self.nodata = self._ds.nodata
            wkt = self._ds.crs.to_wkt() if self._ds.crs else ""
            self._read = lambda c, r, w, h: self._ds.read(1, window=Window(int(c), int(r), int(w), int(h)))
        else:
            raise RuntimeError("no raster backend: install python-gdal (pacman) or rasterio (venv)")
        if not wkt:
            raise ValueError(f"{path.name}: no coordinate reference system in the file")
        if abs(self.gt[2]) > 1e-12 or abs(self.gt[4]) > 1e-12:
            raise ValueError(f"{path.name}: rotated rasters are not supported; gdalwarp it north-up first")
        self.crs = pyproj.CRS.from_wkt(wkt)
        # Pixel size in metres, for ordering sources fine -> coarse.
        self.pixel_m = abs(self.gt[1]) * (111_320.0 if self.crs.is_geographic else 1.0)
        self.bounds = (self.gt[0], self.gt[3] + self.gt[5] * self.height,
                       self.gt[0] + self.gt[1] * self.width, self.gt[3])
        self._tf: dict[str, pyproj.Transformer] = {}

    def transformer(self, src_crs: pyproj.CRS) -> pyproj.Transformer:
        key = src_crs.to_string()
        if key not in self._tf:
            self._tf[key] = pyproj.Transformer.from_crs(src_crs, self.crs, always_xy=True)
        return self._tf[key]

    def sample(self, e: np.ndarray, n: np.ndarray, src_crs: pyproj.CRS) -> np.ndarray:
        """Bilinear heights at points (e, n) given in src_crs; NaN outside / nodata."""
        x, y = self.transformer(src_crs).transform(e, n)
        x, y = np.asarray(x, dtype=np.float64), np.asarray(y, dtype=np.float64)
        col = (x - self.gt[0]) / self.gt[1] - 0.5   # pixel-centre coordinates
        row = (y - self.gt[3]) / self.gt[5] - 0.5
        out = np.full(col.shape, np.nan, dtype=np.float32)
        inside = (col >= -0.5) & (col <= self.width - 0.5) & (row >= -0.5) & (row <= self.height - 0.5)
        if not inside.any():
            return out
        c0 = max(0, int(math.floor(col[inside].min())) - 1)
        c1 = min(self.width, int(math.ceil(col[inside].max())) + 2)
        r0 = max(0, int(math.floor(row[inside].min())) - 1)
        r1 = min(self.height, int(math.ceil(row[inside].max())) + 2)
        if c1 - c0 < 1 or r1 - r0 < 1:
            return out
        win = np.asarray(self._read(c0, r0, c1 - c0, r1 - r0), dtype=np.float32)
        if self.nodata is not None:
            win = np.where(win == np.float32(self.nodata), np.nan, win)
        win = np.where(win < -1000.0, np.nan, win)  # stray sentinel values
        cc = np.clip(col[inside] - c0, 0.0, win.shape[1] - 1.0)
        rr = np.clip(row[inside] - r0, 0.0, win.shape[0] - 1.0)
        ci = np.minimum(cc.astype(np.int64), max(win.shape[1] - 2, 0))
        ri = np.minimum(rr.astype(np.int64), max(win.shape[0] - 2, 0))
        cj = np.minimum(ci + 1, win.shape[1] - 1)
        rj = np.minimum(ri + 1, win.shape[0] - 1)
        fx, fy = (cc - ci).astype(np.float32), (rr - ri).astype(np.float32)
        top = win[ri, ci] * (1 - fx) + win[ri, cj] * fx
        bot = win[rj, ci] * (1 - fx) + win[rj, cj] * fx
        out[inside] = top * (1 - fy) + bot * fy
        return out


def find_user_dems(dem_dir: Path) -> list[Raster]:
    """GeoTIFFs dropped in dem_dir (ELVIS deliveries), finest first."""
    rasters = []
    if dem_dir and dem_dir.is_dir():
        for p in sorted(list(dem_dir.rglob("*.tif")) + list(dem_dir.rglob("*.tiff"))):
            try:
                rasters.append(Raster(p, f"user:{p.name}"))
            except Exception as e:  # unreadable or CRS-less file: say so and carry on
                warn(f"skipping DEM {p}: {e}")
    rasters.sort(key=lambda r: r.pixel_m)
    return rasters


def glo30_tile_name(lat_floor: int, lon_floor: int) -> tuple[str, str]:
    lat = f"{'S' if lat_floor < 0 else 'N'}{abs(lat_floor):02d}"
    lon = f"{'W' if lon_floor < 0 else 'E'}{abs(lon_floor):03d}"
    return lat, lon


def fetch_glo30(lonlat_bounds: tuple[float, float, float, float], cache: Path, dry_run: bool = False) -> list[Raster]:
    """Download the 1-degree GLO-30 tiles covering (west, south, east, north)."""
    w, s, e, n = lonlat_bounds
    out = []
    for lat in range(math.floor(s), math.floor(n) + 1):
        for lon in range(math.floor(w), math.floor(e) + 1):
            la, lo = glo30_tile_name(lat, lon)
            url = GLO30_URL.format(lat=la, lon=lo)
            dest = cache / "dem" / "glo30" / url.rsplit("/", 1)[-1]
            if dry_run:
                log(f"  would fetch fallback DEM tile {dest.name}")
                continue
            try:
                common.download(url, dest)
            except FetchError as err:
                if "HTTP 404" in str(err):
                    log(f"  no GLO-30 tile {la} {lo} (open ocean): treated as sea level")
                    continue
                raise
            out.append(Raster(dest, GLO30_LABEL))
    return out


def sample_sources(rasters: list[Raster], e: np.ndarray, n: np.ndarray, src_crs: pyproj.CRS):
    """Compose all sources. -> (heights with NaN where nothing covers, {label: fraction})."""
    h = np.full(e.shape, np.nan, dtype=np.float32)
    used: dict[str, float] = {}
    for r in rasters:
        todo = np.isnan(h)
        if not todo.any():
            break
        part = r.sample(e[todo], n[todo], src_crs)
        got = ~np.isnan(part)
        if got.any():
            idx = np.flatnonzero(todo)[got]
            h.flat[idx] = part[got]
            label = "elvis_user_dem" if r.label.startswith("user:") else r.label
            used[label] = used.get(label, 0.0) + float(got.sum()) / h.size
    return h, used
