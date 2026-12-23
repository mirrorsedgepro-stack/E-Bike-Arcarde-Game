#!/usr/bin/env bash
# Repeatable frame-time benchmark (docs/PERFORMANCE.md).
#
#   scripts/perf_bench.sh                    all scenarios x 3 runs, rendered at 1080p in a private
#                                            virtual compositor; writes build/perf/latest.json
#   scripts/perf_bench.sh --ci               headless CPU-only variant with generous thresholds
#                                            (exit 1 when one is exceeded); writes build/perf/ci.json
#   scripts/perf_bench.sh tokyo_dusk_pursuit oran_flight     only these scenarios
#
# Options:  --runs N (default 3; --ci: 1)   --seconds S (default 20; --ci: 8)   --quality low|minipc|balanced|high
#           --scale F   --sim-thread on|off   --resolution WxH (default 1920x1080)   --out FILE
#           --legacy    A/B run with the old paths that are still in the code: inline sim tick, masked terrain
#                       cells, combined building GLBs (give it another --out)
#
# The rendered runs need kwin_wayland (--virtual) and a GPU; they do not touch the desktop session.
# Run them ALONE: the script prints the load average and warns above 2.0 - numbers taken on a busy
# machine are not comparable. Scenarios run one per process, one at a time.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT_DIR="${ROOT}/build/perf"
RUNS=3; SECONDS_ARG=20; CI=0; LEGACY=0; QUALITY=""; SCALE=""; SIM_THREAD=""; RES="1920x1080"; OUT=""
SCENARIOS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ci) CI=1; RUNS=1; SECONDS_ARG=8 ;;
        --runs) RUNS="$2"; shift ;;
        --seconds) SECONDS_ARG="$2"; shift ;;
        --quality) QUALITY="$2"; shift ;;
        --scale) SCALE="$2"; shift ;;
        --sim-thread) SIM_THREAD="$2"; shift ;;
        --resolution) RES="$2"; shift ;;
        --out) OUT="$2"; shift ;;
        --legacy) LEGACY=1 ;;
        -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}"; exit 0 ;;
        -*) echo "unknown option $1" >&2; exit 2 ;;
        *) SCENARIOS+=("$1") ;;
    esac
    shift
