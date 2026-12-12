#!/bin/bash
set -e

if [ "$EUID" -eq 0 ]; then
    echo "Error: Run this script as a regular user (it will ask for sudo when needed)." >&2
    exit 1
fi

THUMB_DIR="$HOME/.cache/thumbnails"
SCREEN_DIR="$HOME/Pictures/Screenshots"

THUMB_MOUNT_UNIT="$(systemd-escape -p "$THUMB_DIR").mount"
SCREEN_MOUNT_UNIT="$(systemd-escape -p "$SCREEN_DIR").mount"

echo ">>> 1. Stopping and removing user FIFO service..."
systemctl --user disable --now tmpfs-bind-mounts-fifo-rotation.service 2>/dev/null || true
rm -f "$HOME/.config/systemd/user/tmpfs-bind-mounts-fifo-rotation.service"
rm -f "$HOME/.local/bin/tmpfs-bind-mounts-fifo-rotation.sh"
systemctl --user daemon-reload

echo ">>> 2. Unmounting and removing system .mount units (requires sudo)..."
sudo systemctl disable --now "$THUMB_MOUNT_UNIT" "$SCREEN_MOUNT_UNIT" 2>/dev/null || true
sudo rm -f "/etc/systemd/system/$THUMB_MOUNT_UNIT" "/etc/systemd/system/$SCREEN_MOUNT_UNIT"
sudo systemctl daemon-reload

echo ">>> Uninstalled cleanly. Directories are back on regular disk storage."
