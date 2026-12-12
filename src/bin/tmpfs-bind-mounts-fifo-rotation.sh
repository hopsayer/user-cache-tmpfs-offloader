#!/bin/bash

if ! command -v inotifywait >/dev/null 2>&1; then
    echo "Error: 'inotifywait' is not installed. Please install 'inotify-tools'." >&2
    exit 1
fi

if [[ -z "${THUMBNAILS_DIR:-}" || -z "${SCREENSHOTS_DIR:-}" ]]; then
    STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
    STATE_FILE="$STATE_HOME/paths.env"

    if [[ -f "$STATE_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$STATE_FILE"
    else
        THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"
        SCREENSHOTS_DIR="$HOME/Pictures/Screenshots"
    fi
fi

THUMB_DIR="${THUMBNAILS_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails}"
SCREEN_DIR="${SCREENSHOTS_DIR:-$HOME/Pictures/Screenshots}"

# Thresholds in KB (leaving headroom before tmpfs limits: 450 MB and 220 MB)
THUMB_MAX_KB=460800
SCREEN_MAX_KB=225280

rotate_dir() {
    local dir="$1"
    local max_kb="$2"

    while [ "$(du -sk "$dir" 2>/dev/null | cut -f1)" -gt "$max_kb" ]; do
        oldest=$(find "$dir" -type f -printf '%T+ %p\n' 2>/dev/null | sort | head -n 1 | cut -d' ' -f2-)
        [ -z "$oldest" ] && break
        rm -f "$oldest"
    done
}

rotate_dir "$THUMB_DIR" "$THUMB_MAX_KB"
rotate_dir "$SCREEN_DIR" "$SCREEN_MAX_KB"

inotifywait -m -r -q -e close_write -e moved_to --format '%w' "$THUMB_DIR" "$SCREEN_DIR" | while read -r changed_path; do
    if [[ "$changed_path" == "$THUMB_DIR"* ]]; then
        rotate_dir "$THUMB_DIR" "$THUMB_MAX_KB"
    elif [[ "$changed_path" == "$SCREEN_DIR"* ]]; then
        rotate_dir "$SCREEN_DIR" "$SCREEN_MAX_KB"
    fi
done
