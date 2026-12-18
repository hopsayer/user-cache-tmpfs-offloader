#!/bin/bash
set -eE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}/user-cache-tmpfs-offloader"
STATE_FILE="$STATE_HOME/paths.env"
LOG_FILE="$STATE_HOME/install.log"
FSTAB_FILE="${FSTAB_FILE:-/etc/fstab}"
FSTAB_HELPER="$SCRIPT_DIR/src/bin/tmpfs-offloader-fstab.sh"

STEP="preflight"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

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

# Everything stored in tmpfs is kept below this share of the cap,
# leaving headroom before the mount runs out of space.
limit_kb_for_size() {
    printf '%s' "$(( $(size_to_kb "$1") * 88 / 100 ))"
}

ask_size() {
    local prompt="$1"
    local default_value="$2"
    local answer=""
    local normalized=""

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

# ---------------------------------------------------------------------------
# Arguments (non-interactive mode)
# ---------------------------------------------------------------------------

TARGET_SPECS=()
KEEP_CONTENT_ARG=""

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]

Without options the installer runs interactively: it shows a menu of
candidate targets and asks for a RAM cap and what to do with the contents
of each one.

Non-interactive options (passing --target disables every prompt):
  --target PATH[:SIZE]   Mount PATH in tmpfs. SIZE defaults to 512M for
                         cache-like names, 256M otherwise. Repeatable.
  --keep-content         Keep current contents: whatever fits is restored
                         into tmpfs, the rest stays in <path>-backup.
  --wipe-content         Wipe current contents without asking (default).
  -h, --help             Show this help.

Details: docs/non-interactive.md
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target)
            if [[ $# -lt 2 ]]; then
                echo "Error: --target requires a path argument." >&2
                exit 1
            fi
            TARGET_SPECS+=( "$2" )
            shift 2
            ;;
        --target=*)
            TARGET_SPECS+=( "${1#--target=}" )
            shift
            ;;
        --keep-content)
            KEEP_CONTENT_ARG=1
            shift
            ;;
        --wipe-content)
            KEEP_CONTENT_ARG=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

