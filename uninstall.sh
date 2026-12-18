#!/bin/bash
set -e

if [ "$EUID" -eq 0 ]; then
    echo "Error: Run this script as a regular user (it will ask for sudo when needed)." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"
FSTAB_FILE="${FSTAB_FILE:-/etc/fstab}"
FSTAB_HELPER="$SCRIPT_DIR/src/bin/tmpfs-offloader-fstab.sh"

ASSUME_YES=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -y|--yes)
            ASSUME_YES=1
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [-y|--yes]"
            echo "Unmounts tmpfs targets, rescuing their contents back to disk first."
            exit 0
            ;;
        *)
            echo "Error: unknown option: $1" >&2
            exit 1
            ;;
    esac
done

ask_yes_no() {
    local prompt="$1"
    local default_answer="$2"
    local answer=""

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

is_tmpfs_mount() {
    [[ "$(findmnt -rn -o FSTYPE -T "$1" 2>/dev/null)" == "tmpfs" ]]
}

dir_is_nonempty() {
    [[ -n "$(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]
}

UNITS=()
TARGET_PATHS=()

if [[ -f "$STATE_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$STATE_FILE"
fi

if [[ -z "${TARGET_COUNT:-}" ]]; then
    echo "Error: no target list found in $STATE_FILE; nothing to uninstall." >&2
    exit 1
fi

for (( n = 1; n <= TARGET_COUNT; n++ )); do
    unit_var="TARGET_${n}_UNIT"
    path_var="TARGET_${n}_PATH"
    if [[ -n "${!unit_var:-}" ]]; then
        UNITS+=( "${!unit_var}" )
        TARGET_PATHS+=( "${!path_var:-}" )
    fi
done

INTERACTIVE=0
[[ -t 0 ]] && INTERACTIVE=1

# Decide how to handle data living in tmpfs before touching anything.
# Unmounting tmpfs discards its contents, so by default rescue them into
# <path>-backup on disk and move them back after the unmount.
RESCUE_STAGINGS=()
for i in "${!TARGET_PATHS[@]}"; do
    dir="${TARGET_PATHS[$i]}"
    staging=""

    if [[ -n "$dir" ]] && is_tmpfs_mount "$dir" && dir_is_nonempty "$dir"; then
        staging="${dir}-backup"
        if [[ -e "$staging" ]]; then
            staging="${dir}-backup-$(date +%Y%m%d-%H%M%S)"
        fi

        if [[ "$INTERACTIVE" == "1" && "$ASSUME_YES" != "1" ]]; then
            echo
            echo "Warning: $dir is a tmpfs mount; its files exist only in RAM."
            echo "Unmounting it will permanently lose those files."
            if ! ask_yes_no "Copy contents to $staging before unmounting?" "y"; then
                if ! ask_yes_no "Unmount WITHOUT saving? All files in $dir will be lost" "n"; then
                    echo "Aborted. Nothing was changed." >&2
                    exit 1
                fi
                staging=""
            fi
        fi
    fi

    RESCUE_STAGINGS+=( "$staging" )
done

echo ">>> 1. Stopping and removing user FIFO service..."
systemctl --user disable --now tmpfs-bind-mounts-fifo-rotation.service 2>/dev/null || true
rm -f "$HOME/.config/systemd/user/tmpfs-bind-mounts-fifo-rotation.service"
rm -f "$HOME/.local/bin/tmpfs-bind-mounts-fifo-rotation.sh"
systemctl --user daemon-reload

echo ">>> 2. Unmounting and removing system .mount units (requires sudo)..."
for i in "${!UNITS[@]}"; do
    unit="${UNITS[$i]}"
    dir="${TARGET_PATHS[$i]:-}"
    staging="${RESCUE_STAGINGS[$i]:-}"

    if [[ -n "$staging" ]]; then
        echo "    Saving contents of $dir -> $staging..."
        mkdir -p -- "$staging"
        chmod --reference="$dir" -- "$staging" 2>/dev/null || true
        cp -a -- "$dir/." "$staging/"
    fi

    sudo systemctl disable --now "$unit" 2>/dev/null || true
    sudo rm -f "/etc/systemd/system/$unit"

    if [[ -n "$staging" ]]; then
        if dir_is_nonempty "$dir"; then
            echo "    $dir is not empty after unmount; rescued copy left in $staging" >&2
        else
            find "$staging" -mindepth 1 -maxdepth 1 -exec mv -- {} "$dir/" \;
            rmdir -- "$staging" 2>/dev/null || true
            echo "    Restored contents to $dir"
        fi
    fi
done
sudo systemctl daemon-reload

echo ">>> 3. Removing managed fstab entries (gvfs/Nautilus visibility)..."
if [[ -x "$FSTAB_HELPER" ]]; then
    "$FSTAB_HELPER" remove --file "$FSTAB_FILE"
    sudo systemctl daemon-reload || true
    systemctl --user try-restart gvfs-udisks2-volume-monitor.service >/dev/null 2>&1 || true
else
    echo "Warning: helper not found at $FSTAB_HELPER; skipping fstab cleanup." >&2
fi

echo ">>> 4. Removing state file..."
rm -f "$STATE_FILE" "$STATE_HOME/install.log"
rmdir --ignore-fail-on-non-empty "$STATE_HOME"

echo ">>> Uninstalled cleanly. Directories are back on regular disk storage."
