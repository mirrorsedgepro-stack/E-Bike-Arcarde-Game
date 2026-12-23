"""Constants and raster helpers shared by the Tokyo numpy scripts."""
import numpy as np

ROAD_Y = 1.392            # source height of the asphalt surface
JUNK_PREFIXES = ("lod4_room0",)
GROUND_MAX_Y = 0.36       # faces entirely below this are "ground" (rideable)
SLAB_TOP = 2.0            # obstacles are detected between GROUND_MAX_Y and this
TREE_SLAB_TOP = 0.9       # ... for trees (canopies start at ~0.95 m: ride under them)
TREE_SOLID_H = 2.2
CELL = 0.2
FLATTEN_BELOW = 0.05      # relief below 5 cm (paint, tactile strips) is squashed ...
FLATTEN_GAIN = 0.25       # ... to a quarter so ray wheels do not rattle over markings
KERB_H = 0.085            # footpath slab height above the asphalt (measured)

SURFACE_NAMES = ["DryAsphalt", "WetAsphalt", "PaintMetal", "PumpTarmac", "Hardpack",
                 "Gravel", "Mud", "Sand", "Grass", "Wood"]
# Source material name -> ebike::Surface id for rideable faces. First match wins
# (substring, case-insensitive); DEFAULT_SURFACE applies to anything else.
SURFACE_RULES = [
    ("asphalt", 0), ("graphite", 0), ("rubber", 0),
    ("paint", 2), ("tactile", 2), ("aluminium", 2), ("solar glass", 2),
    ("shrub", 8), ("leaves", 8), ("grass", 8),
    ("tiles", 3), ("paver", 3), ("pavement", 3), ("concrete", 3), ("precast", 3),
    ("granite", 3), ("terracotta", 3), ("porcelain", 3),
]
DEFAULT_SURFACE = 3
SOLID_SURFACE = 0


def surface_for(material):
    low = material.lower()
    for key, sid in SURFACE_RULES:
        if key in low:
            return sid
    return DEFAULT_SURFACE


def split_ground(t):
    """(rideable tris, other tris) of an (n,3,3) array with y = 0 at the street."""
    ymax = t[:, :, 1].max(1)
    n = np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])
    area2 = np.linalg.norm(n, axis=1)
    ny = np.divide(n[:, 1], area2, out=np.zeros_like(area2), where=area2 > 1e-12)
    low = ymax <= GROUND_MAX_Y
    floor = low & (ny > 0.5) & (ymax > -0.005)
    riser = low & (np.abs(ny) <= 0.5) & (ymax > 0.004) & (area2 > 1e-10)
    return t[floor | riser], t[~low]


def sample_points(tris, spacing):
    """Points covering each triangle at <= spacing; returns (points, tri_index)."""
    if len(tris) == 0:
        return np.zeros((0, 3)), np.zeros(0, int)
    e = np.stack([np.linalg.norm(tris[:, 1] - tris[:, 0], axis=1),
                  np.linalg.norm(tris[:, 2] - tris[:, 1], axis=1),
                  np.linalg.norm(tris[:, 0] - tris[:, 2], axis=1)], 1).max(1)
    k = np.clip(np.ceil(e / spacing).astype(int), 1, 900)
    pts, ids = [], []
    for kv in np.unique(k):
        sel = np.nonzero(k == kv)[0]
        i, j = np.meshgrid(np.arange(kv + 1), np.arange(kv + 1), indexing="ij")
        m = (i + j) <= kv
        u = (i[m] / kv)[None, :, None]
        v = (j[m] / kv)[None, :, None]
        t = tris[sel]
        p = t[:, None, 0] * (1 - u - v) + t[:, None, 1] * u + t[:, None, 2] * v
        pts.append(p.reshape(-1, 3))
        ids.append(np.repeat(sel, m.sum()))
    return np.concatenate(pts), np.concatenate(ids)


def flood_outside(occ):
    """Cells reachable from the border through free cells (4-neighbour)."""
    h, w = occ.shape
    pad = np.zeros((h + 2, w + 2), bool)
    pad[1:-1, 1:-1] = occ
    reach = np.zeros_like(pad)
    reach[0, :] = reach[-1, :] = reach[:, 0] = reach[:, -1] = True
    while True:
        grow = reach.copy()
        grow[1:, :] |= reach[:-1, :]
        grow[:-1, :] |= reach[1:, :]
        grow[:, 1:] |= reach[:, :-1]
        grow[:, :-1] |= reach[:, 1:]
        grow &= ~pad
        if (grow == reach).all():
            break
        reach = grow
    return reach[1:-1, 1:-1].copy()


def label(mask):
    """4-connected component labels (0 = empty)."""
    lab = np.zeros(mask.shape, np.int32)
    cur = 0
    h, w = mask.shape
    for y0, x0 in zip(*np.nonzero(mask)):
        if lab[y0, x0]:
            continue
        cur += 1
        stack = [(y0, x0)]
        lab[y0, x0] = cur
        while stack:
            y, x = stack.pop()
            for yy, xx in ((y - 1, x), (y + 1, x), (y, x - 1), (y, x + 1)):
                if 0 <= yy < h and 0 <= xx < w and mask[yy, xx] and not lab[yy, xx]:
                    lab[yy, xx] = cur
                    stack.append((yy, xx))
    return lab, cur


def rectangles(mask):
    """Greedy decomposition of a boolean mask into rectangles (y0, x0, y1, x1), exclusive end."""
    m = mask.copy()
    out = []
    h, w = m.shape
    for y in range(h):
        x = 0
        while x < w:
            if not m[y, x]:
                x += 1
                continue
            x1 = x
            while x1 < w and m[y, x1]:
                x1 += 1
            y1 = y + 1
            while y1 < h and m[y1, x:x1].all():
                y1 += 1
            m[y:y1, x:x1] = False
            out.append((y, x, y1, x1))
            x = x1
    return out