NONINTERACTIVE=0
[[ ${#TARGET_SPECS[@]} -gt 0 ]] && NONINTERACTIVE=1

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

if [ "$EUID" -eq 0 ]; then
    echo "Error: Run this script as a regular user (it will ask for sudo when needed)." >&2
    exit 1
fi

if [[ ! -t 0 && "$NONINTERACTIVE" != "1" ]]; then
    echo "Error: no terminal available and no --target given." >&2
    echo "Run it in a terminal, or use the non-interactive options (see --help)." >&2
    exit 1
fi

if ! command -v inotifywait >/dev/null 2>&1; then
    echo "Error: 'inotifywait' is not installed. Please install 'inotify-tools' first." >&2
    exit 1
fi

if [[ ! -x "$FSTAB_HELPER" ]]; then
    echo "Error: missing executable helper: $FSTAB_HELPER" >&2
    exit 1
fi

mkdir -p "$STATE_HOME"
# Keep a full log of the run; overwritten on every install.
exec > >(tee "$LOG_FILE") 2>&1

# ---------------------------------------------------------------------------
# Target candidates
# ---------------------------------------------------------------------------

# Detect XDG paths without guessing localized names.
THUMBNAILS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/thumbnails"
PICTURES_DIR=""
if command -v xdg-user-dir >/dev/null 2>&1; then
    PICTURES_DIR="$(xdg-user-dir PICTURES 2>/dev/null || true)"
fi
if [[ -z "${PICTURES_DIR:-}" ]]; then
    PICTURES_DIR="$HOME/Pictures"
fi

# Parallel arrays describing every proposed / chosen directory.
CAND_PATHS=()
CAND_SELECTED=()
CAND_CACHE=()
CAND_DEFAULT_SIZE=()

add_candidate() {
    local path="$1"
    local selected="$2"
    local is_cache="$3"
    local default_size="$4"
    local i

    path="$(realpath -m -- "$path" 2>/dev/null || printf '%s' "$path")"
    for i in "${!CAND_PATHS[@]}"; do
        [[ "${CAND_PATHS[$i]}" == "$path" ]] && return 0
    done
    CAND_PATHS+=( "$path" )
    CAND_SELECTED+=( "$selected" )
    CAND_CACHE+=( "$is_cache" )
    CAND_DEFAULT_SIZE+=( "$default_size" )
}

# Thumbnails are a regenerable cache: proposed first, selected, wiped by default.
add_candidate "$THUMBNAILS_DIR" 1 1 512M

# Subdirectories of the XDG Pictures directory. Ones that look like a
# screenshots folder are preselected; everything else is offered but off.
if [[ -d "$PICTURES_DIR" ]]; then
    while IFS= read -r subdir; do
        [[ -n "$subdir" ]] || continue
        base="$(basename -- "$subdir")"
        if [[ "${base,,}" =~ (screen|сним|скрин|snim) ]]; then
            add_candidate "$subdir" 1 0 256M
        else
            add_candidate "$subdir" 0 0 256M
        fi
    done < <(find "$PICTURES_DIR" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null | sort)
fi

render_menu() {
    local i
    echo
    echo "Targets:"
    for i in "${!CAND_PATHS[@]}"; do
        if [[ "${CAND_SELECTED[$i]}" == "1" ]]; then
            printf '  %2d) [x] %s\n' "$(( i + 1 ))" "${CAND_PATHS[$i]}"
        else
            printf '  %2d) [ ] %s\n' "$(( i + 1 ))" "${CAND_PATHS[$i]}"
        fi
    done
    echo "  c) add a custom path"
    echo "Numbers toggle entries, 'c' adds a path, Enter accepts."
}

is_cache_like() {
    local base
    base="$(basename -- "$1")"
    [[ "${base,,}" =~ (thumbnails|cache) ]]
}

# Adds a custom path to the candidate list (already validated by caller).
add_custom_candidate() {
    local path="$1"
    local size="${2:-}"

    path="$(realpath -m -- "$path" 2>/dev/null || printf '%s' "$path")"
    if [[ "$path" == "/" || "$path" == "$HOME" ]]; then
        echo "Refusing to use $path as a target." >&2
        return 1
    fi
    if [[ -e "$path" && ! -d "$path" ]]; then
        echo "Not a directory: $path" >&2
        return 1
    fi
    if is_cache_like "$path"; then
        add_candidate "$path" 1 1 "${size:-512M}"
    else
        add_candidate "$path" 1 0 "${size:-256M}"
    fi
}

if [[ "$NONINTERACTIVE" == "1" ]]; then
    TARGET_PATHS=()
    TARGET_CACHE=()
    TARGET_SIZES=()
    TARGET_KEEP=()

    for spec in "${TARGET_SPECS[@]}"; do
        spec_path="$spec"
        spec_size=""
        if [[ "$spec" == *:* ]]; then
            suffix="${spec##*:}"
            if candidate_size="$(normalize_size "$suffix" 2>/dev/null)"; then
                spec_size="$candidate_size"
                spec_path="${spec%:*}"
            fi
        fi
        spec_path="${spec_path/#\~/$HOME}"
        if [[ -z "$spec_path" ]]; then
            echo "Error: empty target path in '$spec'." >&2
            exit 1
        fi
        if [[ "$spec_path" != /* ]]; then
            spec_path="$PWD/$spec_path"
        fi
        spec_path="$(realpath -m -- "$spec_path" 2>/dev/null || printf '%s' "$spec_path")"
        if [[ "$spec_path" == "/" || "$spec_path" == "$HOME" ]]; then
            echo "Refusing to use $spec_path as a target." >&2
            exit 1
        fi
        if [[ -e "$spec_path" && ! -d "$spec_path" ]]; then
            echo "Error: not a directory: $spec_path" >&2
            exit 1
        fi
        for existing in "${TARGET_PATHS[@]}"; do
            if [[ "$existing" == "$spec_path" ]]; then
                echo "Error: duplicate target: $spec_path" >&2
                exit 1
            fi
        done
        if is_cache_like "$spec_path"; then
            TARGET_CACHE+=( 1 )
            TARGET_SIZES+=( "${spec_size:-512M}" )
        else
            TARGET_CACHE+=( 0 )
            TARGET_SIZES+=( "${spec_size:-256M}" )
        fi
        TARGET_PATHS+=( "$spec_path" )
    done

    for i in "${!TARGET_PATHS[@]}"; do
        if [[ "$KEEP_CONTENT_ARG" == "1" ]]; then
            TARGET_KEEP+=( 1 )
            echo "Keeping current contents of ${TARGET_PATHS[$i]}."
        else
            TARGET_KEEP+=( 0 )
            echo "Existing contents of ${TARGET_PATHS[$i]} will be removed."
        fi
    done
else
    while true; do
        render_menu
        read -r -p "Selection: " selection || selection=""
        selection="${selection//,/ }"
        [[ -z "${selection//[[:space:]]/}" ]] && break
        for token in $selection; do
            if [[ "$token" == "c" || "$token" == "C" ]]; then
                read -r -p "Path: " custom_path || custom_path=""
                custom_path="${custom_path/#\~/$HOME}"
                custom_path="${custom_path//[[:space:]]/}"
                if [[ -n "$custom_path" ]]; then
                    [[ "$custom_path" != /* ]] && custom_path="$PWD/$custom_path"
                    add_custom_candidate "$custom_path" || true
                fi
            elif [[ "$token" =~ ^[0-9]+$ ]] && (( token >= 1 && token <= ${#CAND_PATHS[@]} )); then
                if [[ "${CAND_SELECTED[$((token-1))]}" == "1" ]]; then
                    CAND_SELECTED[$((token-1))]=0
                else
                    CAND_SELECTED[$((token-1))]=1
                fi
            else
                echo "Unknown choice: $token" >&2
            fi
        done
    done

    TARGET_PATHS=()
    TARGET_CACHE=()
    TARGET_DEFAULT_SIZES=()
    for i in "${!CAND_PATHS[@]}"; do
        [[ "${CAND_SELECTED[$i]}" == "1" ]] || continue
        TARGET_PATHS+=( "${CAND_PATHS[$i]}" )
        TARGET_CACHE+=( "${CAND_CACHE[$i]}" )
        TARGET_DEFAULT_SIZES+=( "${CAND_DEFAULT_SIZE[$i]}" )
    done

    if [[ ${#TARGET_PATHS[@]} -eq 0 ]]; then
        echo "Nothing selected, exiting."
        exit 0
    fi

    TARGET_SIZES=()
    TARGET_KEEP=()
    for i in "${!TARGET_PATHS[@]}"; do
        TARGET_SIZES+=( "$(ask_size "RAM cap for ${TARGET_PATHS[$i]}" "${TARGET_DEFAULT_SIZES[$i]}")" )
    done

    for i in "${!TARGET_PATHS[@]}"; do
        if [[ "${TARGET_CACHE[$i]}" == "1" ]]; then
            TARGET_KEEP+=( 0 )
            echo "Existing contents of ${TARGET_PATHS[$i]} will be removed (cache, regenerated automatically)."
        else
            if ask_yes_no "Keep current contents of ${TARGET_PATHS[$i]}? (whatever does not fit in RAM stays in ${TARGET_PATHS[$i]}-backup)" "y"; then
                TARGET_KEEP+=( 1 )
                echo "Will keep current contents of ${TARGET_PATHS[$i]} (whatever does not fit in RAM stays in ${TARGET_PATHS[$i]}-backup)."
            else
                TARGET_KEEP+=( 0 )
                echo "Current contents of ${TARGET_PATHS[$i]} will be wiped."
            fi
        fi
    done
fi

# Derived values.
TARGET_UNITS=()
TARGET_LIMITS=()
for i in "${!TARGET_PATHS[@]}"; do
    TARGET_UNITS+=( "$(systemd-escape -p --suffix=mount "${TARGET_PATHS[$i]}")" )
    TARGET_LIMITS+=( "$(limit_kb_for_size "${TARGET_SIZES[$i]}")" )
done

# Fail early if the fstab file cannot be safely edited (broken markers,
# unparseable content), before touching directories or systemd units.
"$FSTAB_HELPER" check --file "$FSTAB_FILE" "${TARGET_PATHS[@]}"

{
    echo "TARGET_COUNT=\"${#TARGET_PATHS[@]}\""
    for i in "${!TARGET_PATHS[@]}"; do
        n=$(( i + 1 ))
        echo "TARGET_${n}_PATH=\"${TARGET_PATHS[$i]}\""
        echo "TARGET_${n}_SIZE=\"${TARGET_SIZES[$i]}\""
        echo "TARGET_${n}_UNIT=\"${TARGET_UNITS[$i]}\""
    done
} > "$STATE_FILE"

# ---------------------------------------------------------------------------
# Transaction helpers
# ---------------------------------------------------------------------------

render_template() {
    local path="$1"
    local size="$2"
    sed -e "s|{{USER}}|$USER|g" \
        -e "s|{{UID}}|$(id -u)|g" \
        -e "s|{{GID}}|$(id -g)|g" \
        -e "s|{{HOME}}|$HOME|g" \
        -e "s|{{TARGET_PATH}}|$path|g" \
        -e "s|{{TARGET_SIZE}}|$size|g" \
        "$SCRIPT_DIR/src/systemd/system/tmpfs.mount.template"
}

is_tmpfs_mount() {
    [[ "$(findmnt -rn -o FSTYPE -T "$1" 2>/dev/null)" == "tmpfs" ]]
}

STAGED_DIRS=()
STAGED_BACKUPS=()
STAGED_LIMITS=()
MOUNT_UNITS_INSTALLED=()
LEFTOVER_BACKUPS=()
FSTAB_BACKUP=""

stage_dir() {
    local dir="$1"
    local limit_kb="$2"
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
    STAGED_LIMITS+=( "$limit_kb" )
    echo "    Moved aside: $dir -> $staging"
}

prepare_dir() {
    local dir="$1"
    local keep="$2"
    local limit_kb="$3"

    if is_tmpfs_mount "$dir"; then
        echo "    $dir is already on tmpfs; leaving its contents as is."
        mkdir -p -- "$dir"
        return 0
    fi
    if [[ "$keep" == "1" && -d "$dir" ]] && [[ -n "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
        stage_dir "$dir" "$limit_kb"
    elif [[ "$keep" == "1" ]]; then
        echo "    $dir is empty; nothing to preserve."
        mkdir -p -- "$dir"
    else
        mkdir -p -- "$dir"
        find "$dir" -mindepth 1 -delete
    fi
}

# Move the newest files back into tmpfs until the soft limit is reached.
# Files keep their mtime (rename on the same filesystem), so the FIFO
# rotator's oldest-first ordering matches the original one.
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
    local failed_cmd="$BASH_COMMAND"
    set +e
    local i=0
    local dir=""
    local staging=""
    local unit=""

    echo
    echo "!!! Installation failed." >&2
    echo "!!! Step:    ${STEP:-unknown}" >&2
    echo "!!! Command: $failed_cmd" >&2
    echo "!!! Exit:    $rc" >&2
    echo "!!! Log:     $LOG_FILE" >&2
    echo "!!! Rolling back..." >&2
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
    if [[ -n "${FSTAB_BACKUP:-}" && -f "$FSTAB_BACKUP" ]]; then
        if "$FSTAB_HELPER" restore --file "$FSTAB_FILE" "$FSTAB_BACKUP" 2>/dev/null; then
            echo "    Restored fstab: $FSTAB_FILE" >&2
            rm -f -- "$FSTAB_BACKUP" 2>/dev/null
            FSTAB_BACKUP=""
            sudo systemctl daemon-reload 2>/dev/null
        else
            echo "    WARNING: could not restore fstab; backup kept at $FSTAB_BACKUP" >&2
        fi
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

# ---------------------------------------------------------------------------
# Installation
# ---------------------------------------------------------------------------

STEP="preparing directories"
echo ">>> 1. Preparing directories..."
for i in "${!TARGET_PATHS[@]}"; do
    prepare_dir "${TARGET_PATHS[$i]}" "${TARGET_KEEP[$i]}" "${TARGET_LIMITS[$i]}"
done
mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user"

STEP="installing system mount units"
echo ">>> 2. Installing system .mount units (requires sudo)..."
for i in "${!TARGET_PATHS[@]}"; do
    render_template "${TARGET_PATHS[$i]}" "${TARGET_SIZES[$i]}" | sudo tee "/etc/systemd/system/${TARGET_UNITS[$i]}" > /dev/null
    MOUNT_UNITS_INSTALLED+=( "${TARGET_UNITS[$i]}" )
done
sudo systemctl daemon-reload
sudo systemctl enable --now "${MOUNT_UNITS_INSTALLED[@]}"

STEP="configuring fstab gvfs visibility"
echo ">>> 3. Hiding mounts from gvfs/Nautilus (fstab metadata)..."
FSTAB_BACKUP="$(mktemp)"
cp -- "$FSTAB_FILE" "$FSTAB_BACKUP"
"$FSTAB_HELPER" apply --file "$FSTAB_FILE" "${TARGET_PATHS[@]}"
sudo systemctl daemon-reload
systemctl --user try-restart gvfs-udisks2-volume-monitor.service >/dev/null 2>&1 || true

STEP="restoring preserved contents"
echo ">>> 4. Restoring preserved contents..."
for i in "${!STAGED_DIRS[@]}"; do
    dir="${STAGED_DIRS[$i]}"
    staging="${STAGED_BACKUPS[$i]}"
    limit_kb="${STAGED_LIMITS[$i]}"
    restore_staged "$dir" "$staging" "$limit_kb"
    if [[ -d "$staging" ]] && [[ -z "$(find "$staging" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
        rmdir "$staging"
        echo "    All of $dir fit in RAM; removed $staging."
    elif [[ -d "$staging" ]]; then
        LEFTOVER_BACKUPS+=( "$staging" )
        echo "    $dir: restored what fit in RAM."
    fi
done

STEP="installing user rotation service"
echo ">>> 5. Installing FIFO rotation script and user service..."
install -m 755 "$SCRIPT_DIR/src/bin/tmpfs-bind-mounts-fifo-rotation.sh" "$HOME/.local/bin/"
install -m 644 "$SCRIPT_DIR/src/systemd/user/tmpfs-bind-mounts-fifo-rotation.service" "$HOME/.config/systemd/user/"

systemctl --user daemon-reload
systemctl --user enable --now tmpfs-bind-mounts-fifo-rotation.service

trap - ERR

if [[ -n "$FSTAB_BACKUP" && -f "$FSTAB_BACKUP" ]]; then
    rm -f -- "$FSTAB_BACKUP"
    FSTAB_BACKUP=""
fi

STEP="done"
echo ">>> Done!"
for i in "${!TARGET_PATHS[@]}"; do
    echo "    ${TARGET_PATHS[$i]}: ${TARGET_SIZES[$i]} (unit: ${TARGET_UNITS[$i]})"
done
echo "    FIFO rotation service: tmpfs-bind-mounts-fifo-rotation.service"
echo "    Log: $LOG_FILE"

if [[ ${#LEFTOVER_BACKUPS[@]} -gt 0 ]]; then
    echo
    echo "Did not fit in RAM and was left untouched in:"
    for staging in "${LEFTOVER_BACKUPS[@]}"; do
        echo "    $staging ($(du -sh -- "$staging" 2>/dev/null | cut -f1))"
    done
    if ask_yes_no "Delete the leftover copies now?" "n"; then
        for staging in "${LEFTOVER_BACKUPS[@]}"; do
            rm -rf -- "$staging"
        done
        echo "    Leftover copies removed."
    else
        echo "    Leftover copies kept."
    fi
fi

echo
echo "Note: anything stored in tmpfs is lost on reboot or shutdown."
echo "To revert everything (unmount, restore disk storage): ./uninstall.sh"
echo "Installation complete. See README.md -> Verification for manual checks."
