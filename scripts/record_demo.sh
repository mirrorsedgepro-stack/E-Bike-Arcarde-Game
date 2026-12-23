#!/usr/bin/env bash
# Record the 30 s demo video of the game: main menu, Tokyo street ride, wheelie,
# rail grind, backflip, police pursuit, Oran Park fly-through.
#
#   scripts/record_demo.sh [output.mp4]          default: build/demo/ebike_demo.mp4
#   scripts/record_demo.sh --selftest            checks the frame arithmetic (3 white frames) and exits
#
# Result: 1920x1080, 60 fps, exactly 1800 frames (30.0 s), H.264, no audio track.
#
# How: game/demo/demo_reel.gd is run once per stage (menu, tokyo, oran, park,
# pursuit) in Godot's movie-maker mode (`--write-movie`, `--fixed-fps 60`: the
# game advances 1/60 s per recorded frame however long a frame takes to
# render). Each stage warms up, then prints the frame ranges of its clips;
# ffmpeg cuts exactly those frames and joins them in the order of the plan.
# Fixed seeds, inline NPC sim (`--sim-thread=off`), no wall-clock waits: the
# same shots every run.
#
# Nothing appears on the desktop: the game renders in a private
# `kwin_wayland --virtual` compositor (needs a GPU, not a monitor). Saves and
# settings go to a scratch folder; the player's own are never read or written.
# Maps that are not installed (game/assets is git-ignored) are replaced by
# stunt-park shots of the same length.
#
# Env: GODOT (default tools/godot), GAME_DIR (default <repo>/game), RES (default
# 1920x1080), QUALITY (low|minipc|balanced|high, default high), CRF (default 20),
# WORK (scratch folder, default build/demo/work.<pid>), KEEP_WORK=1 keeps the
# stage movies and logs, STAGE_TIMEOUT seconds per stage (default 900),
# ONLY="tokyo pursuit" records just these stages into WORK and stops (for
# tuning shots; implies KEEP_WORK=1), NO_MAPS=1 records the stunt-park
# version a clone without game/assets gets.
set -euo pipefail
export EBIKE_NO_HAPTICS=1      # automated runs never rumble a connected controller (game/feedback/haptics_gate.gd)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GAME_DIR="${GAME_DIR:-${ROOT}/game}"
GODOT="${GODOT:-${ROOT}/tools/godot}"
RES="${RES:-1920x1080}"
QUALITY="${QUALITY:-high}"
CRF="${CRF:-20}"
STAGE_TIMEOUT="${STAGE_TIMEOUT:-900}"
FPS=60
TOTAL_FRAMES=1800
SELFTEST=0
if [[ "${1:-}" == "--selftest" ]]; then
    SELFTEST=1
    shift
fi
if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,33p' "${BASH_SOURCE[0]}"
    exit 0
fi
OUT="$(realpath -m "${1:-${ROOT}/build/demo/ebike_demo.mp4}")"

die() { echo "record_demo: $*" >&2; exit 1; }
for tool in ffmpeg ffprobe kwin_wayland; do
    command -v "${tool}" >/dev/null 2>&1 || die "${tool} is required"
done
[[ -x "${GODOT}" ]] || command -v "${GODOT}" >/dev/null 2>&1 || die "Godot not found at ${GODOT} (set GODOT)"
[[ -f "${GAME_DIR}/demo/demo_reel.tscn" ]] || die "${GAME_DIR}/demo/demo_reel.tscn is missing"

mkdir -p "${ROOT}/build/demo"
WORK="${WORK:-${ROOT}/build/demo/work.$$}"
mkdir -p "${WORK}/saves" "${WORK}/xdg"
# The game's user:// folder (saves, settings, caches) for this run only.
export XDG_DATA_HOME="${WORK}/xdg"

KWIN_PID=""
GAME_PID=""
cleanup() {
    if [[ -n "${GAME_PID}" ]] && kill -0 "${GAME_PID}" 2>/dev/null; then
        kill -KILL "${GAME_PID}" 2>/dev/null || true
    fi
    if [[ -n "${KWIN_PID}" ]]; then
        kill "${KWIN_PID}" 2>/dev/null || true
    fi
    if [[ "${KEEP_WORK:-0}" != "1" ]]; then
        rm -rf "${WORK}"
    fi
}
trap cleanup EXIT

