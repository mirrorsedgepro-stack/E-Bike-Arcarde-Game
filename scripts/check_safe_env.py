#!/usr/bin/env python3
"""check_safe_env.py — no script may start the game or a virtual compositor
outside scripts/lib/safe_env.sh.

    scripts/check_safe_env.py                 # every shell script of the repository
    scripts/check_safe_env.py FILE.sh ...     # only these (the allowlist still applies)

Run by scripts/lint.sh and as the "script safety" suite of scripts/tests.manifest.
Why: a test or tool that starts `kwin_wayland --virtual` with the player's
XDG_CONFIG_HOME rewrites ~/.config/kwinoutputconfig.json, one that starts the
game with the player's (or a relative) XDG_DATA_HOME writes into
~/.local/share/godot/app_userdata/E-Bike Sim/, and one without
EBIKE_NO_HAPTICS=1 rumbles the controller on the desk.

Rules, per shell script (comment lines are ignored):
  compositor   `kwin_wayland --...` is started only by ebike_start_kwin
  launch       a script that runs the engine, the game or a packaged build
               sources scripts/lib/safe_env.sh
  xdg          XDG_DATA_HOME / XDG_CONFIG_HOME / XDG_CACHE_HOME are assigned
               only through ebike_use_home / ebike_run_in_home (absolute paths)
  trap         a script that sources the helper and sets its own EXIT trap
               calls ebike_safe_cleanup
  haptics      EBIKE_NO_HAPTICS is never unset or set to something else

The check is textual: it catches the ways these scripts are written here, not
every way a shell can start a process. Exit code 0 = clean, 1 = findings.
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HELPER = "scripts/lib/safe_env.sh"

# path (or "dir/" prefix) -> (rules it is exempt from, why)
ALL = ("compositor", "launch", "xdg", "trap", "haptics")
ALLOW = {
    HELPER: (ALL, "the helper itself"),
    "scripts/perf_bench.sh": (ALL, "benchmark runner, has its own handling"),
    "game/tests/soak_test.sh": (ALL, "soak runner, has its own handling"),
    "deploy/": (ALL, "dedicated server deployment: runs on the server with its own state folder"),
    "scripts/desktop-shortcut.sh": (ALL, "player-facing: installs and imports the build the player starts"),
    "scripts/install-desktop.sh": (ALL, "player-facing: menu entry of a packaged build"),
    "scripts/user-todo.sh": (ALL, "player-facing: starts the game for the person at the desk"),
    "scripts/test_desktop_shortcut.sh": (("xdg",), "builds a whole fake HOME (absolute, under mktemp) for the shortcut scripts"),
}

ENGINE = r'(?:"\$\{?GODOT(?:_ABS)?\}?"|\$\{?GODOT(?:_ABS)?\}?)'
RE_COMPOSITOR = re.compile(r'\bkwin_wayland\s+-')
RE_LAUNCH = [
    re.compile(ENGINE + r'\s+(?:--?[a-z]|"\$\{|res://)'),                                   # "${GODOT}" --path ...
    re.compile(r'(?:^|[;&|(]\s*|\b(?:exec|env|timeout\s+\S+)\s+)godot\s+(?:--?[a-z]|res://)'),  # godot --path ...
    re.compile(r'ebike-sim\.(?:sh|x86_64)"?\s+(?:--?[a-z]|"\$)'),                           # a packaged build
    re.compile(r'entry_exec\b'),                                                             # the Exec= of a desktop entry
]
RE_XDG = re.compile(r'\bXDG_(?:DATA|CONFIG|CACHE)_HOME=')
RE_SOURCE = re.compile(r'^\s*(?:source|\.)\s+\S*scripts/lib/safe_env\.sh"?\s*$', re.M)
RE_EXIT_TRAP = re.compile(r'^\s*trap\s+.*\bEXIT\b', re.M)
RE_HAPTICS = re.compile(r'unset\s+(?:\S+\s+)*EBIKE_NO_HAPTICS\b|\bEBIKE_NO_HAPTICS=(?!1\b)')


def exempt(path: str) -> tuple:
    for key, (rules, _why) in ALLOW.items():
        if path == key or (key.endswith("/") and path.startswith(key)):
            return rules
    return ()


def repo_scripts() -> list:
    try:
        out = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.sh"],
                             cwd=ROOT, capture_output=True, check=True).stdout
        files = [f for f in out.decode().split("\0") if f]
    except (OSError, subprocess.CalledProcessError):
        skip = ("build/", "assets_cache/", "raw_data/", "game/.godot/", "game/addons/")
        files = [str(p.relative_to(ROOT)) for p in ROOT.rglob("*.sh")]
        files = [f for f in files if not f.startswith(skip)]
    return sorted(f for f in files if (ROOT / f).is_file())


def check(path: str, text: str) -> list:
    skip = exempt(path)
    code = [(n, line) for n, line in enumerate(text.splitlines(), 1) if not line.lstrip().startswith("#")]
    body = "\n".join(line for _, line in code)
    sourced = bool(RE_SOURCE.search(body))
    found = []

    def first(regexes):
        for n, line in code:
            if any(r.search(line) for r in regexes):
                return n
        return 0

    if "compositor" not in skip:
        n = first([RE_COMPOSITOR])
        if n:
            found.append((n, "starts kwin_wayland itself; use ebike_start_kwin from " + HELPER))
    if "launch" not in skip and not sourced:
        n = first(RE_LAUNCH)
        if n:
            found.append((n, "starts the engine or the game without sourcing " + HELPER))
    if "xdg" not in skip:
        n = first([RE_XDG])
        if n:
            found.append((n, "assigns an XDG_*_HOME folder itself; use ebike_use_home or ebike_run_in_home"))
    if "trap" not in skip and sourced and RE_EXIT_TRAP.search(body) and "ebike_safe_cleanup" not in body:
        found.append((first([RE_EXIT_TRAP]), "has its own EXIT trap that does not call ebike_safe_cleanup"))
    if "haptics" not in skip:
        n = first([RE_HAPTICS])
        if n:
            found.append((n, "turns EBIKE_NO_HAPTICS off"))
    return found


def main(argv: list) -> int:
    if argv and argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    files = argv or repo_scripts()
    bad = 0
    for f in files:
        p = Path(f)
        rel = str(p.resolve().relative_to(ROOT)) if p.resolve().is_relative_to(ROOT) else f
        try:
            text = (p if p.is_absolute() else Path.cwd() / p).read_text(errors="replace") if argv else (ROOT / f).read_text(errors="replace")
        except OSError as err:
            print(f"{f}: cannot read ({err})")
            bad += 1
            continue
        for line, what in check(rel, text):
            print(f"{rel}:{line}: {what}")
            bad += 1
    if bad:
        print(f"SAFE ENV CHECK: FAIL ({bad} finding(s) in {len(files)} scripts; see {HELPER})")
        return 1
    print(f"SAFE ENV CHECK: PASS ({len(files)} scripts)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
