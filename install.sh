#!/bin/bash
set -eE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Target selection via ENABLE_* flags.
# The last conflicting flag wins, so the initial state is "not decided yet".
ENABLE_THUMBNAILS=""
ENABLE_SCREENSHOTS=""
SCREENSHOTS_DIR_ARG=""
THUMBNAILS_SIZE_ARG=""
SCREENSHOTS_SIZE_ARG=""
KEEP_CONTENT_ARG=""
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
        --size-thumbnails)
            if [[ $# -lt 2 ]]; then
                echo "Error: --size-thumbnails requires a size argument (e.g. 512M)." >&2
                exit 1
            fi
            THUMBNAILS_SIZE_ARG="$2"
            shift 2
            ;;
        --size-screenshots)
            if [[ $# -lt 2 ]]; then
                echo "Error: --size-screenshots requires a size argument (e.g. 256M)." >&2
                exit 1
            fi
            SCREENSHOTS_SIZE_ARG="$2"
            shift 2
            ;;
        --keep-content)
            KEEP_CONTENT_ARG=1
            shift
            ;;
        --wipe-content)
            KEEP_CONTENT_ARG=0
            shift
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
    echo "Usage: $0 [--only-thumbnails|--no-screenshots|--only-screenshots|--no-thumbnails|--all]" >&2
    echo "          [--screenshots-dir PATH] [--size-thumbnails SIZE] [--size-screenshots SIZE]" >&2
    echo "          [--keep-content|--wipe-content]" >&2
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

# Accepts 512M / 2G / 1024K / a bare number (interpreted as MiB).
# Prints the normalized form (uppercase suffix) used in units and state files.
normalize_size() {
    local s="${1^^}"
    s="${s//[[:space:]]/}"
    if [[ "$s" =~ ^[0-9]+$ ]]; then
        s="${s}M"
    fi
    if [[ "$s" =~ ^([1-9][0-9]*)([KMGT])$ ]]; then
        printf '%s' "$s"
        return 0
    fi
    return 1
}

size_to_kb() {
    local s="$1"
    local n="${s%?}"
    local u="${s: -1}"
    case "$u" in
        K) printf '%s' "$n" ;;
        M) printf '%s' "$(( n * 1024 ))" ;;
        G) printf '%s' "$(( n * 1024 * 1024 ))" ;;
        T) printf '%s' "$(( n * 1024 * 1024 * 1024 ))" ;;
        *) return 1 ;;
    esac
}

# Everything that is stored in tmpfs is kept below this share of the cap,
# leaving headroom before the mount runs out of space.
limit_kb_for_size() {
    printf '%s' "$(( $(size_to_kb "$1") * 88 / 100 ))"
}