EXTRA=()
[[ "${NO_MAPS:-0}" == "1" ]] && EXTRA+=(--no-maps)

# --- plan (headless: which clips, from which stage, how many frames) -------
PLAN_LOG="${WORK}/plan.log"
timeout 120 "${GODOT}" --headless --audio-driver Dummy --path "${GAME_DIR}" res://demo/demo_reel.tscn -- --plan "${EXTRA[@]}" \
    >"${PLAN_LOG}" 2>&1 || { cat "${PLAN_LOG}" >&2; die "could not read the plan"; }
PLAN_STAGE=()
PLAN_CLIP=()
PLAN_FRAMES=()
STAGES=()
if [[ ${SELFTEST} -eq 1 ]]; then
    PLAN_STAGE=(calib); PLAN_CLIP=(calib); PLAN_FRAMES=(3); STAGES=(calib)
else
    while read -r _ stage clip frames; do
        stage="${stage#stage=}"; clip="${clip#clip=}"; frames="${frames#frames=}"
        PLAN_STAGE+=("${stage}"); PLAN_CLIP+=("${clip}"); PLAN_FRAMES+=("${frames}")
        [[ " ${STAGES[*]:-} " == *" ${stage} "* ]] || STAGES+=("${stage}")
    done < <(grep '^REEL_PLAN ' "${PLAN_LOG}")
    [[ ${#PLAN_CLIP[@]} -gt 0 ]] || { cat "${PLAN_LOG}" >&2; die "the plan is empty"; }
    sum=0
    for f in "${PLAN_FRAMES[@]}"; do sum=$((sum + f)); done
    [[ ${sum} -eq ${TOTAL_FRAMES} ]] || die "the plan has ${sum} frames, expected ${TOTAL_FRAMES}"
    echo "==> plan: ${PLAN_CLIP[*]}"
fi

if [[ -n "${ONLY:-}" ]]; then
    read -r -a STAGES <<<"${ONLY}"
    KEEP_WORK=1
fi

# --- private compositor -------------------------------------------------------
# Never the desktop session: the window exists only inside this virtual output.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
SOCKET="ebike-demo-$$"
kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" \
    >"${WORK}/kwin.log" 2>&1 &
KWIN_PID=$!
for _ in $(seq 100); do
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break
    sleep 0.1
done
[[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { cat "${WORK}/kwin.log" >&2; die "the virtual compositor did not start"; }
export WAYLAND_DISPLAY="${SOCKET}"
unset DISPLAY

# --- one movie per stage ------------------------------------------------------
T0=${SECONDS}
for stage in "${STAGES[@]}"; do
    log="${WORK}/${stage}.log"
    movie="${WORK}/${stage}.avi"
    t_stage=${SECONDS}
    "${GODOT}" --path "${GAME_DIR}" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
        --fixed-fps "${FPS}" --write-movie "${movie}" res://demo/demo_reel.tscn -- \
        --stage="${stage}" --sim-thread=off --quality="${QUALITY}" --scale=1.0 \
        --save-dir="${WORK}/saves" --no-first-run --no-spots "${EXTRA[@]}" >"${log}" 2>&1 &
    GAME_PID=$!
    # The stage is over when its marker line is in the log. A rendered Godot under the virtual
    # compositor sometimes never returns from quit() (docs/PERFORMANCE.md): do not wait for it.
    grace=0
    while kill -0 "${GAME_PID}" 2>/dev/null; do
        if grep -q '^REEL_STAGE_DONE ' "${log}" 2>/dev/null; then
            grace=$((grace + 1))
            if [[ ${grace} -gt 100 ]]; then
                echo "    note: ${stage} finished but the process did not exit within 20 s; stopping it"
                kill -KILL "${GAME_PID}" 2>/dev/null || true
                break
            fi
        elif [[ $((SECONDS - t_stage)) -gt ${STAGE_TIMEOUT} ]]; then
            kill -KILL "${GAME_PID}" 2>/dev/null || true
            tail -30 "${log}" >&2
            die "stage ${stage} did not finish within ${STAGE_TIMEOUT} s"
        fi
        sleep 0.2
    done
    wait "${GAME_PID}" 2>/dev/null || true
    GAME_PID=""
    if ! grep -q '^REEL_STAGE_DONE ' "${log}"; then
        tail -30 "${log}" >&2
        die "stage ${stage} ended without finishing (log: ${log}; KEEP_WORK=1 keeps it)"
    fi
    grep -E '^REEL_(PROBLEM|CRASH)|^(SCRIPT )?ERROR' "${log}" | sed 's/^/    /' || true
    echo "==> stage ${stage}: $(grep -c '^REEL_CLIP ' "${log}") clip(s), $((SECONDS - t_stage)) s"
done
kill "${KWIN_PID}" 2>/dev/null || true
KWIN_PID=""
if [[ -n "${ONLY:-}" ]]; then
    echo "==> ONLY=${ONLY}: stage movies and logs are in ${WORK}"
    exit 0
fi

# --- cut and join -------------------------------------------------------------
INPUTS=()
FILTER=""
n=0
for i in "${!PLAN_CLIP[@]}"; do
    clip="${PLAN_CLIP[$i]}"
    stage="${PLAN_STAGE[$i]}"
    want="${PLAN_FRAMES[$i]}"
    line="$(grep "^REEL_CLIP name=${clip} " "${WORK}/${stage}.log" | head -1)"
    [[ -n "${line}" ]] || die "stage ${stage} did not record the clip ${clip}"
    start="$(sed -E 's/.* start=([0-9]+).*/\1/' <<<"${line}")"
    frames="$(sed -E 's/.* frames=([0-9]+).*/\1/' <<<"${line}")"
    [[ "${frames}" == "${want}" ]] || die "clip ${clip} has ${frames} frames, the plan says ${want}"
    INPUTS+=(-i "${WORK}/${stage}.avi")
    FILTER+="[${n}:v]trim=start_frame=${start}:end_frame=$((start + frames)),setpts=PTS-STARTPTS[v${n}];"
    n=$((n + 1))
done
for i in $(seq 0 $((n - 1))); do FILTER+="[v${i}]"; done
FILTER+="concat=n=${n}:v=1:a=0,fps=${FPS},format=yuv420p[out]"

if [[ ${SELFTEST} -eq 1 ]]; then
    # Frames start-1 .. start+3 of the stage movie: black, white, white, white, black.
    line="$(grep '^REEL_CLIP name=calib ' "${WORK}/calib.log" | head -1)"
    start="$(sed -E 's/.* start=([0-9]+).*/\1/' <<<"${line}")"
    got=""
    for f in $((start - 1)) "${start}" $((start + 1)) $((start + 2)) $((start + 3)); do
        y="$(ffmpeg -loglevel error -i "${WORK}/calib.avi" -vf "trim=start_frame=${f}:end_frame=$((f + 1)),setpts=PTS-STARTPTS,scale=1:1,format=gray" \
            -frames:v 1 -f rawvideo - | od -An -tu1 | tr -d ' \n')"
        got+="$([[ ${y:-0} -gt 128 ]] && echo W || echo B)"
    done
    echo "selftest: clip starts at movie frame ${start}; frames around it: ${got} (expected BWWWB)"
    [[ "${got}" == "BWWWB" ]] || die "selftest FAILED: the clip arithmetic is off"
    echo "selftest: OK"
    exit 0
fi

mkdir -p "$(dirname "${OUT}")"
ffmpeg -y -loglevel error "${INPUTS[@]}" -filter_complex "${FILTER}" -map '[out]' -an \
    -c:v libx264 -preset slow -crf "${CRF}" -r "${FPS}" -movflags +faststart "${OUT}"

# --- verify -------------------------------------------------------------------
read -r width height count < <(ffprobe -v error -count_frames -select_streams v:0 \
    -show_entries stream=width,height,nb_read_frames -of csv=p=0 "${OUT}" | tr ',' ' ')
duration="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "${OUT}")"
echo "==> wrote ${OUT}: ${width}x${height}, ${count} frames, ${duration} s, $(du -h "${OUT}" | cut -f1), recorded in $((SECONDS - T0)) s"
[[ "${count}" == "${TOTAL_FRAMES}" ]] || die "the video has ${count} frames, expected ${TOTAL_FRAMES}"
[[ "${width}x${height}" == "${RES}" ]] || die "the video is ${width}x${height}, expected ${RES}"
