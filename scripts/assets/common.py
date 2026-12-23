"""Shared helpers for the Phase 0 asset scripts (stdlib only).

Polite, resumable HTTP downloads with size / checksum verification, plus the
path conventions every fetch script uses:

    <repo>/assets_cache/downloads/...   raw third-party downloads (git-ignored)
    <dest>/textures|hdri|vfx|models|map_data/...   processed, engine-ready output
    <dest> defaults to <repo>/game/assets  (maps to res://assets)
"""
from __future__ import annotations

import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent.parent
DEFAULT_DEST = REPO_ROOT / "game" / "assets"
DEFAULT_CACHE = REPO_ROOT / "assets_cache"

# Generic and descriptive, as the APIs ask for; deliberately no personal data.
USER_AGENT = "ebike-sim-asset-pipeline/0.1 (open-source game asset fetch script; python-urllib)"

# Minimum seconds between two requests to the same host.
RATE_LIMIT_S = {
    "default": 0.5,
    "overpass-api.de": 5.0,
    "ambientcg.com": 1.0,
    "api.polyhaven.com": 0.5,
    "opengameart.org": 2.0,
}
_last_request: dict[str, float] = {}


class FetchError(RuntimeError):
    pass


def log(msg: str) -> None:
    print(msg, flush=True)


def warn(msg: str) -> None:
    print(f"warning: {msg}", file=sys.stderr, flush=True)


def human(n: float | int | None) -> str:
    if n is None:
        return "?"
    n = float(n)
    for unit in ("B", "KiB", "MiB", "GiB"):
        if abs(n) < 1024.0 or unit == "GiB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024.0
    return f"{n:.1f} GiB"


def _throttle(url: str) -> None:
    host = urllib.parse.urlsplit(url).netloc
    gap = RATE_LIMIT_S.get(host, RATE_LIMIT_S["default"])
    last = _last_request.get(host)
    if last is not None:
        wait = gap - (time.monotonic() - last)
        if wait > 0:
            time.sleep(wait)
    _last_request[host] = time.monotonic()


def _open(url: str, headers: dict | None = None, data: bytes | None = None, timeout: float = 60.0):
    _throttle(url)
    req = urllib.request.Request(url, data=data, headers={"User-Agent": USER_AGENT, **(headers or {})})
    return urllib.request.urlopen(req, timeout=timeout)


def http_get(url: str, *, data: bytes | None = None, timeout: float = 60.0, retries: int = 3) -> bytes:
    """GET (or POST when data is given) a small document with retry and back-off."""
    delay = 2.0
    for attempt in range(1, retries + 1):
        try:
            with _open(url, data=data, timeout=timeout) as r:
                return r.read()
        except urllib.error.HTTPError as e:
            # 429 / 5xx are worth retrying; everything else is a real answer.
            if e.code not in (429, 500, 502, 503, 504) or attempt == retries:
                raise FetchError(f"HTTP {e.code} for {url}") from e
        except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
            if attempt == retries:
                raise FetchError(f"{e} for {url}") from e
        time.sleep(delay)
        delay *= 3
    raise FetchError(f"unreachable: {url}")


def http_json(url: str, **kw):
    return json.loads(http_get(url, **kw).decode("utf-8"))


def file_digest(path: Path, algo: str = "md5") -> str:
    h = hashlib.new(algo)
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def verify_file(path: Path, size: int | None = None, md5: str | None = None, sha256: str | None = None) -> str | None:
    """Return None when the file matches everything that is known, else the reason."""
    if not path.is_file():
        return "missing"
    actual = path.stat().st_size
    if size is not None and actual != int(size):
        return f"size {actual} != expected {size}"
    if md5 and file_digest(path, "md5") != md5.lower():
        return "md5 mismatch"
    if sha256 and file_digest(path, "sha256") != sha256.lower():
        return "sha256 mismatch"
    if size is None and not md5 and not sha256 and actual == 0:
        return "empty file"
    return None


def download(url: str, dest: Path, *, size: int | None = None, md5: str | None = None,
             sha256: str | None = None, retries: int = 4, quiet: bool = False) -> bool:
    """Download url to dest, resuming a partial `.part` file with a Range request.

    Idempotent: returns False (nothing fetched) when dest already verifies.
    Raises FetchError when the result does not match size / checksum.
    """
    dest = Path(dest)
    if verify_file(dest, size, md5, sha256) is None:
        if not quiet:
            log(f"  ok (cached)  {dest.name}  {human(dest.stat().st_size)}")
        return False
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    delay = 2.0
    for attempt in range(1, retries + 1):
        have = part.stat().st_size if part.exists() else 0
        if size is not None and have > int(size):
            part.unlink()
            have = 0
        try:
            if size is None or have < int(size):
                headers = {"Range": f"bytes={have}-"} if have else {}
                with _open(url, headers=headers, timeout=120.0) as r:
                    resumed = have and r.status == 206
                    if have and not resumed:
                        have = 0  # server ignored the range: start again
                    with open(part, "ab" if resumed else "wb") as f:
                        for block in iter(lambda: r.read(1 << 18), b""):
                            f.write(block)
            problem = verify_file(part, size, md5, sha256)
            if problem is None:
                os.replace(part, dest)
                if not quiet:
                    log(f"  downloaded   {dest.name}  {human(dest.stat().st_size)}")
                return True
            if "mismatch" in problem or "!=" in problem:
                # A complete-but-wrong file cannot be resumed.
                if size is None or part.stat().st_size >= int(size):
                    part.unlink(missing_ok=True)
            raise FetchError(f"{dest.name}: {problem}")
        except urllib.error.HTTPError as e:
            if e.code == 416:  # range not satisfiable: stale partial
                part.unlink(missing_ok=True)
            elif e.code not in (429, 500, 502, 503, 504):
                raise FetchError(f"HTTP {e.code} for {url}") from e
            err: Exception = e
        except (urllib.error.URLError, TimeoutError, ConnectionError, FetchError) as e:
            err = e
        if attempt == retries:
            raise FetchError(f"giving up on {url}: {err}")
        warn(f"{dest.name}: {err}; retry {attempt}/{retries - 1} in {delay:.0f}s")
        time.sleep(delay)
        delay *= 2
    return False


def load_json(path: Path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def save_json(path: Path, obj, *, compact: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        if compact:
            json.dump(obj, f, separators=(",", ":"), ensure_ascii=False)
        else:
            json.dump(obj, f, indent=2, ensure_ascii=False)
            f.write("\n")
    os.replace(tmp, path)


def res_path(dest_root: Path, file: Path, res_prefix: str = "res://assets") -> str:
    """Map a file under the destination root to its Godot resource path."""
    rel = Path(file).resolve().relative_to(Path(dest_root).resolve())
    return f"{res_prefix.rstrip('/')}/{rel.as_posix()}"


def add_common_args(p) -> None:
    p.add_argument("--dest", type=Path, default=DEFAULT_DEST,
                   help="output root that maps to res://assets (default: game/assets)")
    p.add_argument("--cache", type=Path, default=DEFAULT_CACHE,
                   help="raw download cache (default: assets_cache/, git-ignored)")
    p.add_argument("--res-prefix", default="res://assets",
                   help="Godot path the --dest directory is mounted at")
    p.add_argument("--dry-run", action="store_true",
                   help="query metadata and print the plan; download and write nothing")
