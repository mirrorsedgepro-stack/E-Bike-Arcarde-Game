#!/usr/bin/env bash
# lint.sh — shellcheck every shell script in the repository (tracked or new,
# never git-ignored ones), after scripts/check_safe_env.py (every script that
# starts the game or a compositor goes through scripts/lib/safe_env.sh).
# Exit code 0 = clean.
#
# scripts/** is held to "no warnings"; shell scripts elsewhere (game/tests,
# tools, deploy: owned by other work streams) to "no errors".
#
#   scripts/lint.sh            # warnings and errors fail
#   scripts/lint.sh --list     # only print the files that would be checked
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

FILES=()
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    while IFS= read -r -d '' f; do
        [[ -f "${f}" ]] && FILES+=("${f}")
    done < <(git ls-files -z --cached --others --exclude-standard -- '*.sh')
else
    # A source archive without .git (CI artefact, packaged source).
    while IFS= read -r -d '' f; do FILES+=("${f#./}"); done \
        < <(find . -name '*.sh' -not -path './build/*' -not -path './assets_cache/*' \
            -not -path './raw_data/*' -not -path './game/.godot/*' -not -path './game/addons/*' -print0)
fi

if [[ "${1:-}" == "--list" ]]; then
    printf '%s\n' "${FILES[@]}"
    exit 0
fi
# No script may start the game or a virtual compositor outside
# scripts/lib/safe_env.sh (the player's saves, desktop config and controller).
python3 "${ROOT}/scripts/check_safe_env.py" || exit 1
command -v shellcheck >/dev/null 2>&1 || { echo "lint: shellcheck is not installed" >&2; exit 3; }
echo "shellcheck ${#FILES[@]} files ($(shellcheck --version | awk '/^version:/ {print $2}'))"
STRICT=(); LOOSE=()
for f in "${FILES[@]}"; do
    if [[ "${f}" == scripts/* ]]; then STRICT+=("${f}"); else LOOSE+=("${f}"); fi
done
rc=0
[[ ${#STRICT[@]} -eq 0 ]] || shellcheck --severity=warning --shell=bash "${STRICT[@]}" || rc=1
[[ ${#LOOSE[@]} -eq 0 ]] || shellcheck --severity=error --shell=bash "${LOOSE[@]}" || rc=1
[[ ${rc} -eq 0 ]] || exit 1
echo "lint: clean"
