#!/bin/bash
set -uo pipefail

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"

# When run outside systemd, inherit the target list from the state file.
if [[ ! -v TARGET_COUNT ]]; then
    if [[ -f "$STATE_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$STATE_FILE"
    fi
fi

size_to_kb() {
    local s="$1"
    local n="${s%?}"
    local u="${s: -1}"
    case "$u" in
        K) printf '%s' "$n" ;;
        M) printf '%s' "$(( n * 1024 ))" ;;
        G) printf '%s' "$(( n * 1024 * 1024 ))" ;;
        T) printf '%s' "$(( n * 1024 * 1024 * 1024 ))" ;;
        *) printf '%s' "$(( s * 1024 ))" ;;
    esac
}

DIRS=()
MAX_KBS=()

for (( n = 1; n <= ${TARGET_COUNT:-0}; n++ )); do
    path_var="TARGET_${n}_PATH"
    size_var="TARGET_${n}_SIZE"
    dir="${!path_var:-}"
    [[ -n "$dir" ]] || continue
    DIRS+=( "$dir" )
    # Rotate at 88% of the tmpfs cap, leaving headroom before it fills up.
    MAX_KBS+=( "$(( $(size_to_kb "${!size_var:-512M}") * 88 / 100 ))" )
done

if [[ ${#DIRS[@]} -eq 0 ]]; then
    echo "No targets configured in $STATE_FILE, nothing to rotate."
    exit 0
fi

if ! command -v inotifywait >/dev/null 2>&1; then
    echo "Error: 'inotifywait' is not installed. Please install 'inotify-tools'." >&2
    exit 1
fi

rotate_dir() {
    local dir="$1"
    local max_kb="$2"
    local oldest=""

    [[ -z "$dir" || ! -d "$dir" ]] && return 0
    while [ "$(du -sk "$dir" 2>/dev/null | cut -f1)" -gt "$max_kb" ]; do
        oldest=$(find "$dir" -type f -printf '%T+ %p\n' 2>/dev/null | sort | head -n 1 | cut -d' ' -f2-)
        [ -z "$oldest" ] && break
        rm -f "$oldest"
    done
}

for i in "${!DIRS[@]}"; do
    rotate_dir "${DIRS[$i]}" "${MAX_KBS[$i]}"
done

inotifywait -m -r -q -e close_write -e moved_to --format '%w' "${DIRS[@]}" | while read -r changed_path; do
    for i in "${!DIRS[@]}"; do
        if [[ "$changed_path" == "${DIRS[$i]}"* ]]; then
            rotate_dir "${DIRS[$i]}" "${MAX_KBS[$i]}"
            break
        fi
    done
done