ask_size() {
    local prompt="$1"
    local default_value="$2"
    local answer=""
    local normalized=""

    if [[ ! -t 0 ]]; then
        printf '%s' "$default_value"
        return 0
    fi

    while true; do
        read -r -p "$prompt [$default_value]: " answer || answer=""
        answer="${answer//[[:space:]]/}"
        if [[ -z "$answer" ]]; then
            answer="$default_value"
        fi
        if normalized="$(normalize_size "$answer")"; then
            printf '%s' "$normalized"
            return 0
        fi
        echo "Invalid size: '$answer'. Examples: 256M, 512M, 1G." >&2
    done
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

# ---- RAM caps ----
THUMBNAILS_SIZE=""
SCREENSHOTS_SIZE=""
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    if [[ -n "$THUMBNAILS_SIZE_ARG" ]]; then
        if ! THUMBNAILS_SIZE="$(normalize_size "$THUMBNAILS_SIZE_ARG")"; then
            echo "Error: invalid --size-thumbnails value: '$THUMBNAILS_SIZE_ARG'." >&2
            exit 1
        fi
    else
        THUMBNAILS_SIZE="$(ask_size "RAM cap for thumbnails tmpfs" "512M")"
    fi
fi
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    if [[ -n "$SCREENSHOTS_SIZE_ARG" ]]; then
        if ! SCREENSHOTS_SIZE="$(normalize_size "$SCREENSHOTS_SIZE_ARG")"; then
            echo "Error: invalid --size-screenshots value: '$SCREENSHOTS_SIZE_ARG'." >&2
            exit 1
        fi
    else
        SCREENSHOTS_SIZE="$(ask_size "RAM cap for screenshots tmpfs" "256M")"
    fi
fi

# ---- What to do with the current contents ----
# thumbnails are a regenerable cache: wiped silently by default.
# screenshots may hold things worth keeping: asked about, default "keep".
KEEP_THUMBNAILS=0
KEEP_SCREENSHOTS=0
if [[ "$KEEP_CONTENT_ARG" == "1" ]]; then
    [[ "$ENABLE_THUMBNAILS" == "1" ]] && KEEP_THUMBNAILS=1
    [[ "$ENABLE_SCREENSHOTS" == "1" ]] && KEEP_SCREENSHOTS=1
elif [[ "$KEEP_CONTENT_ARG" == "0" ]]; then
    : # explicit wipe requested
else
    if [[ "$ENABLE_SCREENSHOTS" == "1" && -t 0 ]]; then
        if ask_yes_no "Keep current contents of $SCREENSHOTS_DIR? (whatever does not fit in RAM stays in ${SCREENSHOTS_DIR}-backup)" "y"; then
            KEEP_SCREENSHOTS=1
        fi
    fi
fi

if [[ "$ENABLE_THUMBNAILS" == "1" && "$KEEP_THUMBNAILS" != "1" ]]; then
    echo "Existing thumbnails will be removed (they are regenerated automatically)."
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
THUMBNAILS_LIMIT_KB=0
SCREENSHOTS_LIMIT_KB=0
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    THUMBNAILS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$THUMBNAILS_DIR")"
    THUMBNAILS_LIMIT_KB="$(limit_kb_for_size "$THUMBNAILS_SIZE")"
fi
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    SCREENSHOTS_MOUNT_UNIT="$(systemd-escape -p --suffix=mount "$SCREENSHOTS_DIR")"
    SCREENSHOTS_LIMIT_KB="$(limit_kb_for_size "$SCREENSHOTS_SIZE")"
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
THUMBNAILS_SIZE="$THUMBNAILS_SIZE"
SCREENSHOTS_SIZE="$SCREENSHOTS_SIZE"
EOF

render_template() {
    sed -e "s|{{USER}}|$USER|g" \
        -e "s|{{UID}}|$(id -u)|g" \
        -e "s|{{GID}}|$(id -g)|g" \
        -e "s|{{HOME}}|$HOME|g" \
        -e "s|{{THUMBNAILS_DIR}}|$THUMBNAILS_DIR|g" \
        -e "s|{{SCREENSHOTS_DIR}}|$SCREENSHOTS_DIR|g" \
        -e "s|{{THUMBNAILS_SIZE}}|$THUMBNAILS_SIZE|g" \
        -e "s|{{SCREENSHOTS_SIZE}}|$SCREENSHOTS_SIZE|g" "$1"
}

is_tmpfs_mount() {
    [[ "$(findmnt -rn -o FSTYPE -T "$1" 2>/dev/null)" == "tmpfs" ]]
}

STAGED_DIRS=()
STAGED_BACKUPS=()
MOUNT_UNITS_INSTALLED=()
LEFTOVER_BACKUPS=()

stage_dir() {
    local dir="$1"
    local staging="${dir}-backup"
    local mode=""

    if [[ -e "$staging" ]]; then
        staging="${dir}-backup-$(date +%Y%m%d-%H%M%S)"
    fi
    mode="$(stat -c '%a' "$dir")"
    mv -- "$dir" "$staging"
    mkdir -p -- "$dir"
    chmod "$mode" -- "$dir"
    STAGED_DIRS+=( "$dir" )
    STAGED_BACKUPS+=( "$staging" )
    echo "    Moved aside: $dir -> $staging"
}

prepare_dir() {
    local dir="$1"
    local keep="$2"

    if is_tmpfs_mount "$dir"; then
        echo "    $dir is already on tmpfs; leaving its contents as is."
        mkdir -p -- "$dir"
        return 0
    fi
    if [[ "$keep" == "1" && -d "$dir" ]] && [[ -n "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
        stage_dir "$dir"
    else
        mkdir -p -- "$dir"
        find "$dir" -mindepth 1 -delete
    fi
}

# Move the newest files back into tmpfs until the soft limit is reached;
# whatever does not fit stays in the staging directory.
restore_staged() {
    local dir="$1"
    local staging="$2"
    local limit_kb="$3"
    local used=0
    local rec=""
    local path=""
    local rel=""
    local size_kb=0

    [[ -d "$staging" ]] || return 0

    while IFS= read -r -d '' rec; do
        path="${rec#* }"
        [[ -f "$path" && ! -L "$path" ]] || continue
        size_kb=$(( ( $(stat -c '%s' -- "$path") + 1023 ) / 1024 ))
        if (( used + size_kb > limit_kb )); then
            continue
        fi
        rel="${path#"$staging"/}"
        mkdir -p -- "$dir/$(dirname -- "$rel")"
        mv -- "$path" "$dir/$rel"
        used=$(( used + size_kb ))
    done < <(find "$staging" -type f -printf '%T@ %p\0' 2>/dev/null | sort -z -rn)

    find "$staging" -mindepth 1 -depth -type d -empty -delete 2>/dev/null || true
}

rollback_install() {
    local rc=$?
    set +e
    local i=0
    local dir=""
    local staging=""
    local unit=""

    echo "!!! Installation failed; rolling back..." >&2
    for i in "${!STAGED_DIRS[@]}"; do
        dir="${STAGED_DIRS[$i]}"
        staging="${STAGED_BACKUPS[$i]}"
        [[ -d "$staging" ]] || continue
        if is_tmpfs_mount "$dir"; then
            sudo systemctl stop "$(systemd-escape -p --suffix=mount "$dir")" 2>/dev/null
        fi
        find "$staging" -mindepth 1 -maxdepth 1 -exec mv -- {} "$dir/" \; 2>/dev/null
        rmdir "$staging" 2>/dev/null
        echo "    Restored: $dir (from $staging)" >&2
    done
    for unit in "${MOUNT_UNITS_INSTALLED[@]}"; do
        sudo systemctl disable --now "$unit" 2>/dev/null
        sudo rm -f "/etc/systemd/system/$unit"
    done
    if [[ ${#MOUNT_UNITS_INSTALLED[@]} -gt 0 ]]; then
        sudo systemctl daemon-reload 2>/dev/null
    fi
    systemctl --user disable --now tmpfs-bind-mounts-fifo-rotation.service 2>/dev/null
    rm -f "$HOME/.config/systemd/user/tmpfs-bind-mounts-fifo-rotation.service"
    rm -f "$HOME/.local/bin/tmpfs-bind-mounts-fifo-rotation.sh"
    systemctl --user daemon-reload 2>/dev/null
    rm -f "$STATE_FILE" 2>/dev/null
    echo "!!! Rollback finished. Directories and units are back to their previous state." >&2
    exit "$rc"
}
trap rollback_install ERR

echo ">>> 1. Preparing directories..."
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    prepare_dir "$THUMBNAILS_DIR" "$KEEP_THUMBNAILS"
else
    echo "Thumbnails directory skipped."
fi
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    prepare_dir "$SCREENSHOTS_DIR" "$KEEP_SCREENSHOTS"
else
    echo "Screenshots directory skipped."
fi
mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user"

echo ">>> 2. Installing system .mount units (requires sudo)..."
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    render_template "$SCRIPT_DIR/src/systemd/system/thumbnails.mount.template" | sudo tee "/etc/systemd/system/$THUMBNAILS_MOUNT_UNIT" > /dev/null
    MOUNT_UNITS_INSTALLED+=( "$THUMBNAILS_MOUNT_UNIT" )
fi
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    render_template "$SCRIPT_DIR/src/systemd/system/screenshots.mount.template" | sudo tee "/etc/systemd/system/$SCREENSHOTS_MOUNT_UNIT" > /dev/null
    MOUNT_UNITS_INSTALLED+=( "$SCREENSHOTS_MOUNT_UNIT" )
fi

sudo systemctl daemon-reload
sudo systemctl enable --now "${MOUNT_UNITS_INSTALLED[@]}"

echo ">>> 3. Restoring preserved contents..."
for i in "${!STAGED_DIRS[@]}"; do
    dir="${STAGED_DIRS[$i]}"
    staging="${STAGED_BACKUPS[$i]}"
    if [[ "$dir" == "$THUMBNAILS_DIR" ]]; then
        limit_kb="$THUMBNAILS_LIMIT_KB"
    else
        limit_kb="$SCREENSHOTS_LIMIT_KB"
    fi
    restore_staged "$dir" "$staging" "$limit_kb"
    if [[ -d "$staging" ]] && [[ -z "$(find "$staging" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
        rmdir "$staging"
        echo "    All of $dir fit in RAM; removed $staging."
    elif [[ -d "$staging" ]]; then
        LEFTOVER_BACKUPS+=( "$staging" )
        echo "    $dir: restored what fit in RAM."
    fi
done

echo ">>> 4. Installing FIFO rotation script and user service..."
install -m 755 "$SCRIPT_DIR/src/bin/tmpfs-bind-mounts-fifo-rotation.sh" "$HOME/.local/bin/"
install -m 644 "$SCRIPT_DIR/src/systemd/user/tmpfs-bind-mounts-fifo-rotation.service" "$HOME/.config/systemd/user/"

systemctl --user daemon-reload
systemctl --user enable --now tmpfs-bind-mounts-fifo-rotation.service

trap - ERR

echo ">>> Done!"
if [[ "$ENABLE_THUMBNAILS" == "1" ]]; then
    echo "    Thumbnails: $THUMBNAILS_DIR ($THUMBNAILS_SIZE, unit: $THUMBNAILS_MOUNT_UNIT)"
else
    echo "    Thumbnails: skipped."
fi
if [[ "$ENABLE_SCREENSHOTS" == "1" ]]; then
    echo "    Screenshots: $SCREENSHOTS_DIR ($SCREENSHOTS_SIZE, unit: $SCREENSHOTS_MOUNT_UNIT)"
else
    echo "    Screenshots: skipped."
fi
echo "    FIFO rotation service: tmpfs-bind-mounts-fifo-rotation.service"

if [[ ${#LEFTOVER_BACKUPS[@]} -gt 0 ]]; then
    echo
    echo "Did not fit in RAM and was left untouched in:"
    for staging in "${LEFTOVER_BACKUPS[@]}"; do
        echo "    $staging ($(du -sh -- "$staging" 2>/dev/null | cut -f1))"
    done
    if [[ -t 0 ]]; then
        if ask_yes_no "Delete the leftover copies now?" "n"; then
            for staging in "${LEFTOVER_BACKUPS[@]}"; do
                rm -rf -- "$staging"
            done
            echo "    Leftover copies removed."
        else
            echo "    Leftover copies kept."
        fi
    else
        echo "    Leftover copies kept."
    fi
fi

echo
echo "Note: anything stored in tmpfs is lost on reboot or shutdown."
echo "To revert everything (unmount, restore disk storage): ./uninstall.sh"
echo "Установка завершена. Проверить: см. README.md → Verification"
