#!/usr/bin/env bash
# test_all.sh — run every automated suite in parallel and print a summary table.
#
#   scripts/test_all.sh                 # everything that can run here
#   scripts/test_all.sh --ci            # what CI runs: no git-ignored assets, no GPU, no perf timing
#   scripts/test_all.sh --jobs=8        # parallel suites (default: half the cores, at least 2)
#   scripts/test_all.sh --only=garage   # suites whose name contains "garage" (repeatable)
#   scripts/test_all.sh --tag=core      # only suites carrying a tag (repeatable)
#   scripts/test_all.sh --skip-tag=net  # leave out suites carrying a tag (repeatable)
#   scripts/test_all.sh --gpu           # also run suites tagged gpu (needs a display)
#   scripts/test_all.sh --list          # print the plan and exit
#   scripts/test_all.sh --verbose       # print every log, not only the failing ones
#   scripts/test_all.sh --no-import     # skip the project import step
#
# Suites are listed in scripts/tests.manifest (format documented there). A
# suite passes when its command exits 0, prints no engine error line and
# prints its pass marker. A suite that exits 0 and prints a "SKIP ..." line
# instead of its marker (assets it needs are not installed) counts as skipped. Each suite gets its own log (build/test_logs/) and
# its own XDG_DATA_HOME, so user:// saves of parallel runs cannot collide and
# the player's real save is never touched.
#
# Suites tagged `perf` (wall-clock assertions) or `alone` (real-time network
# runs that misbehave on a loaded machine) run one at a time after everything
# else has finished.
#
# Exit code: 0 = no failures, 1 = at least one suite failed, 2 = usage.
# Environment: GODOT (default tools/godot, then PATH), TEST_TIMEOUT (seconds
# per suite, default 900), EBIKE_CTEST_DIR, EBIKE_TEST_LOGS.
set -uo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="${ROOT}/scripts/tests.manifest"
LOGS="${EBIKE_TEST_LOGS:-${ROOT}/build/test_logs}"
TEST_TIMEOUT="${TEST_TIMEOUT:-900}"
ENGINE_ERROR_RE='(^|[^A-Z])(SCRIPT )?ERROR:'
SKIP_LINE_RE='^SKIP[: ]'

GODOT="${GODOT:-}"
if [[ -z "${GODOT}" ]]; then
    if [[ -x "${ROOT}/tools/godot" ]]; then GODOT="${ROOT}/tools/godot"; else GODOT="godot"; fi
fi
export GODOT ROOT
# No rumble; the runner itself (project import) gets a private home too. Every
# suite gets its own below.
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"

cores="$(nproc 2>/dev/null || echo 4)"
JOBS=$(( cores / 2 )); [[ ${JOBS} -lt 2 ]] && JOBS=2
CI=0; LIST=0; VERBOSE=0; GPU=0; IMPORT=1
ONLY=(); TAGS=(); SKIP_TAGS=()
for arg in "$@"; do
    case "${arg}" in
        --ci) CI=1 ;;
        --jobs=*) JOBS="${arg#*=}" ;;
        --only=*) ONLY+=("${arg#*=}") ;;
        --tag=*) TAGS+=("${arg#*=}") ;;
        --skip-tag=*) SKIP_TAGS+=("${arg#*=}") ;;
        --gpu) GPU=1 ;;
        --list) LIST=1 ;;
        --verbose) VERBOSE=1 ;;
        --no-import) IMPORT=0 ;;
        -h|--help) sed -n '2,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: ${arg}" >&2; exit 2 ;;
    esac
done
[[ "${JOBS}" =~ ^[0-9]+$ && ${JOBS} -ge 1 ]] || { echo "--jobs needs a positive number" >&2; exit 2; }

trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "${s}"; }
has_tag() { [[ ",$1," == *",$2,"* ]]; }

