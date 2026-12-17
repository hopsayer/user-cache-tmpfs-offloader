#!/bin/bash
set -e

if [ "$EUID" -eq 0 ]; then
    echo "Error: Run this script as a regular user (it will ask for sudo when needed)." >&2
    exit 1
fi

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"

UNITS=()

if [[ -f "$STATE_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$STATE_FILE"
else
    echo "Warning: state file not found, using fallback paths." >&2
fi

if [[ -n "${TARGET_COUNT:-}" ]]; then
    for (( n = 1; n <= TARGET_COUNT; n++ )); do
        unit_var="TARGET_${n}_UNIT"
        [[ -n "${!unit_var:-}" ]] && UNITS+=( "${!unit_var}" )
    done
elif [[ -n "${THUMBNAILS_MOUNT_UNIT:-}" || -n "${SCREENSHOTS_MOUNT_UNIT:-}" ]]; then
    # Legacy state file (thumbnails/screenshots only).
    [[ -n "${THUMBNAILS_MOUNT_UNIT:-}" ]] && UNITS+=( "$THUMBNAILS_MOUNT_UNIT" )
    [[ -n "${SCREENSHOTS_MOUNT_UNIT:-}" ]] && UNITS+=( "$SCREENSHOTS_MOUNT_UNIT" )
else
    THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"
    UNITS+=( "$(systemd-escape -p --suffix=mount "$THUMBNAILS_DIR")" )
fi

echo ">>> 1. Stopping and removing user FIFO service..."
systemctl --user disable --now tmpfs-bind-mounts-fifo-rotation.service 2>/dev/null || true
rm -f "$HOME/.config/systemd/user/tmpfs-bind-mounts-fifo-rotation.service"
rm -f "$HOME/.local/bin/tmpfs-bind-mounts-fifo-rotation.sh"
systemctl --user daemon-reload

echo ">>> 2. Unmounting and removing system .mount units (requires sudo)..."
for unit in "${UNITS[@]}"; do
    sudo systemctl disable --now "$unit" 2>/dev/null || true
    sudo rm -f "/etc/systemd/system/$unit"
done
sudo systemctl daemon-reload

echo ">>> 3. Removing state file..."
rm -f "$STATE_FILE" "$STATE_HOME/install.log"
rmdir --ignore-fail-on-non-empty "$STATE_HOME"

echo ">>> Uninstalled cleanly. Directories are back on regular disk storage."