done
[[ ${#SCENARIOS[@]} -gt 0 ]] || SCENARIOS=(tokyo_day tokyo_dusk_pursuit oran_town oran_flight)
mkdir -p "${OUT_DIR}/runs"
[[ -n "${OUT}" ]] || OUT="${OUT_DIR}/$([[ ${CI} -eq 1 ]] && echo ci || echo latest).json"

USER_ARGS=(--seconds="${SECONDS_ARG}")
[[ -n "${QUALITY}" ]] && USER_ARGS+=(--quality="${QUALITY}")
[[ -n "${SCALE}" ]] && USER_ARGS+=(--scale="${SCALE}")
[[ -n "${SIM_THREAD}" ]] && USER_ARGS+=(--sim-thread="${SIM_THREAD}")
[[ ${LEGACY} -eq 1 ]] && USER_ARGS+=(--legacy --sim-thread=off)

LOAD="$(cut -d' ' -f1 /proc/loadavg)"
echo "perf_bench: load average ${LOAD}, $(nproc) cpus, governor $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo '?'), power profile $(powerprofilesctl get 2>/dev/null || echo '?')"
if awk -v l="${LOAD}" 'BEGIN { exit !(l > 2.0) }'; then
    echo "perf_bench: WARNING the machine is busy (load ${LOAD}); frame times will be inflated and noisy" >&2
fi

KPID=""
cleanup() { [[ -n "${KPID}" ]] && kill "${KPID}" 2>/dev/null; return 0; }
trap cleanup EXIT

if [[ ${CI} -eq 1 ]]; then
    # Generous: three to four times what the dev machine needs, so only a real regression trips them.
    USER_ARGS+=(--warm=4 --max-avg=12 --max-p99=40 --max-sim-main=8)
    RUN=("${GODOT}" --headless --audio-driver Dummy --path "${ROOT}/game")
else
    command -v kwin_wayland >/dev/null || { echo "perf_bench: kwin_wayland not found (rendered runs need it); use --ci for the headless variant" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-perf-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" >/dev/null 2>&1 &
    KPID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "perf_bench: the virtual compositor did not start" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"; unset DISPLAY
    RUN=("${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" --disable-vsync)
fi

FAIL=0
FILES=()
for sc in "${SCENARIOS[@]}"; do
    for run in $(seq "${RUNS}"); do
        f="${OUT_DIR}/runs/${sc}_$([[ ${CI} -eq 1 ]] && echo ci || echo gpu)_${run}.json"
        log="${f%.json}.log"
        rm -f "${f}"
        timeout 150 "${RUN[@]}" res://tests/perf_bench.tscn -- --scenario="${sc}" --out="${f}" "${USER_ARGS[@]}" >"${log}" 2>&1
        rc=$?
        if grep -q '^SKIP' "${log}"; then
            echo "$(grep -m1 '^SKIP' "${log}")"
            break
        fi
        if [[ ! -s "${f}" ]]; then
            echo "FAIL  ${sc} run ${run}: no result (exit ${rc}), see ${log}"
            FAIL=1
            continue
        fi
        if [[ ${rc} -eq 124 ]]; then
            # Result written, then the process did not exit: seen in about one of eight rendered runs under
            # the virtual compositor (engine joins its Wayland events thread forever, docs/PERFORMANCE.md).
            echo "note  ${sc} run ${run}: measured, but the process hung at exit and was killed"
        elif [[ ${rc} -ne 0 ]]; then
            FAIL=1
        fi
        grep '^FAIL' "${log}" || true
        FILES+=("${f}")
    done
done
cleanup; KPID=""

[[ ${#FILES[@]} -gt 0 ]] || { echo "perf_bench: no results"; exit $(( FAIL ? 1 : 0 )); }
python3 - "${OUT}" "${FILES[@]}" <<'PY'
import json, statistics, sys, time
out, files = sys.argv[1], sys.argv[2:]
runs = {}
for f in files:
    d = json.load(open(f))
    runs.setdefault(d["scenario"], []).append(d)
def med(rows, *path):
    vals = []
    for r in rows:
        v = r
        for k in path:
            v = v.get(k) if isinstance(v, dict) else None
            if v is None:
                break
        if isinstance(v, (int, float)):
            vals.append(v)
    return round(statistics.median(vals), 3) if vals else None
summary = {}
print("%-20s %4s %7s %7s %7s %7s %6s %8s %8s %7s %6s %7s" % ("scenario (median)", "runs", "avg", "p95", "p99", "max", ">16.7", "sim tick", "sim main", "draws", "VRAM", "gpu ms"))
for sc, rows in runs.items():
    s = {
        "runs": len(rows),
        "frame_ms": {k: med(rows, "frame_ms", k) for k in ("avg", "p50", "p95", "p99", "max", "over_14ms", "over_16_7ms")},
        "frame_ms_worst_run": {k: max(r["frame_ms"][k] for r in rows) for k in ("avg", "p99", "max")},
        "sim_tick_mean_ms": med(rows, "sim", "tick_mean_ms"), "sim_tick_p99_ms": med(rows, "sim", "tick_p99_ms"),
        "sim_main_thread_ms_avg": med(rows, "sim", "main_thread_ms", "avg"), "sim_main_thread_ms_p99": med(rows, "sim", "main_thread_ms", "p99"),
        "sim_late_ticks": med(rows, "sim", "late_ticks"),
        "draw_calls_avg": med(rows, "draw_calls", "avg"), "vram_mib": med(rows, "vram_mib"), "gpu_ms_avg": med(rows, "gpu_ms_avg"),
        "scripts_process_ms_avg": med(rows, "scripts_process_ms", "avg"), "scripts_process_ms_p99": med(rows, "scripts_process_ms", "p99"),
        "scripts_physics_tick_ms_avg": med(rows, "scripts_physics_tick_ms", "avg"), "scripts_physics_tick_ms_p99": med(rows, "scripts_physics_tick_ms", "p99"),
        "streamer_slice_p99_ms": med(rows, "streamer", "slice_p99_ms"), "streamer_job_ms_max": med(rows, "streamer", "job_ms_max"),
        "conditions": rows[0]["conditions"], "loadavg": [r["conditions"]["loadavg_start"].split(" ")[0] for r in rows],
    }
    summary[sc] = s
    fm = s["frame_ms"]
    f = lambda v, p="%.2f": (p % v) if v is not None else "-"
    print("%-20s %4d %7s %7s %7s %7s %6s %8s %8s %7s %6s %7s" % (sc, len(rows), f(fm["avg"]), f(fm["p95"]), f(fm["p99"]), f(fm["max"]), f(fm["over_16_7ms"], "%d"),
          f(s["sim_tick_mean_ms"]), f(s["sim_main_thread_ms_avg"], "%.3f"), f(s["draw_calls_avg"], "%d"), f(s["vram_mib"], "%d"), f(s["gpu_ms_avg"])))
json.dump({"generated": time.strftime("%Y-%m-%dT%H:%M:%S"), "summary": summary, "runs": runs}, open(out, "w"), indent=1)
print("wrote", out)
PY
exit ${FAIL}
