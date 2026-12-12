#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SCREENSHOTS_DIR_ARG=""
remaining_args=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --screenshots-dir)
            if [[ $# -lt 2 ]]; then
                echo "Error: --screenshots-dir requires a path argument." >&2
                exit 1
            fi
            SCREENSHOTS_DIR_ARG="$2"
            shift 2
            ;;
        *)
            remaining_args+=("$1")
            shift
            ;;
    esac
done
set -- "${remaining_args[@]}"

# Detect localized XDG paths (thumbnails cache and screenshots directory).
THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"

PICTURES_DIR=""
if command -v xdg-user-dir >/dev/null 2>&1; then
    PICTURES_DIR="$(xdg-user-dir PICTURES 2>/dev/null || true)"
fi
if [[ -z "${PICTURES_DIR:-}" ]]; then
    PICTURES_DIR="$HOME/Pictures"
fi

SCREENSHOTS_DIR=""
if [[ -n "$SCREENSHOTS_DIR_ARG" ]]; then
    SCREENSHOTS_DIR="$SCREENSHOTS_DIR_ARG"
else
    if [[ ! -t 0 ]]; then
        echo "Warning: --screenshots-dir not set and no interactive input; screenshots will be skipped." >&2
        SCREENSHOTS_DIR=""
    else
        echo "Pictures dir: $PICTURES_DIR"
        mapfile -t subdirs < <(find "$PICTURES_DIR" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort)
        if [[ ${#subdirs[@]} -gt 0 ]]; then
            echo "Subdirectories found:"
            idx=1
            for d in "${subdirs[@]}"; do
                printf "%d) %s\n" "$idx" "$d"
                idx=$((idx+1))
            done
        else
            echo "No subdirectories found in $PICTURES_DIR."
        fi
        read -r -p "Enter number, full path, or leave empty to skip: " screenshots_choice
        if [[ -z "$screenshots_choice" ]]; then
            SCREENSHOTS_DIR=""
        elif [[ "$screenshots_choice" =~ ^[0-9]+$ ]] && (( screenshots_choice >= 1 && screenshots_choice <= ${#subdirs[@]} )); then
            SCREENSHOTS_DIR="${subdirs[$((screenshots_choice-1))]}"
        else
            SCREENSHOTS_DIR="$screenshots_choice"
        fi
    fi
fi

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
if [[ -n "$SCREENSHOTS_DIR" ]]; then
    SCREENSHOTS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$SCREENSHOTS_DIR")"
else
    SCREENSHOTS_MOUNT_UNIT=""
fi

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
rm -rf "${THUMB_DIR:?}/"*
mkdir -p "$THUMB_DIR" "$HOME/.local/bin" "$HOME/.config/systemd/user"
if [[ -n "$SCREENSHOTS_DIR" ]]; then
    rm -rf "${SCREEN_DIR:?}/"*
    mkdir -p "$SCREEN_DIR"
else
    echo "Screenshots directory skipped."
fi

echo ">>> 2. Installing system .mount units (requires sudo)..."
mount_units=( "$THUMBNAILS_MOUNT_UNIT" )
render_template "$SCRIPT_DIR/src/systemd/system/thumbnails.mount.template" | sudo tee "/etc/systemd/system/$THUMBNAILS_MOUNT_UNIT" > /dev/null
if [[ -n "$SCREENSHOTS_DIR" ]]; then
    render_template "$SCRIPT_DIR/src/systemd/system/screenshots.mount.template" | sudo tee "/etc/systemd/system/$SCREENSHOTS_MOUNT_UNIT" > /dev/null
    mount_units+=( "$SCREENSHOTS_MOUNT_UNIT" )
fi

sudo systemctl daemon-reload
sudo systemctl enable --now "${mount_units[@]}"

echo ">>> 3. Installing FIFO rotation script and user service..."
install -m 755 "$SCRIPT_DIR/src/bin/tmpfs-bind-mounts-fifo-rotation.sh" "$HOME/.local/bin/"
install -m 644 "$SCRIPT_DIR/src/systemd/user/tmpfs-bind-mounts-fifo-rotation.service" "$HOME/.config/systemd/user/"

systemctl --user daemon-reload
systemctl --user enable --now tmpfs-bind-mounts-fifo-rotation.service

if [[ -n "$SCREENSHOTS_DIR" ]]; then
    echo ">>> Done! Both directories are mounted in tmpfs and FIFO rotation is active."
else
    echo ">>> Done! Thumbnails directory is mounted in tmpfs; screenshots were skipped."
fi

if [[ "${1:-}" == "--test" ]]; then
    "$SCRIPT_DIR/test.sh"
else
    read -r -p "Run verification tests now? [y/N] " answer
    if [[ "$answer" =~ ^[Yy]$ ]]; then
        "$SCRIPT_DIR/test.sh"
    fi
fi
