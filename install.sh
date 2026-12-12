#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Detect localized XDG paths (thumbnails cache and screenshots directory).
THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"

PICTURES_DIR=""
if command -v xdg-user-dir >/dev/null 2>&1; then
    PICTURES_DIR="$(xdg-user-dir PICTURES 2>/dev/null || true)"
fi
if [[ -z "${PICTURES_DIR:-}" ]]; then
    PICTURES_DIR="$HOME/Pictures"
fi

screenshots_subdir=""
if [[ -d "$PICTURES_DIR/Screenshots" ]]; then
    screenshots_subdir="Screenshots"
elif [[ -d "$PICTURES_DIR/Снимки экрана" ]]; then
    screenshots_subdir="Снимки экрана"
else
    lang="${LC_MESSAGES:-$LANG}"
    case "$lang" in
        ru_*|ru)
            screenshots_subdir="Снимки экрана"
            ;;
        *)
            screenshots_subdir="Screenshots"
            ;;
    esac
fi

SCREENSHOTS_DIR="$PICTURES_DIR/$screenshots_subdir"

if [ "$EUID" -eq 0 ]; then
    echo "Error: Run this script as a regular user (it will ask for sudo when needed)." >&2
    exit 1
fi

if ! command -v inotifywait >/dev/null 2>&1; then
    echo "Error: 'inotifywait' is not installed. Please install 'inotify-tools' first." >&2
    exit 1
fi

# Keep the existing local variable names used by the rest of the script.
THUMB_DIR="$THUMBNAILS_DIR"
SCREEN_DIR="$SCREENSHOTS_DIR"

THUMBNAILS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$THUMBNAILS_DIR")"
SCREENSHOTS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$SCREENSHOTS_DIR")"

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"
mkdir -p "$STATE_HOME"
cat > "$STATE_FILE" <<EOF
THUMBNAILS_DIR="$THUMBNAILS_DIR"
SCREENSHOTS_DIR="$SCREENSHOTS_DIR"
THUMBNAILS_MOUNT_UNIT="$THUMBNAILS_MOUNT_UNIT"
SCREENSHOTS_MOUNT_UNIT="$SCREENSHOTS_MOUNT_UNIT"
EOF

render_template() {
    sed -e "s|{{USER}}|$USER|g" \
        -e "s|{{UID}}|$(id -u)|g" \
        -e "s|{{GID}}|$(id -g)|g" \
        -e "s|{{HOME}}|$HOME|g" \
        -e "s|{{THUMBNAILS_DIR}}|$THUMBNAILS_DIR|g" \
        -e "s|{{SCREENSHOTS_DIR}}|$SCREENSHOTS_DIR|g" "$1"
}

echo ">>> 1. Preparing directories..."
rm -rf "${THUMB_DIR:?}/"* "${SCREEN_DIR:?}/"*
mkdir -p "$THUMB_DIR" "$SCREEN_DIR" "$HOME/.local/bin" "$HOME/.config/systemd/user"

echo ">>> 2. Installing system .mount units (requires sudo)..."
render_template "$SCRIPT_DIR/src/systemd/system/thumbnails.mount.template" | sudo tee "/etc/systemd/system/$THUMBNAILS_MOUNT_UNIT" > /dev/null
render_template "$SCRIPT_DIR/src/systemd/system/screenshots.mount.template" | sudo tee "/etc/systemd/system/$SCREENSHOTS_MOUNT_UNIT" > /dev/null

sudo systemctl daemon-reload
sudo systemctl enable --now "$THUMBNAILS_MOUNT_UNIT" "$SCREENSHOTS_MOUNT_UNIT"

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
