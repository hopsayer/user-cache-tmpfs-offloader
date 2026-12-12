#!/bin/bash
set -e

if [ "$EUID" -eq 0 ]; then
    echo "Error: Run this script as a regular user (it will ask for sudo when needed)." >&2
    exit 1
fi

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"

if [[ -f "$STATE_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$STATE_FILE"
else
    echo "Warning: state file not found, using fallback paths." >&2
    THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"
    SCREENSHOTS_DIR=""
    THUMBNAILS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$THUMBNAILS_DIR")"
    SCREENSHOTS_MOUNT_UNIT=""
fi

# Older state files have no ENABLE_* keys: treat a path/unit as enabled then.
if [[ -z "${ENABLE_THUMBNAILS:-}" ]]; then
    if [[ -n "${THUMBNAILS_MOUNT_UNIT:-}" ]]; then ENABLE_THUMBNAILS=1; else ENABLE_THUMBNAILS=0; fi
fi
if [[ -z "${ENABLE_SCREENSHOTS:-}" ]]; then
    if [[ -n "${SCREENSHOTS_MOUNT_UNIT:-}" ]]; then ENABLE_SCREENSHOTS=1; else ENABLE_SCREENSHOTS=0; fi
fi

echo ">>> 1. Stopping and removing user FIFO service..."
systemctl --user disable --now tmpfs-bind-mounts-fifo-rotation.service 2>/dev/null || true
rm -f "$HOME/.config/systemd/user/tmpfs-bind-mounts-fifo-rotation.service"
rm -f "$HOME/.local/bin/tmpfs-bind-mounts-fifo-rotation.sh"
systemctl --user daemon-reload

echo ">>> 2. Unmounting and removing system .mount units (requires sudo)..."
if [[ "$ENABLE_THUMBNAILS" == "1" && -n "${THUMBNAILS_MOUNT_UNIT:-}" ]]; then
    sudo systemctl disable --now "$THUMBNAILS_MOUNT_UNIT" 2>/dev/null || true
    sudo rm -f "/etc/systemd/system/$THUMBNAILS_MOUNT_UNIT"
else
    echo "Thumbnails mount unit skipped (not enabled)."
fi

if [[ "$ENABLE_SCREENSHOTS" == "1" && -n "${SCREENSHOTS_MOUNT_UNIT:-}" ]]; then
    sudo systemctl disable --now "$SCREENSHOTS_MOUNT_UNIT" 2>/dev/null || true
    sudo rm -f "/etc/systemd/system/$SCREENSHOTS_MOUNT_UNIT"
else
    echo "Screenshots mount unit skipped (not enabled)."
fi

sudo systemctl daemon-reload

echo ">>> 3. Removing state file..."
rm -f "$STATE_FILE"
rmdir --ignore-fail-on-non-empty "$STATE_HOME"

echo ">>> Uninstalled cleanly. Directories are back on regular disk storage."
