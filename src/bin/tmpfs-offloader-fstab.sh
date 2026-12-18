#!/bin/bash
# Manage the fstab block that hides tmpfs mounts from gvfs/Nautilus.
#
# gvfs reads x-gvfs-hide from /etc/fstab (systemd .mount units are mounted via
# mount(2) and do not write userspace options to utab), so a noauto fstab
# entry is the only reliable way to hide a systemd-mounted tmpfs.
#
# The block is delimited by markers, rewritten on repeated installs and
# removed by uninstall. The file is validated with findmnt before replacing it.
set -euo pipefail

MARK_BEGIN="# BEGIN user-cache-tmpfs-offloader (managed, do not edit)"
MARK_END="# END user-cache-tmpfs-offloader"

FSTAB_FILE="/etc/fstab"
COMMAND=""
TARGETS=()

die() {
    echo "Error: $*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: tmpfs-offloader-fstab.sh COMMAND [--file PATH] [ARGS]

Commands:
  apply [TARGET...]       Rewrite the managed fstab block for visible TARGETs
  remove                  Remove the managed fstab block
  check [TARGET...]       Validate the result without writing anything
  restore BACKUP_FILE     Restore the fstab file from BACKUP_FILE

Options:
  --file PATH             fstab file to operate on (default: /etc/fstab)
  -h, --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        apply|remove|check|restore)
            [[ -z "$COMMAND" ]] || die "only one command may be given"
            COMMAND="$1"
            shift
            ;;
        --file)
            [[ $# -ge 2 ]] || die "--file requires a path"
            FSTAB_FILE="$2"
            shift 2
            ;;
        --file=*)
            FSTAB_FILE="${1#--file=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [[ $# -gt 0 ]]; do
                TARGETS+=("$1")
                shift
            done
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            TARGETS+=("$1")
            shift
            ;;
    esac
done

[[ -n "$COMMAND" ]] || { usage >&2; exit 1; }
[[ -n "$FSTAB_FILE" ]] || die "empty fstab path"
[[ -e "$FSTAB_FILE" ]] || die "fstab file not found: $FSTAB_FILE"

WORKDIR="$(mktemp -d)"
ROOT_TMP=""
cleanup() {
    rm -rf -- "$WORKDIR"
    if [[ -n "$ROOT_TMP" ]]; then
        sudo rm -f -- "$ROOT_TMP" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# fstab fields are whitespace-separated; encode whitespace and backslashes
# the same way mount(8)/GLib expect (octal escapes).
escape_fstab_field() {
    local value="$1"
    value="${value//\\/\\134}"
    value="${value// /\\040}"
    value="${value//$'\t'/\\011}"
    value="${value//$'\n'/\\012}"
    printf '%s' "$value"
}

# Use sudo only when the target file is not writable by the current user.
needs_sudo() {
    local target="$1"
    if [[ -e "$target" ]]; then
        [[ ! -w "$target" ]]
    else
        [[ ! -w "$(dirname -- "$target")" ]]
    fi
}

build_block() {
    local block_file="$1"
    local target escaped
    local -A seen=()

    : > "$block_file"

    for target in "${TARGETS[@]}"; do
        [[ -n "$target" ]] || die "empty target path"
        [[ "$target" == /* ]] || die "target must be an absolute path: $target"
        [[ "$target" != "/" ]] || die "refusing to manage /"

        # gvfs already hides mounts whose path contains a hidden component.
        [[ "$target" == *"/."* ]] && continue

        [[ -n "${seen[$target]:-}" ]] && continue
        seen["$target"]=1

        escaped="$(escape_fstab_field "$target")"
        if [[ ! -s "$block_file" ]]; then
            echo "$MARK_BEGIN" >> "$block_file"
        fi
        printf 'tmpfs %s tmpfs noauto,x-gvfs-hide 0 0\n' "$escaped" >> "$block_file"
    done

    if [[ -s "$block_file" ]]; then
        echo "$MARK_END" >> "$block_file"
    fi
}

build_candidate() {
    local candidate="$1"
    local block_file="$2"
    local body="$WORKDIR/body"

    # Strip an existing managed block. Malformed markers are an error so that
    # a damaged file is never silently truncated.
    if ! awk -v b="$MARK_BEGIN" -v e="$MARK_END" '
        $0 == b {
            if (inblock) {
                print "nested managed fstab marker" > "/dev/stderr"
                exit 2
            }
            inblock = 1
            next
        }
        $0 == e {
            if (!inblock) {
                print "stray managed fstab marker" > "/dev/stderr"
                exit 2
            }
            inblock = 0
            next
        }
        !inblock { print }
        END {
            if (inblock) {
                print "unterminated managed fstab block" > "/dev/stderr"
                exit 3
            }
        }
    ' "$FSTAB_FILE" > "$body"; then
        die "refusing to modify $FSTAB_FILE: broken managed markers"
    fi

    cp -- "$body" "$candidate"
    if [[ -s "$block_file" ]]; then
        if [[ -s "$candidate" ]]; then
            # Keep the appended block on its own line.
            if [[ $(tail -c 1 -- "$candidate" | wc -l) -eq 0 ]]; then
                printf '\n' >> "$candidate"
            fi
        fi
        cat -- "$block_file" >> "$candidate"
    fi
}

verify_counts() {
    findmnt --verify -F "$1" 2>&1 \
        | sed -n 's/^\([0-9][0-9]*\) parse errors, \([0-9][0-9]*\) errors.*/\1 \2/p' \
        | head -n 1
}

validate_candidate() {
    local candidate="$1"
    local verify_out="$WORKDIR/verify.out"
    local before after cand_parse cand_errors base_parse base_errors

    command -v findmnt >/dev/null 2>&1 || return 0

    before="$(verify_counts "$FSTAB_FILE")"
    findmnt --verify -F "$candidate" >"$verify_out" 2>&1 || true
    after="$(verify_counts "$candidate")"

    # Reject only errors introduced by our change; pre-existing warnings or
    # errors in someone else's fstab entry should not block installation.
    if [[ -n "$after" ]]; then
        read -r cand_parse cand_errors <<< "$after"
        if [[ -n "$before" ]]; then
            read -r base_parse base_errors <<< "$before"
        else
            base_parse=0
            base_errors=0
        fi
        if (( cand_parse > base_parse || cand_errors > base_errors )); then
            cat "$verify_out" >&2
            die "candidate fstab failed validation; $FSTAB_FILE was not changed"
        fi
    fi
    if grep -q 'target specified more than once' "$verify_out"; then
        echo "Warning: fstab has duplicate entries for a mount point:" >&2
        grep -B1 'target specified more than once' "$verify_out" >&2 || true
    fi
}

write_fstab() {
    local content_file="$1"
    local target="$2"
    local dir tmp

    dir="$(dirname -- "$target")"

    if needs_sudo "$target"; then
        tmp="$(sudo mktemp "$dir/.fstab.tmp.XXXXXX")"
        ROOT_TMP="$tmp"
        if [[ -e "$target" ]]; then
            sudo cp --preserve=mode,ownership,xattr -- "$target" "$tmp" 2>/dev/null \
                || sudo cp -p -- "$target" "$tmp" 2>/dev/null \
                || true
        fi
        sudo tee "$tmp" >/dev/null < "$content_file"
        sudo mv -f -- "$tmp" "$target"
        ROOT_TMP=""
    else
        tmp="$(mktemp "$dir/.fstab.tmp.XXXXXX")"
        if [[ -e "$target" ]]; then
            cp --preserve=mode,ownership,xattr -- "$target" "$tmp" 2>/dev/null \
                || cp -p -- "$target" "$tmp" 2>/dev/null \
                || true
        fi
        cat -- "$content_file" > "$tmp"
        mv -f -- "$tmp" "$target"
    fi
}

case "$COMMAND" in
    apply)
        build_block "$WORKDIR/block"
        build_candidate "$WORKDIR/candidate" "$WORKDIR/block"
        validate_candidate "$WORKDIR/candidate"

        if cmp -s -- "$FSTAB_FILE" "$WORKDIR/candidate"; then
            echo "fstab is already up to date."
            exit 0
        fi

        write_fstab "$WORKDIR/candidate" "$FSTAB_FILE"
        echo "Updated managed fstab block in $FSTAB_FILE."
        ;;
    check)
        build_block "$WORKDIR/block"
        build_candidate "$WORKDIR/candidate" "$WORKDIR/block"
        validate_candidate "$WORKDIR/candidate"
        echo "fstab check passed."
        ;;
    remove)
        TARGETS=()
        build_block "$WORKDIR/block"
        build_candidate "$WORKDIR/candidate" "$WORKDIR/block"
        validate_candidate "$WORKDIR/candidate"

        if cmp -s -- "$FSTAB_FILE" "$WORKDIR/candidate"; then
            echo "No managed fstab block to remove."
            exit 0
        fi

        write_fstab "$WORKDIR/candidate" "$FSTAB_FILE"
        echo "Removed managed fstab block from $FSTAB_FILE."
        ;;
    restore)
        [[ ${#TARGETS[@]} -eq 1 ]] || die "restore requires BACKUP_FILE"
        [[ -f "${TARGETS[0]}" ]] || die "backup file not found: ${TARGETS[0]}"
        write_fstab "${TARGETS[0]}" "$FSTAB_FILE"
        echo "Restored $FSTAB_FILE from ${TARGETS[0]}."
        ;;
esac
