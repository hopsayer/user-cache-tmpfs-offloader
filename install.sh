#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Target selection via ENABLE_* flags.
# The last conflicting flag wins, so the initial state is "not decided yet".
ENABLE_THUMBNAILS=""
ENABLE_SCREENSHOTS=""
SCREENSHOTS_DIR_ARG=""
remaining_args=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --only-thumbnails|--no-screenshots)
            ENABLE_THUMBNAILS=1
            ENABLE_SCREENSHOTS=0
            shift
            ;;
        --only-screenshots|--no-thumbnails)
            ENABLE_THUMBNAILS=0
            ENABLE_SCREENSHOTS=1
            shift
            ;;
        --all)
            ENABLE_THUMBNAILS=1
            ENABLE_SCREENSHOTS=1
            shift
            ;;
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

if [[ $# -gt 0 ]]; then
    echo "Error: unknown arguments: $*" >&2
    echo "Usage: $0 [--only-thumbnails|--no-screenshots|--only-screenshots|--no-thumbnails|--all] [--screenshots-dir PATH]" >&2
    exit 1
fi

ask_yes_no() {
    local prompt="$1"
    local default_answer="$2"
    local answer=""

    if [[ ! -t 0 ]]; then
        [[ "$default_answer" == "y" ]]
        return
    fi

    if [[ "$default_answer" == "y" ]]; then
        read -r -p "$prompt [Y/n]: " answer || answer=""
    else
        read -r -p "$prompt [y/N]: " answer || answer=""
    fi
    answer="${answer//[[:space:]]/}"
    answer="${answer,,}"

    if [[ -z "$answer" ]]; then
        [[ "$default_answer" == "y" ]]
        return
    fi
    [[ "$answer" == "y" || "$answer" == "yes" || "$answer" == "д" || "$answer" == "да" ]]
}

# Detect XDG paths without guessing localized names.
THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"

PICTURES_DIR=""
if command -v xdg-user-dir >/dev/null 2>&1; then
    PICTURES_DIR="$(xdg-user-dir PICTURES 2>/dev/null || true)"
fi
if [[ -z "${PICTURES_DIR:-}" ]]; then
    PICTURES_DIR="$HOME/Pictures"
fi

# Interactive screenshots path selection: number from the list, full path, or empty to skip.
select_screenshots_dir() {
    local choice=""
    local subdirs=()
    local idx=1
    local d=""

    if [[ ! -t 0 ]]; then
        return 0
    fi

    echo "Pictures dir: $PICTURES_DIR"
    mapfile -t subdirs < <(find "$PICTURES_DIR" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort)
    if [[ ${#subdirs[@]} -gt 0 ]]; then
        echo "Subdirectories found:"
        for d in "${subdirs[@]}"; do
            printf "  %d) %s\n" "$idx" "$d"
            idx=$((idx+1))
        done
    else
        echo "No subdirectories found in $PICTURES_DIR."
    fi

    read -r -p "Enter number, full path, or leave empty to skip: " choice || choice=""
    # Accept "~/x" and relative input; systemd units need absolute paths.
    choice="${choice/#\~/$HOME}"
    if [[ -z "$choice" ]]; then
        SCREENSHOTS_DIR=""
    elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#subdirs[@]} )); then
        SCREENSHOTS_DIR="${subdirs[$((choice-1))]}"
    elif [[ "$choice" != /* ]]; then
        SCREENSHOTS_DIR="$PWD/$choice"
    else
        SCREENSHOTS_DIR="$choice"
    fi
}

# Resolve screenshots path or skip it (no guessing).
resolve_screenshots_dir() {
    if [[ -n "$SCREENSHOTS_DIR_ARG" ]]; then
        SCREENSHOTS_DIR="${SCREENSHOTS_DIR_ARG/#\~/$HOME}"
        if [[ "$SCREENSHOTS_DIR" != /* ]]; then
            SCREENSHOTS_DIR="$PWD/$SCREENSHOTS_DIR"
        fi
        return 0
    fi
    if [[ ! -t 0 ]]; then
        echo "Warning: --screenshots-dir not set and no interactive input; screenshots will be skipped." >&2
        SCREENSHOTS_DIR=""
        return 0
    fi
    select_screenshots_dir
    if [[ -z "$SCREENSHOTS_DIR" ]]; then
        echo "Screenshots directory skipped."
    fi
}

SCREENSHOTS_DIR=""

if [[ -z "$ENABLE_THUMBNAILS" && -z "$ENABLE_SCREENSHOTS" ]]; then
    if [[ -t 0 ]]; then
        if ask_yes_no "Enable thumbnails tmpfs offload ($THUMBNAILS_DIR)?" "y"; then
            ENABLE_THUMBNAILS=1
        else
            ENABLE_THUMBNAILS=0
        fi
        if ask_yes_no "Enable screenshots tmpfs offload?" "y"; then
            ENABLE_SCREENSHOTS=1
        else
            ENABLE_SCREENSHOTS=0
        fi
    else
        # Non-interactive without flags: keep the historical behaviour (both enabled).
        ENABLE_THUMBNAILS=1
        ENABLE_SCREENSHOTS=1
    fi
fi

if [[ "$ENABLE_THUMBNAILS" != "1" && "$ENABLE_SCREENSHOTS" != "1" ]]; then
    echo "Nothing selected, exiting."
    exit 0
fi

if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    resolve_screenshots_dir
    # Normalize ".." / "." and trailing slashes for the systemd unit name.
    if [[ -n "$SCREENSHOTS_DIR" ]]; then
        SCREENSHOTS_DIR="$(realpath -m -- "$SCREENSHOTS_DIR" 2>/dev/null || printf '%s' "$SCREENSHOTS_DIR")"
    fi
    # Normalize "a/../b" and trailing slashes for the unit name.
    [[ -n "$SCREENSHOTS_DIR" ]] && SCREENSHOTS_DIR="$(cd "$SCREENSHOTS_DIR" 2>/dev/null && pwd || echo "$SCREENSHOTS_DIR")"
    if [[ -z "$SCREENSHOTS_DIR" ]]; then
        # --no-thumbnails + skipped screenshots would leave nothing to install.
        if [[ "$ENABLE_THUMBNAILS" != "1" ]]; then
            echo "Nothing selected, exiting."
            exit 0
        fi
        echo "Warning: screenshots were selected but no path was provided; screenshots will be skipped." >&2
        ENABLE_SCREENSHOTS=0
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

THUMBNAILS_MOUNT_UNIT=""
SCREENSHOTS_MOUNT_UNIT=""
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    THUMBNAILS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$THUMBNAILS_DIR")"
fi
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    SCREENSHOTS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$SCREENSHOTS_DIR")"
fi

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"
mkdir -p "$STATE_HOME"
cat > "$STATE_FILE" <<EOF
ENABLE_THUMBNAILS="$ENABLE_THUMBNAILS"
ENABLE_SCREENSHOTS="$ENABLE_SCREENSHOTS"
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
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    rm -rf "${THUMBNAILS_DIR:?}/"*
    mkdir -p "$THUMBNAILS_DIR"
else
    echo "Thumbnails directory skipped."
fi
mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user"
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    rm -rf "${SCREENSHOTS_DIR:?}/"*
    mkdir -p "$SCREENSHOTS_DIR"
else
    echo "Screenshots directory skipped."
fi

echo ">>> 2. Installing system .mount units (requires sudo)..."
mount_units=()
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    render_template "$SCRIPT_DIR/src/systemd/system/thumbnails.mount.template" | sudo tee "/etc/systemd/system/$THUMBNAILS_MOUNT_UNIT" > /dev/null
    mount_units+=( "$THUMBNAILS_MOUNT_UNIT" )
fi
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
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

echo ">>> Done!"
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    echo "    Thumbnails: $THUMBNAILS_DIR (tmpfs, unit: $THUMBNAILS_MOUNT_UNIT)"
else
    echo "    Thumbnails: skipped."
fi
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    echo "    Screenshots: $SCREENSHOTS_DIR (tmpfs, unit: $SCREENSHOTS_MOUNT_UNIT)"
else
    echo "    Screenshots: skipped."
fi
echo "    FIFO rotation service: tmpfs-bind-mounts-fifo-rotation.service"

echo "Установка завершена. Проверить: см. README.md → Verification"
