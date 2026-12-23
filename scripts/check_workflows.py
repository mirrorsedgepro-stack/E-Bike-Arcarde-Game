#!/usr/bin/env python3
"""Static checks on .github/workflows/*.yml (run by scripts/ci.sh lint).

Not a replacement for actionlint (used instead when it is on PATH): this
parses the YAML and enforces the repository's own rules:

* top-level `permissions` is exactly {contents: read}; no job widens it
* every `uses:` is pinned to a 40-hex commit SHA
* no `secrets.` reference and no `pull_request_target` trigger
* every job has `runs-on`, `timeout-minutes` and non-empty `steps`
* every `scripts/...` file named in a `run:` line exists and is executable
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SHA_PIN = re.compile(r"^[\w.-]+/[\w./-]+@[0-9a-f]{40}$")
SCRIPT_REF = re.compile(r"(?<![\w/.-])((?:scripts|deploy|tools|game/tests)/[\w./-]+\.(?:sh|py))")


def check_file(path: Path) -> list[str]:
    import yaml  # PyYAML; imported here so --help works without it

    errors: list[str] = []
    text = path.read_text(encoding="utf-8")
    try:
        doc = yaml.safe_load(text)
    except yaml.YAMLError as exc:
        return [f"YAML does not parse: {exc}"]
    if not isinstance(doc, dict):
        return ["top level is not a mapping"]
    # PyYAML reads the bare key `on` as boolean True (YAML 1.1).
    triggers = doc.get("on", doc.get(True))
    if triggers is None:
        errors.append("no `on:` triggers")
    elif "pull_request_target" in (triggers if isinstance(triggers, (dict, list)) else [triggers]):
        errors.append("pull_request_target is not allowed")
    if doc.get("permissions") != {"contents": "read"}:
        errors.append("top-level permissions must be exactly {contents: read}")
    if re.search(r"\bsecrets\.", text):
        errors.append("workflow references secrets")
    jobs = doc.get("jobs")
    if not isinstance(jobs, dict) or not jobs:
        return errors + ["no jobs"]
    for name, job in jobs.items():
        where = f"job {name}"
        if not isinstance(job, dict):
            errors.append(f"{where}: not a mapping")
            continue
        for key in ("runs-on", "timeout-minutes"):
            if key not in job:
                errors.append(f"{where}: missing {key}")
        if "permissions" in job and job["permissions"] not in ({"contents": "read"}, {}):
            errors.append(f"{where}: widens permissions")
        steps = job.get("steps")
        if not isinstance(steps, list) or not steps:
            errors.append(f"{where}: no steps")
            continue
        for index, step in enumerate(steps):
            sw = f"{where} step {index + 1}"
            if not isinstance(step, dict) or ("uses" in step) == ("run" in step):
                errors.append(f"{sw}: needs exactly one of uses / run")
                continue
            if "uses" in step and not SHA_PIN.match(str(step["uses"])):
                errors.append(f"{sw}: `{step['uses']}` is not pinned to a commit SHA")
            for ref in SCRIPT_REF.findall(str(step.get("run", ""))):
                target = ROOT / ref
                if not target.is_file():
                    errors.append(f"{sw}: {ref} does not exist")
                elif ref.endswith(".sh") and not os.access(target, os.X_OK):
                    errors.append(f"{sw}: {ref} is not executable")
    return errors


def check_text(path: Path) -> list[str]:
    """The checks that need no YAML parser."""
    errors: list[str] = []
    text = path.read_text(encoding="utf-8")
    if re.search(r"\bsecrets\.", text):
        errors.append("workflow references secrets")
    if "pull_request_target" in text:
        errors.append("pull_request_target is not allowed")
    if not re.search(r"^permissions:\n  contents: read\n(?!  )", text, re.M):
        errors.append("top-level permissions must be exactly {contents: read}")
    for match in re.finditer(r"^\s*(?:- )?uses:\s*(\S+)", text, re.M):
        if not SHA_PIN.match(match.group(1)):
            errors.append(f"`{match.group(1)}` is not pinned to a commit SHA")
    return errors


def main() -> int:
    files = sorted((ROOT / ".github" / "workflows").glob("*.y*ml"))
    if not files:
        print("check_workflows: no workflow files")
        return 0
    try:
        import yaml  # noqa: F401
        have_yaml = True
    except ImportError:
        have_yaml = False
        print("check_workflows: PyYAML is not installed, text checks only")
    failed = False
    for path in files:
        errors = check_file(path) if have_yaml else check_text(path)
        for error in errors:
            print(f"{path.relative_to(ROOT)}: {error}", file=sys.stderr)
        failed = failed or bool(errors)
    actionlint = shutil.which("actionlint")
    if actionlint:
        result = subprocess.run([actionlint, *map(str, files)], cwd=ROOT, check=False)
        failed = failed or result.returncode != 0
        print("check_workflows: actionlint ran")
    else:
        print("check_workflows: actionlint not on PATH, YAML + repository rules only")
    if failed:
        return 1
    print(f"check_workflows: {len(files)} workflow file(s) ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
