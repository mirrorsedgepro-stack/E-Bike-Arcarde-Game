#!/usr/bin/env bash
# Everything the project needs from YOU, as one guided script.
#
#   scripts/user-todo.sh            # walk through every step, asking before each
#   scripts/user-todo.sh --list     # show the steps and whether each is done
#   scripts/user-todo.sh deps dem   # run only the named steps
#
# Run it as your normal user (not with sudo); it asks for sudo itself where
# needed. Every step can be skipped and re-run later.
#
# Steps:
#   deps      install/refresh system packages (adds the ARM64 cross-compiler)
#   server    SSH key access to the dedicated server on the LAN
#   dem       Oran Park 1-2 m elevation from the ELVIS portal (manual download)
#   licences  record the licence of each model you dropped into "3d models/"
#   github    log the GitHub CLI in (optional: only for pull requests/issues)
#   playtest  launch the game so you can try it with a controller
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEM_DIR="${ROOT}/raw_data/dem"
MODELS_DIR="${ROOT}/3d models"
LICENCE_FILE="${ROOT}/assets_cache/user_models/licences.json"
ALL_STEPS=(deps server dem licences github playtest)

# Dedicated server: reached over its LAN address (the game only accepts
# private LAN ranges, so the 100.x Tailscale address is not used for play).
SERVER_LAN_IP="${EBIKE_SERVER_IP:-192.168.4.35}"
SERVER_KEY="${HOME}/.ssh/id_ed25519_ebike_server"
SERVER_ALIAS="ebike-server"

# Oran Park download envelope (WGS84) for the 16 km square.
BBOX_N="-33.9275"; BBOX_S="-34.0717"; BBOX_W="150.6517"; BBOX_E="150.8363"

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
ask()  {   # ask "question" -> 0 for yes
    local reply
    read -r -p "    $1 [y/N] " reply
    [[ "$reply" =~ ^[Yy] ]]
}

# ------------------------------------------------------------------ status --
status_deps() {
    command -v godot >/dev/null && command -v blender >/dev/null \
        && command -v aarch64-linux-gnu-g++ >/dev/null && echo "done" || echo "to do"
}
status_dem() {
    if compgen -G "${DEM_DIR}/*.tif" >/dev/null || compgen -G "${DEM_DIR}/*.tiff" >/dev/null; then
        echo "done"
    else
        echo "to do"
    fi
}
status_licences() { [[ -s "$LICENCE_FILE" ]] && echo "done" || echo "to do"; }
status_github()   { gh auth status >/dev/null 2>&1 && echo "done" || echo "optional"; }
status_playtest() { echo "any time"; }

# ------------------------------------------------------------------- steps --
step_deps() {
    say "System packages (needs sudo)"
    note "Installs anything missing, including the ARM64 cross-compiler for the"
    note "dedicated server and the Intel Vulkan driver for Intel mini PCs."
    note "Uses --upgrade, so it also runs a full system upgrade."
    ask "Run the installer now?" || return 0
    sudo "${ROOT}/scripts/install-deps-sudo.sh" --upgrade
}

