#!/bin/bash
set -uo pipefail

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"

# When run outside systemd, inherit paths from the state file.
# `-v` is used on purpose: a path set to an empty string means "disabled".
if [[ ! -v THUMBNAILS_DIR || ! -v SCREENSHOTS_DIR || ! -v ENABLE_THUMBNAILS || ! -v ENABLE_SCREENSHOTS ]]; then
    if [[ -f "$STATE_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$STATE_FILE"
    fi
fi

# Paths: never substitute a default for an explicitly empty (skipped) value.
if [[ ! -v THUMBNAILS_DIR || -z "${THUMBNAILS_DIR:-}" ]]; then
    if [[ "${ENABLE_THUMBNAILS:-1}" == "1" ]]; then
        THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"
    else
        THUMBNAILS_DIR=""
    fi
fi
if [[ ! -v SCREENSHOTS_DIR || -z "${SCREENSHOTS_DIR:-}" ]]; then
    SCREENSHOTS_DIR=""
fi

# Legacy state files (no ENABLE_* keys): enabled when a path is known.
ENABLE_THUMBNAILS="${ENABLE_THUMBNAILS:-$([[ -n "${THUMBNAILS_DIR:-}" ]] && echo 1 || echo 0)}"
ENABLE_SCREENSHOTS="${ENABLE_SCREENSHOTS:-$([[ -n "${SCREENSHOTS_DIR:-}" ]] && echo 1 || echo 0)}"

if [[ "$ENABLE_THUMBNAILS" != "1" && "$ENABLE_SCREENSHOTS" != "1" ]]; then
    echo "No targets enabled in $STATE_FILE, nothing to rotate."
    exit 0
fi

if ! command -v inotifywait >/dev/null 2>&1; then
    echo "Error: 'inotifywait' is not installed. Please install 'inotify-tools'." >&2
    exit 1
fi

THUMB_DIR=""
SCREEN_DIR=""
[[ "$ENABLE_THUMBNAILS" == "1" ]] && THUMB_DIR="$THUMBNAILS_DIR"
[[ "$ENABLE_SCREENSHOTS" == "1" ]] && SCREEN_DIR="$SCREENSHOTS_DIR"

# Sizes are stored by install.sh; defaults cover legacy state files.
THUMBNAILS_SIZE="${THUMBNAILS_SIZE:-512M}"
SCREENSHOTS_SIZE="${SCREENSHOTS_SIZE:-256M}"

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

# Rotate at 88% of the tmpfs cap, leaving headroom before the mount fills up.
THUMB_MAX_KB=$(( $(size_to_kb "$THUMBNAILS_SIZE") * 88 / 100 ))
SCREEN_MAX_KB=$(( $(size_to_kb "$SCREENSHOTS_SIZE") * 88 / 100 ))

rotate_dir() {
    local dir="$1"
    local max_kb="$2"
    local oldest=""

    [[ -z "$dir" ]] && return 0
    while [ "$(du -sk "$dir" 2>/dev/null | cut -f1)" -gt "$max_kb" ]; do
        oldest=$(find "$dir" -type f -printf '%T+ %p\n' 2>/dev/null | sort | head -n 1 | cut -d' ' -f2-)
        [ -z "$oldest" ] && break
        rm -f "$oldest"
    done
}

watched=()
[[ -n "$THUMB_DIR" ]] && watched+=( "$THUMB_DIR" )
[[ -n "$SCREEN_DIR" ]] && watched+=( "$SCREEN_DIR" )

[[ -n "$THUMB_DIR" ]] && rotate_dir "$THUMB_DIR" "$THUMB_MAX_KB"
[[ -n "$SCREEN_DIR" ]] && rotate_dir "$SCREEN_DIR" "$SCREEN_MAX_KB"

inotifywait -m -r -q -e close_write -e moved_to --format '%w' "${watched[@]}" | while read -r changed_path; do
    if [[ -n "$THUMB_DIR" && "$changed_path" == "$THUMB_DIR"* ]]; then
        rotate_dir "$THUMB_DIR" "$THUMB_MAX_KB"
    elif [[ -n "$SCREEN_DIR" && "$changed_path" == "$SCREEN_DIR"* ]]; then
        rotate_dir "$SCREEN_DIR" "$SCREEN_MAX_KB"
    fi
done