# ---- read the manifest ------------------------------------------------------
NAMES=(); TAGSOF=(); MARKERS=(); CMDS=()
while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line//[[:space:]]/}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    IFS='|' read -r f_name f_tags f_marker f_cmd <<<"${line}"
    NAMES+=("$(trim "${f_name}")")
    TAGSOF+=("$(trim "${f_tags}" | tr -d ' ')")
    MARKERS+=("$(trim "${f_marker}")")
    CMDS+=("$(trim "${f_cmd}")")
done <"${MANIFEST}"

# ---- decide what runs -------------------------------------------------------
# REASON[i] empty = run it; otherwise why it is skipped.
REASON=()
have_display=0
[[ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]] && have_display=1
for i in "${!NAMES[@]}"; do
    name="${NAMES[i]}" tags="${TAGSOF[i]}" reason=""
    if [[ ${#ONLY[@]} -gt 0 ]]; then
        hit=0
        for pat in "${ONLY[@]}"; do [[ "${name}" == *"${pat}"* ]] && hit=1; done
        [[ ${hit} -eq 0 ]] && reason="not selected"
    fi
    if [[ -z "${reason}" && ${#TAGS[@]} -gt 0 ]]; then
        hit=0
        for t in "${TAGS[@]}"; do has_tag "${tags}" "${t}" && hit=1; done
        [[ ${hit} -eq 0 ]] && reason="not selected"
    fi
    if [[ -z "${reason}" ]]; then
        for t in ${SKIP_TAGS[@]+"${SKIP_TAGS[@]}"}; do has_tag "${tags}" "${t}" && reason="--skip-tag=${t}"; done
    fi
    if [[ -z "${reason}" && ${CI} -eq 1 ]]; then
        if has_tag "${tags}" assets; then reason="needs git-ignored assets (--ci)"
        elif has_tag "${tags}" gpu; then reason="needs a GPU / display (--ci)"
        elif has_tag "${tags}" perf; then reason="wall-clock timing assertion (--ci)"
        elif has_tag "${tags}" netns; then reason="needs user namespaces (--ci)"
        fi
    fi
    if [[ -z "${reason}" ]] && has_tag "${tags}" gpu; then
        if [[ ${GPU} -eq 0 ]]; then reason="needs a GPU / display (pass --gpu)"
        elif [[ ${have_display} -eq 0 ]]; then reason="no display in this session"
        fi
    fi
    if [[ -z "${reason}" ]] && has_tag "${tags}" native; then
        [[ -f "${EBIKE_CTEST_DIR:-${ROOT}/build/template_release}/CTestTestfile.cmake" ]] \
            || reason="no CMake build tree (run scripts/build.sh)"
    fi
    if [[ -z "${reason}" && "${name}" == "shellcheck" ]]; then
        command -v shellcheck >/dev/null 2>&1 || reason="shellcheck is not installed"
    fi
    REASON+=("${reason}")
done

# Test files under game/tests that no manifest line mentions (a new test that
# nobody registered). Helpers, screenshot tools and reports are not tests.
unlisted_tests() {
    local f base
    for f in "${ROOT}"/game/tests/*_test.gd "${ROOT}"/game/tests/*_test.tscn "${ROOT}"/game/tests/*.sh; do
        [[ -e "${f}" ]] || continue
        base="$(basename "${f}")"
        [[ "${base}" == *_shots.sh ]] && continue
        [[ "${base}" == *.gd && -e "${f%.gd}.tscn" ]] && continue      # run through its scene
        grep -Fq -- "${base}" "${MANIFEST}" || echo "game/tests/${base}"
    done
}

if [[ ${LIST} -eq 1 ]]; then
    printf '%-26s %-14s %s\n' "SUITE" "TAGS" "PLAN"
    for i in "${!NAMES[@]}"; do
        [[ "${REASON[i]}" == "not selected" ]] && continue
        printf '%-26s %-14s %s\n' "${NAMES[i]}" "${TAGSOF[i]:--}" "${REASON[i]:-run}"
    done
    unlisted="$(unlisted_tests)"
    if [[ -n "${unlisted}" ]]; then
        echo
        echo "not in scripts/tests.manifest:"
        while IFS= read -r line; do echo "  ${line}"; done <<<"${unlisted}"
    fi
    exit 0
fi

mkdir -p "${LOGS}"
RUN_DIR="$(mktemp -d "${LOGS}/run.XXXXXX")"
trap 'rm -rf "${RUN_DIR}"; ebike_safe_cleanup' EXIT

needs_godot=0
for i in "${!NAMES[@]}"; do
    [[ -z "${REASON[i]}" && ( "${CMDS[i]}" == godot:* || "${CMDS[i]}" == *game/tests/* ) ]] && needs_godot=1
done
if [[ ${needs_godot} -eq 1 && ${IMPORT} -eq 1 ]]; then
    if ! "${ROOT}/scripts/import_project.sh" >"${LOGS}/import.log" 2>&1; then
        cat "${LOGS}/import.log"
        echo "test_all: project import failed" >&2
        exit 1
    fi
    if grep -Eq 'SCRIPT ERROR|Parse Error' "${LOGS}/import.log"; then
        grep -E 'SCRIPT ERROR|Parse Error' "${LOGS}/import.log" | head -20
        echo "test_all: project import printed script errors (${LOGS}/import.log)" >&2
        exit 1
    fi
fi

slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }

run_one() {   # $1 = index; writes ${RUN_DIR}/<i>.result = "<status> <seconds> <note>"
    local i="$1" name="${NAMES[$1]}" marker="${MARKERS[$1]}" cmd="${CMDS[$1]}"
    local log rc=0 t0 t1 status="PASS" note="" tmp
    log="${LOGS}/$(slug "${name}").log"
    tmp="${RUN_DIR}/tmp.${i}"
    t0="$(date +%s.%N)"
    (
        cd "${ROOT}" || exit 97
        ebike_use_home "${tmp}" || exit 97      # XDG_DATA_HOME, XDG_CONFIG_HOME, XDG_CACHE_HOME below it
        export TEST_TMP="${tmp}"
        if [[ "${cmd}" == godot:* ]]; then
            # shellcheck disable=SC2086   # the manifest's argument list is split on purpose
            exec timeout "${TEST_TIMEOUT}" "${GODOT}" --headless --audio-driver Dummy --path "${ROOT}/game" ${cmd#godot:}
        else
            exec timeout "${TEST_TIMEOUT}" bash -c "${cmd#sh:}"
        fi
    ) >"${log}" 2>&1 || rc=$?
    t1="$(date +%s.%N)"
    if [[ ${rc} -eq 124 ]]; then status="FAIL"; note="timed out after ${TEST_TIMEOUT} s"
    elif [[ ${rc} -ne 0 ]]; then status="FAIL"; note="exit code ${rc}"
    elif grep -Eq "${ENGINE_ERROR_RE}" "${log}"; then status="FAIL"; note="printed engine errors"
    elif [[ -n "${marker}" ]] && ! grep -Eq -- "${marker}" "${log}"; then
        # A suite that says SKIP and exits 0 without its pass marker skipped itself
        # (typically: the git-ignored assets it needs are not installed).
        if grep -Eq "${SKIP_LINE_RE}" "${log}"; then
            status="SKIP"; note="$(grep -Em1 "${SKIP_LINE_RE}" "${log}" | sed -E 's/^SKIP[: ]+//' | cut -c1-110)"
        else
            status="FAIL"; note="no pass marker /${marker}/"
        fi
    fi
    if [[ "${status}" == "PASS" ]] && grep -Eq "${SKIP_LINE_RE}" "${log}"; then
        note="$(grep -Ec "${SKIP_LINE_RE}" "${log}") part(s) skipped: $(grep -Em1 "${SKIP_LINE_RE}" "${log}" | sed -E 's/^SKIP[: ]+//' | cut -c1-80)"
    fi
    printf '%s %s %s\n' "${status}" "$(awk -v a="${t0}" -v b="${t1}" 'BEGIN{printf "%.1f", b-a}')" "${note}" >"${RUN_DIR}/${i}.result"
    rm -rf "${tmp}"
    echo "  ${status}  ${name}${note:+  (${note})}"
}

PAR=(); SERIAL=()
for i in "${!NAMES[@]}"; do
    [[ -n "${REASON[i]}" ]] && continue
    if has_tag "${TAGSOF[i]}" perf || has_tag "${TAGSOF[i]}" alone; then SERIAL+=("${i}"); else PAR+=("${i}"); fi
done

echo "==> ${#PAR[@]} suite(s) in parallel (-j${JOBS}), ${#SERIAL[@]} alone afterwards; logs in ${LOGS}"
T_START="$(date +%s)"
running=0
for i in ${PAR[@]+"${PAR[@]}"}; do
    run_one "${i}" &
    running=$((running + 1))
    if [[ ${running} -ge ${JOBS} ]]; then wait -n || true; running=$((running - 1)); fi
done
wait
for i in ${SERIAL[@]+"${SERIAL[@]}"}; do run_one "${i}"; done
T_END="$(date +%s)"

# ---- summary ----------------------------------------------------------------
pass=0; fail=0; skip=0
FAILED=(); SELF_SKIPPED=()
echo
printf '%-26s %-6s %8s  %s\n' "SUITE" "RESULT" "SECONDS" "NOTE"
printf '%-26s %-6s %8s  %s\n' "--------------------------" "------" "-------" "----"
for i in "${!NAMES[@]}"; do
    [[ "${REASON[i]}" == "not selected" ]] && continue
    if [[ -n "${REASON[i]}" ]]; then
        printf '%-26s %-6s %8s  %s\n' "${NAMES[i]}" "SKIP" "-" "${REASON[i]}"
        skip=$((skip + 1))
        continue
    fi
    status="FAIL"; secs="-"; note="no result recorded"
    [[ -f "${RUN_DIR}/${i}.result" ]] && read -r status secs note <"${RUN_DIR}/${i}.result"
    printf '%-26s %-6s %8s  %s\n' "${NAMES[i]}" "${status}" "${secs}" "${note}"
    case "${status}" in
        PASS) pass=$((pass + 1)) ;;
        SKIP) skip=$((skip + 1)); SELF_SKIPPED+=("${NAMES[i]}: ${note}") ;;
        *) fail=$((fail + 1)); FAILED+=("${i}") ;;
    esac
done
echo
echo "test_all: ${pass} passed, ${fail} failed, ${skip} skipped in $((T_END - T_START)) s"
if [[ ${skip} -gt 0 ]]; then
    echo "skipped:"
    for i in "${!NAMES[@]}"; do
        [[ -n "${REASON[i]}" && "${REASON[i]}" != "not selected" ]] && echo "  - ${NAMES[i]}: ${REASON[i]}"
    done
    for line in ${SELF_SKIPPED[@]+"${SELF_SKIPPED[@]}"}; do echo "  - ${line}"; done
fi

for i in "${!NAMES[@]}"; do
    [[ -n "${REASON[i]}" ]] && continue
    is_failed=0
    for f in ${FAILED[@]+"${FAILED[@]}"}; do [[ "${f}" == "${i}" ]] && is_failed=1; done
    if [[ ${VERBOSE} -eq 1 || ${is_failed} -eq 1 ]]; then
        log="${LOGS}/$(slug "${NAMES[i]}").log"
        echo
        echo "=================== ${NAMES[i]} (${log})"
        if [[ ${VERBOSE} -eq 1 ]]; then cat "${log}"; else tail -n 60 "${log}"; fi
    fi
done

[[ ${fail} -eq 0 ]]