step_dem() {
    say "Oran Park elevation (ELVIS 1-2 m DEM)"
    note "This portal cannot be automated: it emails you download links."
    note "Without these files the terrain is a 30 m fallback that is not good to ride on."
    echo
    note "1. Open https://elevation.fsdf.org.au/"
    note "2. Draw / enter this area:"
    note "      North ${BBOX_N}   South ${BBOX_S}"
    note "      West  ${BBOX_W}   East  ${BBOX_E}"
    note "3. Under NSW Government - Spatial Services pick the DEM product:"
    note "      1 metre if offered for the whole box, otherwise 2 metre (GeoTIFF)."
    note "   (Exact product names for this area are listed in docs/ORAN_PARK.md"
    note "    once the map pipeline has written it.)"
    note "4. Enter your email, submit, and download the files from the email."
    echo
    if command -v xdg-open >/dev/null && [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] \
        && ask "Open the portal in your browser now?"; then
        xdg-open "https://elevation.fsdf.org.au/" >/dev/null 2>&1 &
    fi

    local src
    read -r -e -p "    Folder holding the downloaded DEM zips/GeoTIFFs [${HOME}/Downloads] (empty line = skip): " src
    [[ -z "$src" ]] && { note "Skipped. Re-run:  scripts/user-todo.sh dem"; return 0; }
    src="${src/#\~/$HOME}"
    [[ -d "$src" ]] || { note "Not a folder: $src"; return 1; }

    mkdir -p "$DEM_DIR"
    local found=0 f
    # GeoTIFFs lying loose in the folder.
    while IFS= read -r -d '' f; do
        note "copy  $(basename "$f")"
        cp -n "$f" "$DEM_DIR/" && found=$((found + 1))
    done < <(find "$src" -maxdepth 2 -type f \( -iname '*dem*.tif' -o -iname '*dem*.tiff' \) -print0)
    # Zips: pull out only the GeoTIFFs (and their sidecars), never run anything.
    while IFS= read -r -d '' f; do
        if grep -qiE '\.tiff?$' < <(unzip -l "$f" 2>/dev/null); then
            note "unzip $(basename "$f")"
            unzip -n -j -q "$f" '*.tif' '*.tiff' '*.TIF' '*.tfw' '*.prj' -d "$DEM_DIR" 2>/dev/null
            found=$((found + 1))
        fi
    done < <(find "$src" -maxdepth 2 -type f -iname '*.zip' \( -iname '*dem*' -o -iname '*elvis*' -o -iname '*DATA_*' \) -print0)

    if [[ $found -eq 0 ]]; then
        note "No DEM GeoTIFFs or zips found in $src."
        note "If the files have other names, copy the .tif files into: $DEM_DIR"
        return 1
    fi

    local count
    count=$(find "$DEM_DIR" -maxdepth 1 -type f -iname '*.tif*' | wc -l)
    note "$count GeoTIFF(s) now in raw_data/dem/"
    if command -v gdalbuildvrt >/dev/null; then
        if gdalbuildvrt -q -overwrite "$DEM_DIR/oran_park.vrt" "$DEM_DIR"/*.tif* 2>/dev/null; then
            note "Coverage of the merged files (should enclose the area above):"
            gdalinfo "$DEM_DIR/oran_park.vrt" | grep -E 'Size is|Pixel Size|Upper Left|Lower Right' | sed 's/^/      /'
        else
            note "gdalbuildvrt could not merge the files; check they are GeoTIFFs."
        fi
    fi
    note "Done. Tell Claude the DEM is in place and the terrain will be rebuilt from it."
}

step_licences() {
    say "Licences of the models in \"3d models/\""
    note "The archives carry no licence information, so they stay out of git."
    note "Recording the licence shown on each model's Sketchfab page lets the"
    note "attribution file be generated and tells us what may be redistributed."
    [[ -d "$MODELS_DIR" ]] || { note "Folder not found: $MODELS_DIR"; return 0; }
    ask "Record them now?" || return 0

    mkdir -p "$(dirname "$LICENCE_FILE")"
    local entries=() z name url author lic choice
    for z in "$MODELS_DIR"/*.zip; do
        [[ -e "$z" ]] || continue
        name="$(basename "$z" .zip)"
        echo
        note "Model: $name"
        note "  1) CC0 / public domain          4) Free Standard (Sketchfab, no redistribution)"
        note "  2) CC BY (credit required)      5) Purchased / store licence"
        note "  3) CC BY-NC / other CC          6) Unknown - skip"
        read -r -p "    Licence [1-6]: " choice
        case "$choice" in
            1) lic="CC0" ;; 2) lic="CC-BY-4.0" ;; 3) lic="CC-other" ;;
            4) lic="Sketchfab-Standard" ;; 5) lic="Purchased" ;; *) lic="unknown" ;;
        esac
        read -r -p "    Author name as credited (empty if unknown): " author
        read -r -p "    Page URL (empty if unknown): " url
        entries+=("$(python3 -c 'import json,sys; print(json.dumps({"archive":sys.argv[1],"licence":sys.argv[2],"author":sys.argv[3],"url":sys.argv[4]}))' \
            "$name" "$lic" "$author" "$url")")
    done
    {
        echo "["
        local i
        for i in "${!entries[@]}"; do
            printf '  %s%s\n' "${entries[$i]}" "$([[ $i -lt $((${#entries[@]} - 1)) ]] && echo ,)"
        done
        echo "]"
    } > "$LICENCE_FILE"
    note "Saved ${#entries[@]} entries to ${LICENCE_FILE#"$ROOT"/}"
}

status_server() {
    ssh -o BatchMode=yes -o ConnectTimeout=4 "$SERVER_ALIAS" true >/dev/null 2>&1 \
        && echo "done" || echo "to do"
}

step_server() {
    say "SSH access to the dedicated server (${SERVER_LAN_IP})"
    note "Lets the server build be copied over, installed and tested from here."
    note "Creates a key used only for this server and asks for the server"
    note "password once to install it."
    if ssh -o BatchMode=yes -o ConnectTimeout=4 "$SERVER_ALIAS" true >/dev/null 2>&1; then
        note "Already working."
        return 0
    fi
    ask "Set it up now?" || return 0
    local user
    read -r -p "    Username on the server: " user
    [[ -z "$user" ]] && { note "Skipped."; return 0; }
    mkdir -p "${HOME}/.ssh" && chmod 700 "${HOME}/.ssh"
    [[ -f "$SERVER_KEY" ]] || ssh-keygen -q -t ed25519 -N "" -C "ebike-sim deploy" -f "$SERVER_KEY"
    ssh-copy-id -i "${SERVER_KEY}.pub" "${user}@${SERVER_LAN_IP}" || return 1
    if ! grep -q "^Host ${SERVER_ALIAS}\$" "${HOME}/.ssh/config" 2>/dev/null; then
        printf '\nHost %s\n    HostName %s\n    User %s\n    IdentityFile %s\n    IdentitiesOnly yes\n' \
            "$SERVER_ALIAS" "$SERVER_LAN_IP" "$user" "$SERVER_KEY" >> "${HOME}/.ssh/config"
        chmod 600 "${HOME}/.ssh/config"
    fi
    if ssh -o BatchMode=yes -o ConnectTimeout=6 "$SERVER_ALIAS" 'uname -srm'; then
        note "Working: ssh ${SERVER_ALIAS}"
        note "Installing the firewall rule on the server will need sudo there;"
        note "that is printed as a separate command once the server is deployed."
    else
        note "Key installed but login still fails; check the username."
        return 1
    fi
}

step_github() {
    say "GitHub CLI login (optional)"
    note "Pushing already works over SSH. This is only needed if you want pull"
    note "requests or issues opened for you."
    command -v gh >/dev/null || { note "gh is not installed; run the deps step first."; return 0; }
    gh auth status >/dev/null 2>&1 && { note "Already logged in."; return 0; }
    ask "Log in now?" || return 0
    gh auth login --git-protocol ssh --web
}

step_playtest() {
    say "Play-test"
    note "Nobody has ridden this with a controller yet. Things worth checking:"
    note "  - does the bike balance and steer the way you expect?"
    note "  - wheelie on R2 + right stick back, held with L1 rear brake"
    note "  - tricks: hold R1 in the air + a face button"
    note "  - garage: G on the keyboard, or the pad's share/mic button"
    note "  - DualSense adaptive triggers and rumble (untested on hardware)"
    note "  - audio levels (never listened to)"
    if [[ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
        note "No desktop session here. From a desktop terminal run:"
        note "    cd ${ROOT} && godot --path game"
        return 0
    fi
    [[ -e "${ROOT}/game/bin/libebike.linux.template_debug.x86_64.so" ]] || {
        note "The native library is not built yet; building first."
        "${ROOT}/scripts/build.sh" || return 1
    }
    ask "Launch the testbed now?" || return 0
    (cd "$ROOT" && godot --path game)
}

# -------------------------------------------------------------------- main --
if [[ "${1:-}" == "--list" ]]; then
    for s in "${ALL_STEPS[@]}"; do printf '  %-9s %s\n' "$s" "$("status_$s")"; done
    exit 0
fi
if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n "2,18p" "$0"
    exit 0
fi
if [[ $EUID -eq 0 ]]; then
    echo "Run this as your normal user, not with sudo." >&2
    exit 1
fi

STEPS=("$@")
[[ ${#STEPS[@]} -eq 0 ]] && STEPS=("${ALL_STEPS[@]}")
for s in "${STEPS[@]}"; do
    if declare -F "step_$s" >/dev/null; then
        "step_$s" || note "(step '$s' did not finish; you can re-run it)"
    else
        echo "unknown step: $s  (steps: ${ALL_STEPS[*]})" >&2
        exit 2
    fi
done
say "Status"
for s in "${ALL_STEPS[@]}"; do printf '  %-9s %s\n' "$s" "$("status_$s")"; done
