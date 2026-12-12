#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$EUID" -eq 0 ]; then
    echo "Error: Run this script as a regular user (it will ask for sudo when needed)." >&2
    exit 1
fi

if ! command -v inotifywait >/dev/null 2>&1; then
    echo "Error: 'inotifywait' is not installed. Please install 'inotify-tools' first." >&2
    exit 1
fi

THUMB_DIR="$HOME/.cache/thumbnails"
SCREEN_DIR="$HOME/Pictures/Screenshots"

THUMB_MOUNT_UNIT="$(systemd-escape -p "$THUMB_DIR").mount"
SCREEN_MOUNT_UNIT="$(systemd-escape -p "$SCREEN_DIR").mount"

render_template() {
    sed -e "s|{{USER}}|$USER|g" \
        -e "s|{{UID}}|$(id -u)|g" \
        -e "s|{{GID}}|$(id -g)|g" \
        -e "s|{{HOME}}|$HOME|g" "$1"
}

echo ">>> 1. Preparing directories..."
rm -rf "${THUMB_DIR:?}/"* "${SCREEN_DIR:?}/"*
mkdir -p "$THUMB_DIR" "$SCREEN_DIR" "$HOME/.local/bin" "$HOME/.config/systemd/user"

echo ">>> 2. Installing system .mount units (requires sudo)..."
render_template "$SCRIPT_DIR/src/systemd/system/thumbnails.mount.template" | sudo tee "/etc/systemd/system/$THUMB_MOUNT_UNIT" > /dev/null
render_template "$SCRIPT_DIR/src/systemd/system/screenshots.mount.template" | sudo tee "/etc/systemd/system/$SCREEN_MOUNT_UNIT" > /dev/null

sudo systemctl daemon-reload
sudo systemctl enable --now "$THUMB_MOUNT_UNIT" "$SCREEN_MOUNT_UNIT"

echo ">>> 3. Installing FIFO rotation script and user service..."
install -m 755 "$SCRIPT_DIR/src/bin/tmpfs-bind-mounts-fifo-rotation.sh" "$HOME/.local/bin/"
install -m 644 "$SCRIPT_DIR/src/systemd/user/tmpfs-bind-mounts-fifo-rotation.service" "$HOME/.config/systemd/user/"

systemctl --user daemon-reload
systemctl --user enable --now tmpfs-bind-mounts-fifo-rotation.service

echo ">>> Done! Both directories are mounted in tmpfs and FIFO rotation is active."

if [[ "${1:-}" == "--test" ]]; then
    "$SCRIPT_DIR/test.sh"
else
    read -r -p "Run verification tests now? [y/N] " answer
    if [[ "$answer" =~ ^[Yy]$ ]]; then
        "$SCRIPT_DIR/test.sh"
    fi
fi
